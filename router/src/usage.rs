//! Authenticated SQLite usage queries, adapted from Desktop's logs and stats.

use axum::{
    extract::{Path, Query, State},
    http::{header, StatusCode},
    response::{IntoResponse, Response},
    Json,
};
use chrono::{Duration, Utc};
use serde::{Deserialize, Serialize};
use sqlx::SqlitePool;

#[derive(Deserialize)]
pub struct UsageQuery {
    range: Option<String>,
    limit: Option<u32>,
    offset: Option<u32>,
    bucket: Option<String>,
    model: Option<String>,
    client: Option<String>,
    protocol: Option<String>,
    status: Option<String>,
    q: Option<String>,
}

#[derive(Deserialize)]
pub struct DeleteQuery {
    #[serde(default)]
    include_rollups: bool,
}

#[derive(Deserialize)]
pub struct PruneRequest {
    retention_days: u32,
}

#[derive(Serialize)]
pub struct PruneResult {
    deleted_traces: u64,
    retention_days: u32,
    rollups_preserved: bool,
}

#[derive(Serialize, sqlx::FromRow)]
pub struct TraceRow {
    request_id: String,
    started_at: String,
    client: Option<String>,
    task_id: Option<String>,
    served_node: Option<String>,
    requested_model: Option<String>,
    served_model: Option<String>,
    engine_family: Option<String>,
    engine_version: Option<String>,
    protocol: String,
    streaming: bool,
    status_code: Option<i64>,
    prompt_tokens: Option<i64>,
    completion_tokens: Option<i64>,
    latency_ms: Option<i64>,
    ttft_ms: Option<i64>,
    error_type: Option<String>,
}

#[derive(Serialize, sqlx::FromRow)]
pub struct Summary {
    requests: i64,
    errors: i64,
    prompt_tokens: i64,
    completion_tokens: i64,
    known_usage_requests: i64,
    latency_samples: i64,
    average_latency_ms: Option<f64>,
    ttft_samples: i64,
    average_ttft_ms: Option<f64>,
    decode_samples: i64,
    decode_tok_per_sec: Option<f64>,
    /// Rollups use whole UTC hours, including the first partial hour.
    granularity: String,
}

/// Token sums include known partial fields; coverage counts fully known pairs.
#[derive(Serialize, sqlx::FromRow)]
pub struct AggregateRow {
    key: String,
    requests: i64,
    errors: i64,
    prompt_tokens: i64,
    completion_tokens: i64,
    known_usage_requests: i64,
    latency_samples: i64,
    average_latency_ms: Option<f64>,
    ttft_samples: i64,
    average_ttft_ms: Option<f64>,
    decode_samples: i64,
    decode_tok_per_sec: Option<f64>,
}

#[derive(Serialize)]
pub struct Aggregates {
    rows: Vec<AggregateRow>,
    truncated: bool,
    granularity: &'static str,
}

const BREAKDOWN_LIMIT: usize = 1000;
const SERIES_LIMIT: usize = 10000;

async fn aggregate(
    pool: &SqlitePool,
    query: &UsageQuery,
    sql: &str,
    limit: usize,
) -> Result<Aggregates, StatusCode> {
    let from = since(query.range.as_deref())?;
    let mut rows: Vec<AggregateRow> = sqlx::query_as(sql)
        .bind(from)
        .bind((limit + 1) as i64)
        .fetch_all(pool)
        .await
        .map_err(database_error)?;
    let truncated = rows.len() > limit;
    rows.truncate(limit);
    Ok(Aggregates {
        rows,
        truncated,
        granularity: "hour",
    })
}

pub async fn by_model(
    State(pool): State<SqlitePool>,
    Query(query): Query<UsageQuery>,
) -> Result<Json<Aggregates>, StatusCode> {
    let sql = "SELECT model AS key, SUM(requests) AS requests, SUM(errors) AS errors, SUM(prompt_tokens) AS prompt_tokens, SUM(completion_tokens) AS completion_tokens, SUM(known_usage_requests) AS known_usage_requests, SUM(latency_samples) AS latency_samples, 1.0 * SUM(latency_sum_ms) / NULLIF(SUM(latency_samples), 0) AS average_latency_ms, SUM(ttft_samples) AS ttft_samples, 1.0 * SUM(ttft_sum_ms) / NULLIF(SUM(ttft_samples), 0) AS average_ttft_ms, SUM(decode_samples) AS decode_samples, 1000.0 * SUM(decode_tokens_sum) / NULLIF(SUM(decode_duration_ms_sum), 0) AS decode_tok_per_sec FROM usage_hourly WHERE (?1 IS NULL OR bucket_utc >= ?1) GROUP BY model ORDER BY requests DESC, model LIMIT ?2";
    Ok(Json(aggregate(&pool, &query, sql, BREAKDOWN_LIMIT).await?))
}

