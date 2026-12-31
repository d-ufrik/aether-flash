use std::{
    path::{Path, PathBuf},
    time::Duration,
};

use anyhow::{Context, Result};
use sqlx::sqlite::{SqliteConnectOptions, SqliteJournalMode, SqlitePool, SqlitePoolOptions};

const SETTINGS_SCHEMA_KEY: &str = "__flash_settings_schema";
const SETTINGS_BACKUP_KEY: &str = "__flash_settings_backup";

static MIGRATOR: sqlx::migrate::Migrator = sqlx::migrate!("./migrations");

/// Request metadata retained by Flash; absent usage stays absent.
#[derive(Debug)]
pub struct Trace<'a> {
    pub request_id: &'a str,
    pub started_at: &'a str,
    pub bucket_utc: &'a str,
    pub client: Option<&'a str>,
    pub task_id: Option<&'a str>,
    pub served_node: Option<&'a str>,
    pub requested_model: Option<&'a str>,
    pub served_model: Option<&'a str>,
    pub engine_family: Option<&'a str>,
    pub engine_version: Option<&'a str>,
    pub protocol: &'a str,
    pub streaming: bool,
    pub status_code: Option<i64>,
    pub prompt_tokens: Option<i64>,
    pub completion_tokens: Option<i64>,
    pub latency_ms: Option<i64>,
    pub ttft_ms: Option<i64>,
    pub error_type: Option<&'a str>,
}

/// Atomically persist a trace and its hourly totals.
///
/// Follows the transaction pattern in `backend/standalone/src/sqlite/store.rs`,
/// while retaining absent usage as NULL and omitting Desktop-specific pricing.
/// Call only from a background writer, never in the inference response path.
pub async fn insert_trace(pool: &SqlitePool, trace: &Trace<'_>) -> Result<()> {
    anyhow::ensure!(
        trace.prompt_tokens.is_none_or(|n| n >= 0),
        "negative prompt tokens"
    );
    anyhow::ensure!(
        trace.completion_tokens.is_none_or(|n| n >= 0),
        "negative completion tokens"
    );
    anyhow::ensure!(trace.latency_ms.is_none_or(|n| n >= 0), "negative latency");
    anyhow::ensure!(trace.ttft_ms.is_none_or(|n| n >= 0), "negative TTFT");
    let mut tx = pool.begin().await?;
    sqlx::query("INSERT INTO usage_traces (request_id, started_at, client, task_id, served_node, requested_model, served_model, engine_family, engine_version, protocol, streaming, status_code, prompt_tokens, completion_tokens, latency_ms, ttft_ms, error_type) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)")
        .bind(trace.request_id).bind(trace.started_at).bind(trace.client).bind(trace.task_id)
        .bind(trace.served_node)
        .bind(trace.requested_model).bind(trace.served_model).bind(trace.engine_family)
        .bind(trace.engine_version).bind(trace.protocol).bind(i64::from(trace.streaming))
        .bind(trace.status_code)
        .bind(trace.prompt_tokens).bind(trace.completion_tokens).bind(trace.latency_ms)
        .bind(trace.ttft_ms).bind(trace.error_type).execute(&mut *tx).await?;
    let failed = trace.error_type.is_some() || trace.status_code.is_some_and(|s| s >= 400);
    let usage_known = trace.prompt_tokens.is_some() && trace.completion_tokens.is_some();
    // Truthful decode tok/s: only successful streaming requests with measurable
    // decode window (>= 50 ms) and positive completion tokens.
    let (decode_tokens, decode_duration_ms, decode_sample) = if !failed && trace.streaming {
        match (trace.completion_tokens, trace.latency_ms, trace.ttft_ms) {
            (Some(tokens), Some(latency), Some(ttft)) if tokens > 0 && latency - ttft >= 50 => {
                (tokens, latency - ttft, 1_i64)
            }
            _ => (0, 0, 0),
        }
    } else {
        (0, 0, 0)
    };
    sqlx::query("INSERT INTO usage_hourly (bucket_utc, model, client, requests, errors, prompt_tokens, completion_tokens, known_usage_requests, latency_sum_ms, latency_samples, ttft_sum_ms, ttft_samples, decode_tokens_sum, decode_duration_ms_sum, decode_samples) VALUES (?, ?, ?, 1, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?) ON CONFLICT (bucket_utc, model, client) DO UPDATE SET requests = requests + excluded.requests, errors = errors + excluded.errors, prompt_tokens = prompt_tokens + excluded.prompt_tokens, completion_tokens = completion_tokens + excluded.completion_tokens, known_usage_requests = known_usage_requests + excluded.known_usage_requests, latency_sum_ms = latency_sum_ms + excluded.latency_sum_ms, latency_samples = latency_samples + excluded.latency_samples, ttft_sum_ms = ttft_sum_ms + excluded.ttft_sum_ms, ttft_samples = ttft_samples + excluded.ttft_samples, decode_tokens_sum = decode_tokens_sum + excluded.decode_tokens_sum, decode_duration_ms_sum = decode_duration_ms_sum + excluded.decode_duration_ms_sum, decode_samples = decode_samples + excluded.decode_samples")
        .bind(trace.bucket_utc).bind(trace.requested_model.unwrap_or(""))
        .bind(trace.client.unwrap_or("")).bind(i64::from(failed))
        .bind(trace.prompt_tokens.unwrap_or(0)).bind(trace.completion_tokens.unwrap_or(0))
        .bind(i64::from(usage_known))
        .bind(trace.latency_ms.unwrap_or(0)).bind(i64::from(trace.latency_ms.is_some()))
        .bind(trace.ttft_ms.unwrap_or(0)).bind(i64::from(trace.ttft_ms.is_some()))
        .bind(decode_tokens).bind(decode_duration_ms).bind(decode_sample)
        .execute(&mut *tx).await?;
    tx.commit().await?;
    Ok(())
}

pub(crate) async fn open(path: &Path) -> Result<SqlitePool> {
    anyhow::ensure!(
        !path.as_os_str().is_empty(),
        "database path cannot be empty"
    );
    anyhow::ensure!(path.is_absolute(), "Flash database path must be absolute");
    // Inspect an existing database without changing its journal mode or schema.
    // A matching embedded migration checksum identifies a pre-existing Flash DB.
    if path.exists() && std::fs::metadata(path)?.len() > 0 {
        let inspect = SqlitePoolOptions::new()
            .max_connections(1)
            .connect_with(SqliteConnectOptions::new().filename(path).read_only(true))
            .await
            .context("inspecting existing database without modifying it")?;
        let (tables,): (i64,) = sqlx::query_as(
            "SELECT count(*) FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'",
        )
        .fetch_one(&inspect)
        .await?;
        if tables > 0 {
            let (ledger,): (i64,) = sqlx::query_as(
                "SELECT count(*) FROM sqlite_master WHERE type='table' AND name='_sqlx_migrations'",
            )
            .fetch_one(&inspect)
            .await?;
            anyhow::ensure!(
                ledger == 1,
                "refusing to modify a database without a Flash migration ledger"
            );
            let checksum: Option<(Vec<u8>,)> = sqlx::query_as(
                "SELECT checksum FROM _sqlx_migrations WHERE version=1 AND success=1",
            )
            .fetch_optional(&inspect)
            .await
            .context("reading existing migration ledger")?;
            let expected = MIGRATOR
                .iter()
                .find(|m| m.version == 1)
                .context("missing Flash initial migration")?;
            anyhow::ensure!(
                checksum
                    .as_ref()
                    .is_some_and(|(actual,)| actual.as_slice() == expected.checksum.as_ref()),
                "refusing to modify a database with a different initial migration"
            );
        }
        inspect.close().await;
    }
    let options = SqliteConnectOptions::new()
        .filename(path)
        .create_if_missing(true)
        .foreign_keys(true)
        .journal_mode(SqliteJournalMode::Wal)
        .busy_timeout(Duration::from_secs(5));
    let pool = SqlitePoolOptions::new()
        .max_connections(4)
        .connect_with(options)
        .await
        .with_context(|| format!("opening Flash database {}", path.display()))?;
    MIGRATOR
        .run(&pool)
        .await
        .context("applying Flash database migrations")?;
    Ok(pool)
}