pub async fn by_client(
    State(pool): State<SqlitePool>,
    Query(query): Query<UsageQuery>,
) -> Result<Json<Aggregates>, StatusCode> {
    let sql = "SELECT client AS key, SUM(requests) AS requests, SUM(errors) AS errors, SUM(prompt_tokens) AS prompt_tokens, SUM(completion_tokens) AS completion_tokens, SUM(known_usage_requests) AS known_usage_requests, SUM(latency_samples) AS latency_samples, 1.0 * SUM(latency_sum_ms) / NULLIF(SUM(latency_samples), 0) AS average_latency_ms, SUM(ttft_samples) AS ttft_samples, 1.0 * SUM(ttft_sum_ms) / NULLIF(SUM(ttft_samples), 0) AS average_ttft_ms, SUM(decode_samples) AS decode_samples, 1000.0 * SUM(decode_tokens_sum) / NULLIF(SUM(decode_duration_ms_sum), 0) AS decode_tok_per_sec FROM usage_hourly WHERE (?1 IS NULL OR bucket_utc >= ?1) GROUP BY client ORDER BY requests DESC, client LIMIT ?2";
    Ok(Json(aggregate(&pool, &query, sql, BREAKDOWN_LIMIT).await?))
}

pub async fn series(
    State(pool): State<SqlitePool>,
    Query(query): Query<UsageQuery>,
) -> Result<Json<Aggregates>, StatusCode> {
    if query.bucket.as_deref().is_some_and(|b| b != "hour") {
        return Err(StatusCode::BAD_REQUEST);
    }
    // Fetch newest first to retain recent history when capped, then return UTC
    // buckets chronologically. Empty hours are omitted, not invented.
    let sql = "SELECT bucket_utc AS key, SUM(requests) AS requests, SUM(errors) AS errors, SUM(prompt_tokens) AS prompt_tokens, SUM(completion_tokens) AS completion_tokens, SUM(known_usage_requests) AS known_usage_requests, SUM(latency_samples) AS latency_samples, 1.0 * SUM(latency_sum_ms) / NULLIF(SUM(latency_samples), 0) AS average_latency_ms, SUM(ttft_samples) AS ttft_samples, 1.0 * SUM(ttft_sum_ms) / NULLIF(SUM(ttft_samples), 0) AS average_ttft_ms, SUM(decode_samples) AS decode_samples, 1000.0 * SUM(decode_tokens_sum) / NULLIF(SUM(decode_duration_ms_sum), 0) AS decode_tok_per_sec FROM usage_hourly WHERE (?1 IS NULL OR bucket_utc >= ?1) GROUP BY bucket_utc ORDER BY bucket_utc DESC LIMIT ?2";
    let mut result = aggregate(&pool, &query, sql, SERIES_LIMIT).await?;
    result.rows.reverse();
    Ok(Json(result))
}

fn since(range: Option<&str>) -> Result<Option<String>, StatusCode> {
    let delta = match range.unwrap_or("24h") {
        "24h" => Duration::hours(24),
        "7d" => Duration::days(7),
        "30d" => Duration::days(30),
        "all" => return Ok(None),
        _ => return Err(StatusCode::BAD_REQUEST),
    };
    Ok(Some(
        (Utc::now() - delta)
            .format("%Y-%m-%dT%H:00:00Z")
            .to_string(),
    ))
}

const TRACE_COLUMNS: &str = "request_id, started_at, client, task_id, served_node, requested_model, served_model, engine_family, engine_version, protocol, streaming, status_code, prompt_tokens, completion_tokens, latency_ms, ttft_ms, error_type";

pub async fn traces(
    State(pool): State<SqlitePool>,
    Query(query): Query<UsageQuery>,
) -> Result<Json<Vec<TraceRow>>, StatusCode> {
    let from = since(query.range.as_deref())?;
    let status_filter = match query.status.as_deref() {
        None | Some("") => None,
        Some("ok") => Some("ok"),
        Some("error") => Some("error"),
        Some(_) => return Err(StatusCode::BAD_REQUEST),
    };
    let search = query
        .q
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(|s| format!("%{s}%"));
    let sql = format!(
        "SELECT {TRACE_COLUMNS} FROM usage_traces \
         WHERE (?1 IS NULL OR datetime(started_at) >= datetime(?1)) \
           AND (?2 IS NULL OR requested_model = ?2 OR served_model = ?2) \
           AND (?3 IS NULL OR client = ?3) \
           AND (?4 IS NULL OR protocol = ?4) \
           AND (?5 IS NULL OR (?5 = 'error' AND (error_type IS NOT NULL OR status_code >= 400)) \
                OR (?5 = 'ok' AND error_type IS NULL AND (status_code IS NULL OR status_code < 400))) \
           AND (?6 IS NULL OR request_id LIKE ?6 OR requested_model LIKE ?6 OR client LIKE ?6 OR task_id LIKE ?6 OR error_type LIKE ?6) \
         ORDER BY started_at DESC, request_id DESC LIMIT ?7 OFFSET ?8"
    );
    let rows = sqlx::query_as(&sql)
        .bind(from)
        .bind(query.model.as_deref().filter(|s| !s.is_empty()))
        .bind(query.client.as_deref().filter(|s| !s.is_empty()))
        .bind(query.protocol.as_deref().filter(|s| !s.is_empty()))
        .bind(status_filter)
        .bind(search)
        .bind(i64::from(query.limit.unwrap_or(50).clamp(1, 200)))
        .bind(i64::from(query.offset.unwrap_or(0)))
        .fetch_all(&pool)
        .await
        .map_err(database_error)?;
    Ok(Json(rows))
}