/// Ensure the configured model directory is absolute and visible (outside hidden
/// caches such as `~/.cache/huggingface`).
pub(crate) fn validate_models_dir(path: &Path) -> Result<()> {
    anyhow::ensure!(
        path.is_absolute(),
        "AETHER_FLASH_MODELS_DIR must be absolute"
    );
    for component in path.components() {
        if let std::path::Component::Normal(segment) = component {
            let text = segment.to_string_lossy();
            anyhow::ensure!(
                !text.starts_with('.'),
                "AETHER_FLASH_MODELS_DIR must be a visible directory outside hidden caches (found '{text}')"
            );
        }
    }
    Ok(())
}

pub(crate) async fn save_models_dir(pool: &SqlitePool, path: &Path) -> Result<()> {
    validate_models_dir(path)?;
    let path = path
        .to_str()
        .context("model directory must be valid UTF-8")?;
    save_setting_json(pool, "models_dir", &serde_json::to_string(path)?).await
}

pub(crate) async fn save_setting_json(
    pool: &SqlitePool,
    key: &str,
    value_json: &str,
) -> Result<()> {
    sqlx::query(
        "INSERT INTO settings (key, value_json) VALUES (?, ?) \
         ON CONFLICT(key) DO UPDATE SET value_json = excluded.value_json, \
         updated_at = strftime('%Y-%m-%dT%H:%M:%fZ', 'now')",
    )
    .bind(key)
    .bind(value_json)
    .execute(pool)
    .await
    .with_context(|| format!("saving Flash setting '{key}'"))?;
    Ok(())
}

/// Persist a complete settings patch in one SQLite transaction. Callers must
/// validate every supplied value before opening the transaction.
pub(crate) async fn save_settings_json(
    pool: &SqlitePool,
    values: &[(String, String)],
) -> Result<()> {
    save_settings_patch(pool, values, false).await
}

pub(crate) async fn save_settings_patch(
    pool: &SqlitePool,
    values: &[(String, String)],
    reset_context: bool,
) -> Result<()> {
    let mut tx = pool
        .begin()
        .await
        .context("starting settings transaction")?;
    if reset_context {
        sqlx::query("DELETE FROM settings WHERE key = 'default_max_context'")
            .execute(&mut *tx)
            .await
            .context("resetting context setting")?;
    }
    for (key, value_json) in values {
        sqlx::query(
            "INSERT INTO settings (key, value_json) VALUES (?, ?) \
             ON CONFLICT(key) DO UPDATE SET value_json = excluded.value_json, \
             updated_at = strftime('%Y-%m-%dT%H:%M:%fZ', 'now')",
        )
        .bind(key)
        .bind(value_json)
        .execute(&mut *tx)
        .await
        .with_context(|| format!("saving Flash setting '{key}'"))?;
    }
    let rows: Vec<(String, String)> =
        sqlx::query_as("SELECT key, value_json FROM settings WHERE key NOT LIKE '__flash_%'")
            .fetch_all(&mut *tx)
            .await
            .context("reading settings for backup")?;
    let snapshot: serde_json::Map<String, serde_json::Value> = rows
        .into_iter()
        .filter_map(|(key, value)| serde_json::from_str(&value).ok().map(|value| (key, value)))
        .collect();
    for (key, value) in [
        (SETTINGS_SCHEMA_KEY, "1".to_owned()),
        (SETTINGS_BACKUP_KEY, serde_json::to_string(&snapshot)?),
    ] {
        sqlx::query(
            "INSERT INTO settings (key, value_json) VALUES (?, ?) \
             ON CONFLICT(key) DO UPDATE SET value_json = excluded.value_json, \
             updated_at = strftime('%Y-%m-%dT%H:%M:%fZ', 'now')",
        )
        .bind(key)
        .bind(value)
        .execute(&mut *tx)
        .await
        .context("saving settings schema/backup")?;
    }
    tx.commit()
        .await
        .context("committing settings transaction")?;
    Ok(())
}

pub(crate) async fn get_all_settings(
    pool: &SqlitePool,
) -> Result<serde_json::Map<String, serde_json::Value>> {
    let rows: Vec<(String, String)> = sqlx::query_as(
        "SELECT key, value_json FROM settings WHERE key NOT LIKE '__flash_%' ORDER BY key",
    )
    .fetch_all(pool)
    .await
    .context("reading Flash settings")?;
    let mut map = serde_json::Map::new();
    for (k, raw) in rows {
        let value = serde_json::from_str(&raw).unwrap_or(serde_json::Value::String(raw));
        map.insert(k, value);
    }
    Ok(map)
}

pub(crate) fn validate_cdn_base_url(value: &str) -> Result<String> {
    let trimmed = value.trim().trim_end_matches('/').to_owned();
    anyhow::ensure!(
        trimmed.starts_with("https://")
            || trimmed.starts_with("http://127.0.0.1")
            || trimmed.starts_with("http://localhost"),
        "cdn_base_url must use https:// (or loopback http:// for local QA)"
    );
    Ok(trimmed)
}

/// Migrate older key/value settings to schema 1 and recover invalid values from
/// the most recent valid snapshot (or safe defaults on a first launch).
pub(crate) async fn migrate_settings(pool: &SqlitePool, default_models_dir: &Path) -> Result<()> {
    validate_models_dir(default_models_dir)?;
    let rows: Vec<(String, String)> = sqlx::query_as("SELECT key, value_json FROM settings")
        .fetch_all(pool)
        .await
        .context("reading settings for migration")?;
    let raw: std::collections::HashMap<String, String> = rows.into_iter().collect();
    if raw
        .get(SETTINGS_SCHEMA_KEY)
        .and_then(|version| serde_json::from_str::<u32>(version).ok())
        .is_some_and(|version| version > 1)
    {
        anyhow::bail!("settings schema is newer than this Aether Flash build");
    }
    let backup: serde_json::Map<String, serde_json::Value> = raw
        .get(SETTINGS_BACKUP_KEY)
        .and_then(|value| serde_json::from_str(value).ok())
        .unwrap_or_default();
    let previous = |key: &str| {
        raw.get(key)
            .and_then(|value| serde_json::from_str::<serde_json::Value>(value).ok())
            .filter(|value| valid_setting(key, value))
            .or_else(|| {
                backup
                    .get(key)
                    .cloned()
                    .filter(|value| valid_setting(key, value))
            })
    };
    let mut valid = serde_json::Map::new();
    let models_dir = previous("models_dir")
        .and_then(|value| value.as_str().map(PathBuf::from))
        .filter(|path| validate_models_dir(path).is_ok())
        .unwrap_or_else(|| default_models_dir.to_path_buf());
    valid.insert(
        "models_dir".to_owned(),
        serde_json::Value::String(
            models_dir
                .to_str()
                .context("default model directory is not valid UTF-8")?
                .to_owned(),
        ),
    );
    if let Some(value) = previous("cdn_base_url") {
        valid.insert("cdn_base_url".to_owned(), value);
    }
    for key in [
        "retention_days",
        "default_max_context",
        "default_max_concurrent_requests",
    ] {
        if let Some(value) = previous(key) {
            valid.insert(key.to_owned(), value);
        }
    }
    let values: Vec<(String, String)> = valid
        .into_iter()
        .map(|(key, value)| serde_json::to_string(&value).map(|json| (key, json)))
        .collect::<std::result::Result<_, _>>()?;
    sqlx::query("DELETE FROM settings WHERE key IN ('models_dir', 'cdn_base_url', 'retention_days', 'default_max_context', 'default_max_concurrent_requests')")
        .execute(pool)
        .await
        .context("removing invalid settings before migration")?;
    save_settings_json(pool, &values).await
}