pub async fn trace(
    State(pool): State<SqlitePool>,
    Path(id): Path<String>,
) -> Result<Json<TraceRow>, StatusCode> {
    let sql = format!("SELECT {TRACE_COLUMNS} FROM usage_traces WHERE request_id = ?");
    let row = sqlx::query_as(&sql)
        .bind(id)
        .fetch_optional(&pool)
        .await
        .map_err(database_error)?;
    row.map(Json).ok_or(StatusCode::NOT_FOUND)
}

pub async fn summary(
    State(pool): State<SqlitePool>,
    Query(query): Query<UsageQuery>,
) -> Result<Json<Summary>, StatusCode> {
    let from = since(query.range.as_deref())?;
    let row = sqlx::query_as("SELECT COALESCE(SUM(requests), 0) AS requests, COALESCE(SUM(errors), 0) AS errors, COALESCE(SUM(prompt_tokens), 0) AS prompt_tokens, COALESCE(SUM(completion_tokens), 0) AS completion_tokens, COALESCE(SUM(known_usage_requests), 0) AS known_usage_requests, COALESCE(SUM(latency_samples), 0) AS latency_samples, 1.0 * SUM(latency_sum_ms) / NULLIF(SUM(latency_samples), 0) AS average_latency_ms, COALESCE(SUM(ttft_samples), 0) AS ttft_samples, 1.0 * SUM(ttft_sum_ms) / NULLIF(SUM(ttft_samples), 0) AS average_ttft_ms, COALESCE(SUM(decode_samples), 0) AS decode_samples, 1000.0 * SUM(decode_tokens_sum) / NULLIF(SUM(decode_duration_ms_sum), 0) AS decode_tok_per_sec, 'hour' AS granularity FROM usage_hourly WHERE (?1 IS NULL OR bucket_utc >= ?1)")
        .bind(from).fetch_one(&pool).await.map_err(database_error)?;
    Ok(Json(row))
}

/// Export trace metadata (never prompt/response text) as NDJSON.
pub async fn export_traces(
    State(pool): State<SqlitePool>,
    Query(query): Query<UsageQuery>,
) -> Result<Response, StatusCode> {
    let from = since(query.range.as_deref())?;
    let sql = format!(
        "SELECT {TRACE_COLUMNS} FROM usage_traces \
         WHERE (?1 IS NULL OR datetime(started_at) >= datetime(?1)) \
         ORDER BY started_at DESC, request_id DESC LIMIT 10000"
    );
    let rows: Vec<TraceRow> = sqlx::query_as(&sql)
        .bind(from)
        .fetch_all(&pool)
        .await
        .map_err(database_error)?;
    let mut out = String::new();
    for row in rows {
        if let Ok(line) = serde_json::to_string(&row) {
            out.push_str(&line);
            out.push('\n');
        }
    }
    Ok((
        StatusCode::OK,
        [
            (header::CONTENT_TYPE, "application/x-ndjson"),
            (
                header::CONTENT_DISPOSITION,
                "attachment; filename=\"aether-flash-traces.ndjson\"",
            ),
        ],
        out,
    )
        .into_response())
}

/// Prune raw traces older than `retention_days` while preserving hourly rollups.
pub async fn prune_traces(
    State(pool): State<SqlitePool>,
    Json(req): Json<PruneRequest>,
) -> Result<Json<PruneResult>, StatusCode> {
    if req.retention_days == 0 || req.retention_days > 3650 {
        return Err(StatusCode::UNPROCESSABLE_ENTITY);
    }
    let cutoff = (Utc::now() - Duration::days(i64::from(req.retention_days))).to_rfc3339();
    let result = sqlx::query("DELETE FROM usage_traces WHERE datetime(started_at) < datetime(?)")
        .bind(cutoff)
        .execute(&pool)
        .await
        .map_err(database_error)?;
    Ok(Json(PruneResult {
        deleted_traces: result.rows_affected(),
        retention_days: req.retention_days,
        rollups_preserved: true,
    }))
}

/// Delete stored traces and optionally reset hourly rollups.
pub async fn delete_traces(
    State(pool): State<SqlitePool>,
    Query(query): Query<DeleteQuery>,
) -> Result<StatusCode, StatusCode> {
    let mut tx = pool.begin().await.map_err(database_error)?;
    sqlx::query("DELETE FROM usage_traces")
        .execute(&mut *tx)
        .await
        .map_err(database_error)?;
    if query.include_rollups {
        sqlx::query("DELETE FROM usage_hourly")
            .execute(&mut *tx)
            .await
            .map_err(database_error)?;
    }
    tx.commit().await.map_err(database_error)?;
    Ok(StatusCode::NO_CONTENT)
}

fn database_error(error: sqlx::Error) -> StatusCode {
    tracing::error!(%error, "Flash usage query failed");
    StatusCode::INTERNAL_SERVER_ERROR
}