fn valid_setting(key: &str, value: &serde_json::Value) -> bool {
    match key {
        "models_dir" => value
            .as_str()
            .is_some_and(|path| validate_models_dir(Path::new(path)).is_ok()),
        "cdn_base_url" => value
            .as_str()
            .is_some_and(|url| validate_cdn_base_url(url).is_ok()),
        "retention_days" => value
            .as_u64()
            .is_some_and(|days| (1..=3650).contains(&days)),
        "default_max_context" => value.as_u64().is_some_and(|context| context >= 1024),
        "default_max_concurrent_requests" => value
            .as_u64()
            .is_some_and(|requests| (1..=64).contains(&requests)),
        _ => false,
    }
}

#[cfg(test)]
mod tests {
    use super::{insert_trace, open, Trace};
    use sqlx::sqlite::SqlitePoolOptions;
    use std::path::PathBuf;

    #[tokio::test]
    async fn protects_unrelated_databases_and_reopens_flash_databases() {
        let dir = tempfile::tempdir().unwrap();
        let other = dir.path().join("other.db");
        let options = sqlx::sqlite::SqliteConnectOptions::new()
            .filename(&other)
            .create_if_missing(true);
        let pool = SqlitePoolOptions::new()
            .max_connections(1)
            .connect_with(options)
            .await
            .unwrap();
        sqlx::query("CREATE TABLE existing_data (value TEXT)")
            .execute(&pool)
            .await
            .unwrap();
        pool.close().await;
        assert!(
            open(&other).await.is_err(),
            "foreign database must be rejected"
        );
        let options = sqlx::sqlite::SqliteConnectOptions::new()
            .filename(&other)
            .read_only(true);
        let pool = SqlitePoolOptions::new()
            .max_connections(1)
            .connect_with(options)
            .await
            .unwrap();
        let (count,): (i64,) =
            sqlx::query_as("SELECT count(*) FROM sqlite_master WHERE name='_sqlx_migrations'")
                .fetch_one(&pool)
                .await
                .unwrap();
        assert_eq!(count, 0, "rejection must not add a migration ledger");
        pool.close().await;
        let flash = dir.path().join("flash.db");
        open(&flash).await.unwrap().close().await;
        open(&flash).await.unwrap().close().await;
    }

    #[tokio::test]
    async fn reset_context_survives_reopen_and_updates_backup() {
        use super::{get_all_settings, save_settings_json, save_settings_patch};
        let dir = tempfile::tempdir().unwrap();
        let db = dir.path().join("flash.db");
        let pool = open(&db).await.unwrap();
        save_settings_json(&pool, &[("default_max_context".into(), "8192".into())])
            .await
            .unwrap();
        save_settings_patch(
            &pool,
            &[("default_max_concurrent_requests".into(), "2".into())],
            true,
        )
        .await
        .unwrap();
        pool.close().await;
        let pool = open(&db).await.unwrap();
        let settings = get_all_settings(&pool).await.unwrap();
        assert!(!settings.contains_key("default_max_context"));
        assert_eq!(settings["default_max_concurrent_requests"], 2);
        let backup: (String,) =
            sqlx::query_as("SELECT value_json FROM settings WHERE key = '__flash_settings_backup'")
                .fetch_one(&pool)
                .await
                .unwrap();
        let backup: serde_json::Value = serde_json::from_str(&backup.0).unwrap();
        assert!(backup.get("default_max_context").is_none());
        assert_eq!(backup["default_max_concurrent_requests"], 2);
    }

    #[tokio::test]
    async fn settings_migration_restores_last_valid_values_and_hides_internal_metadata() {
        use super::{get_all_settings, migrate_settings, save_settings_json};
        let dir = tempfile::tempdir().unwrap();
        let db = dir.path().join("flash.db");
        let visible_root = format!(
            "/private/tmp/aether-flash-settings-test-{}",
            std::process::id()
        );
        let default_models = PathBuf::from(&visible_root).join("Default Models");
        let chosen_models = PathBuf::from(&visible_root).join("Chosen Models");
        let pool = open(&db).await.unwrap();
        migrate_settings(&pool, &default_models).await.unwrap();
        save_settings_json(
            &pool,
            &[
                (
                    "models_dir".to_owned(),
                    serde_json::to_string(chosen_models.to_str().unwrap()).unwrap(),
                ),
                ("default_max_context".to_owned(), "8192".to_owned()),
            ],
        )
        .await
        .unwrap();
        sqlx::query("UPDATE settings SET value_json = ? WHERE key = 'models_dir'")
            .bind(serde_json::to_string("/Users/example/.cache/huggingface").unwrap())
            .execute(&pool)
            .await
            .unwrap();
        sqlx::query("UPDATE settings SET value_json = '0' WHERE key = 'default_max_context'")
            .execute(&pool)
            .await
            .unwrap();
        migrate_settings(&pool, &default_models).await.unwrap();
        let settings = get_all_settings(&pool).await.unwrap();
        assert_eq!(
            settings.get("models_dir").and_then(|value| value.as_str()),
            Some(chosen_models.to_str().unwrap())
        );
        assert_eq!(
            settings
                .get("default_max_context")
                .and_then(|value| value.as_u64()),
            Some(8192)
        );
        assert!(!settings.contains_key("__flash_settings_schema"));
        assert!(!settings.contains_key("__flash_settings_backup"));
    }

    #[tokio::test]
    async fn trace_and_rollup_are_atomic_and_unknown_usage_is_distinct() {
        let pool = SqlitePoolOptions::new()
            .max_connections(1)
            .connect("sqlite::memory:")
            .await
            .unwrap();
        sqlx::migrate!("./migrations").run(&pool).await.unwrap();
        let mut trace = Trace {
            request_id: "first",
            started_at: "2026-12-20T12:15:00Z",
            bucket_utc: "2026-12-20T12:00:00Z",
            client: Some("pi"),
            task_id: None,
            served_node: Some("local"),
            requested_model: Some("flash-model"),
            served_model: None,
            engine_family: None,
            engine_version: None,
            protocol: "chat",
            streaming: false,
            status_code: Some(200),
            prompt_tokens: Some(0),
            completion_tokens: Some(0),
            latency_ms: None,
            ttft_ms: None,
            error_type: None,
        };
        insert_trace(&pool, &trace).await.unwrap();
        assert!(
            insert_trace(&pool, &trace).await.is_err(),
            "duplicate ID must fail"
        );
        trace.request_id = "second";
        trace.prompt_tokens = None;
        trace.completion_tokens = None;
        trace.latency_ms = Some(40);
        trace.ttft_ms = Some(0);
        insert_trace(&pool, &trace).await.unwrap();
        let counts: (i64, i64, i64) = sqlx::query_as(
            "SELECT requests, known_usage_requests, prompt_tokens FROM usage_hourly",
        )
        .fetch_one(&pool)
        .await
        .unwrap();
        assert_eq!(
            counts,
            (2, 1, 0),
            "duplicate must not count and unknown must differ from known zero"
        );
        let (unknown,): (i64,) =
            sqlx::query_as("SELECT count(*) FROM usage_traces WHERE prompt_tokens IS NULL")
                .fetch_one(&pool)
                .await
                .unwrap();
        assert_eq!(unknown, 1);
        let timing: (i64, i64, i64, i64) = sqlx::query_as(
            "SELECT latency_sum_ms, latency_samples, ttft_sum_ms, ttft_samples FROM usage_hourly",
        )
        .fetch_one(&pool)
        .await
        .unwrap();
        assert_eq!(timing, (40, 1, 0, 1));
        trace.request_id = "invalid";
        trace.latency_ms = Some(-1);
        assert!(insert_trace(&pool, &trace).await.is_err());
    }

    #[tokio::test]
    async fn timing_migration_backfills_only_surviving_samples() {
        let pool = SqlitePoolOptions::new()
            .max_connections(1)
            .connect("sqlite::memory:")
            .await
            .unwrap();
        sqlx::raw_sql(include_str!("../migrations/0001_initial.sql"))
            .execute(&pool)
            .await
            .unwrap();
        sqlx::query("INSERT INTO usage_hourly (bucket_utc, model, client, requests) VALUES ('2026-01-01T10:00:00Z', 'm', 'c', 3), ('2026-01-01T11:00:00Z', 'm', 'c', 2)").execute(&pool).await.unwrap();
        sqlx::query("INSERT INTO usage_traces (request_id, started_at, requested_model, client, protocol, latency_ms, ttft_ms) VALUES ('1', '2026-01-01T10:01:00+00:00', 'm', 'c', 'chat', 10, 0), ('2', '2026-01-01T10:02:00Z', 'm', 'c', 'chat', 30, NULL)").execute(&pool).await.unwrap();
        sqlx::raw_sql(include_str!("../migrations/0003_timing_rollups.sql"))
            .execute(&pool)
            .await
            .unwrap();
        let rows: Vec<(i64, i64, i64, i64)> = sqlx::query_as("SELECT latency_sum_ms, latency_samples, ttft_sum_ms, ttft_samples FROM usage_hourly ORDER BY bucket_utc").fetch_all(&pool).await.unwrap();
        assert_eq!(rows, vec![(40, 2, 0, 1), (0, 0, 0, 0)]);
    }

    #[test]
    fn rejects_hidden_and_relative_model_directories() {
        use super::validate_models_dir;
        use std::path::Path;
        assert!(validate_models_dir(Path::new("Models")).is_err());
        assert!(validate_models_dir(Path::new("/Users/alice/.cache/huggingface/hub")).is_err());
        assert!(validate_models_dir(Path::new("/Users/alice/AetherFlash/Models")).is_ok());
    }

    #[tokio::test]
    async fn decode_throughput_counts_only_valid_streaming_samples() {
        let pool = SqlitePoolOptions::new()
            .max_connections(1)
            .connect("sqlite::memory:")
            .await
            .unwrap();
        sqlx::migrate!("./migrations").run(&pool).await.unwrap();
        // Buffered request should not count as decode sample.
        let mut trace = Trace {
            request_id: "buffered",
            started_at: "2026-12-20T12:15:00Z",
            bucket_utc: "2026-12-20T12:00:00Z",
            client: Some("pi"),
            task_id: None,
            served_node: Some("local"),
            requested_model: Some("m"),
            served_model: Some("m"),
            engine_family: Some("splash-m3-plus"),
            engine_version: Some("1.9.0"),
            protocol: "/v1/chat/completions",
            streaming: false,
            status_code: Some(200),
            prompt_tokens: Some(10),
            completion_tokens: Some(50),
            latency_ms: Some(1000),
            ttft_ms: Some(100),
            error_type: None,
        };
        insert_trace(&pool, &trace).await.unwrap();
        // Streaming with tiny decode window (<50ms) should be excluded.
        trace.request_id = "tiny";
        trace.streaming = true;
        trace.latency_ms = Some(120);
        trace.ttft_ms = Some(100);
        insert_trace(&pool, &trace).await.unwrap();
        // Valid streaming request: 100 tokens over 500ms = 200 tok/s.
        trace.request_id = "valid";
        trace.completion_tokens = Some(100);
        trace.latency_ms = Some(600);
        trace.ttft_ms = Some(100);
        insert_trace(&pool, &trace).await.unwrap();
        let row: (i64, i64, i64) = sqlx::query_as(
            "SELECT decode_tokens_sum, decode_duration_ms_sum, decode_samples FROM usage_hourly",
        )
        .fetch_one(&pool)
        .await
        .unwrap();
        assert_eq!(row, (100, 500, 1));
    }
}
