//! Flash API keys, using Aether core's hash and Desktop's UUID key pattern.

use std::{collections::HashMap, sync::Arc};

use serde_json::json;
use sha2::{Digest, Sha256};

pub(crate) fn sha256_hex(data: &str) -> String {
    let mut h = Sha256::new();
    h.update(data.as_bytes());
    h.finalize().iter().map(|b| format!("{b:02x}")).collect()
}

fn unauthorized() -> Response {
    (
        StatusCode::UNAUTHORIZED,
        Json(json!({
            "error": {
                "message": "Invalid or missing API key",
                "type": "authentication_error",
                "code": 401
            }
        })),
    )
        .into_response()
}
use anyhow::{Context, Result};
use axum::{
    extract::{Path, State},
    http::{header, HeaderMap, HeaderValue, Request, StatusCode},
    middleware::Next,
    response::{IntoResponse, Response},
    Json,
};
use serde::{Deserialize, Serialize};
use sqlx::SqlitePool;
use tokio::sync::RwLock;
use uuid::Uuid;

/// Active hashes are loaded once and changed together with local key updates.
#[derive(Clone)]
pub struct Keys {
    pool: SqlitePool,
    hashes: Arc<RwLock<HashMap<String, KeyId>>>,
}

#[derive(Serialize, sqlx::FromRow)]
pub struct KeyInfo {
    id: String,
    name: String,
    scope: String,
    created_at: String,
}

#[derive(Deserialize)]
pub struct CreateKey {
    name: String,
    #[serde(default)]
    scope: Option<String>,
}

#[derive(Serialize)]
pub struct CreatedKey {
    id: String,
    name: String,
    scope: String,
    key: String,
}

fn validate_name(name: &str) -> Result<()> {
    anyhow::ensure!(
        !name.trim().is_empty() && name.len() <= 128,
        "key name must contain 1–128 bytes"
    );
    Ok(())
}

fn normalize_scope(scope: Option<&str>) -> Result<&'static str> {
    match scope.unwrap_or("admin") {
        "admin" => Ok("admin"),
        "inference" => Ok("inference"),
        other => anyhow::bail!("invalid key scope '{other}'; expected 'admin' or 'inference'"),
    }
}

/// Create one Flash key in the supplied database. The plaintext is returned once.
pub async fn create_key(pool: &SqlitePool, name: &str) -> Result<CreatedKey> {
    create_key_with_scope(pool, name, "admin").await
}

/// Create one Flash key with an explicit scope (`admin` or `inference`).
pub async fn create_key_with_scope(
    pool: &SqlitePool,
    name: &str,
    scope: &str,
) -> Result<CreatedKey> {
    validate_name(name)?;
    let scope = normalize_scope(Some(scope))?;
    let id = Uuid::new_v4().to_string();
    let key = format!("sk-flash-{}", Uuid::new_v4().simple());
    sqlx::query("INSERT INTO api_keys (id, name, key_hash, scope) VALUES (?, ?, ?, ?)")
        .bind(&id)
        .bind(name)
        .bind(sha256_hex(&key))
        .bind(scope)
        .execute(pool)
        .await
        .context("saving Flash API key")?;
    Ok(CreatedKey {
        id,
        name: name.to_owned(),
        scope: scope.to_owned(),
        key,
    })
}

impl Keys {
    /// Load the active key set before accepting requests.
    pub async fn load(pool: SqlitePool) -> Result<Self> {
        let rows: Vec<(String, String, String, String)> =
            sqlx::query_as("SELECT key_hash, id, name, scope FROM api_keys")
                .fetch_all(&pool)
                .await?;
        Ok(Self {
            pool,
            hashes: Arc::new(RwLock::new(
                rows.into_iter()
                    .map(|(hash, id, name, scope)| (hash, KeyId { id, name, scope }))
                    .collect(),
            )),
        })
    }
}

/// Validate Bearer or Anthropic x-api-key credentials entirely in memory.
pub async fn require_key(
    State(keys): State<Keys>,
    mut request: Request<axum::body::Body>,
    next: Next,
) -> Response {
    let token = request
        .headers()
        .get("x-api-key")
        .and_then(|h| h.to_str().ok())
        .or_else(|| {
            request
                .headers()
                .get(header::AUTHORIZATION)
                .and_then(|h| h.to_str().ok())
                .and_then(|v| v.strip_prefix("Bearer "))
        });
    let Some(token) = token.filter(|value| value.starts_with("sk-flash-") && value.len() == 41)
    else {
        return unauthorized();
    };
    let id = keys.hashes.read().await.get(&sha256_hex(token)).cloned();
    match id {
        Some(id) => {
            request.extensions_mut().insert(id);
            next.run(request).await
        }
        None => unauthorized(),
    }
}

/// Validate that the authenticated key has `admin` scope (for management/Usage).
pub async fn require_admin(
    State(keys): State<Keys>,
    mut request: Request<axum::body::Body>,
    next: Next,
) -> Response {
    let token = request
        .headers()
        .get("x-api-key")
        .and_then(|h| h.to_str().ok())
        .or_else(|| {
            request
                .headers()
                .get(header::AUTHORIZATION)
                .and_then(|h| h.to_str().ok())
                .and_then(|v| v.strip_prefix("Bearer "))
        });
    let Some(token) = token.filter(|value| value.starts_with("sk-flash-") && value.len() == 41)
    else {
        return unauthorized();
    };
    let id = keys.hashes.read().await.get(&sha256_hex(token)).cloned();
    match id {
        Some(id) if id.scope == "admin" => {
            request.extensions_mut().insert(id);
            next.run(request).await
        }
        Some(_) => (
            StatusCode::FORBIDDEN,
            Json(serde_json::json!({"error":{"message":"Admin scope required"}})),
        )
            .into_response(),
        None => unauthorized(),
    }
}

/// Key identifier attached to an authenticated request.
#[derive(Clone, Debug)]
pub struct KeyId {
    pub id: String,
    pub name: String,
    pub scope: String,
}

pub async fn list(State(keys): State<Keys>) -> Result<Json<Vec<KeyInfo>>, StatusCode> {
    let rows =
        sqlx::query_as("SELECT id, name, scope, created_at FROM api_keys ORDER BY created_at, id")
            .fetch_all(&keys.pool)
            .await
            .map_err(|error| {
                tracing::error!(%error, "key list failed");
                StatusCode::INTERNAL_SERVER_ERROR
            })?;
    Ok(Json(rows))
}

pub async fn create(State(keys): State<Keys>, Json(input): Json<CreateKey>) -> Response {
    if validate_name(&input.name).is_err() {
        return StatusCode::UNPROCESSABLE_ENTITY.into_response();
    }
    let Ok(scope) = normalize_scope(input.scope.as_deref()) else {
        return StatusCode::UNPROCESSABLE_ENTITY.into_response();
    };
    let mut hashes = keys.hashes.write().await;
    match create_key_with_scope(&keys.pool, &input.name, scope).await {
        Ok(created) => {
            hashes.insert(
                sha256_hex(&created.key),
                KeyId {
                    id: created.id.clone(),
                    name: created.name.clone(),
                    scope: created.scope.clone(),
                },
            );
            let mut headers = HeaderMap::new();
            headers.insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
            (StatusCode::CREATED, headers, Json(created)).into_response()
        }
        Err(error) => {
            tracing::error!(%error, "key creation failed");
            StatusCode::INTERNAL_SERVER_ERROR.into_response()
        }
    }
}

pub async fn revoke(State(keys): State<Keys>, Path(id): Path<String>) -> StatusCode {
    let mut hashes = keys.hashes.write().await;
    match sqlx::query("DELETE FROM api_keys WHERE id = ?")
        .bind(&id)
        .execute(&keys.pool)
        .await
    {
        Ok(result) if result.rows_affected() > 0 => {
            hashes.retain(|_, value| value.id != id);
            StatusCode::NO_CONTENT
        }
        Ok(_) => StatusCode::NOT_FOUND,
        Err(error) => {
            tracing::error!(%error, "key revocation failed");
            StatusCode::INTERNAL_SERVER_ERROR
        }
    }
}

#[cfg(test)]
mod tests {
    use axum::{
        body::Body,
        http::{Request, StatusCode},
        middleware,
        routing::get,
        Router,
    };
    use http_body_util::BodyExt;
    use sqlx::sqlite::SqlitePoolOptions;
    use tower::ServiceExt;

    use super::{create, create_key, list, require_key, revoke, Keys};

    #[tokio::test]
    async fn key_routes_require_auth_and_revoke_immediately() {
        let pool = SqlitePoolOptions::new()
            .max_connections(1)
            .connect("sqlite::memory:")
            .await
            .unwrap();
        sqlx::migrate!("./migrations").run(&pool).await.unwrap();
        let original = create_key(&pool, "bootstrap").await.unwrap();
        let keys = Keys::load(pool.clone()).await.unwrap();
        let app = Router::new()
            .route("/api/keys", get(list).post(create))
            .route("/api/keys/:id", axum::routing::delete(revoke))
            .route_layer(middleware::from_fn_with_state(keys.clone(), require_key))
            .with_state(keys);
        let response = app
            .clone()
            .oneshot(
                Request::builder()
                    .uri("/api/keys")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::UNAUTHORIZED);
        let response = app
            .clone()
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/api/keys")
                    .header("authorization", format!("Bearer {}", original.key))
                    .header("content-type", "application/json")
                    .body(Body::from(r#"{"name":"pi"}"#))
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::CREATED);
        assert_eq!(response.headers()["cache-control"], "no-store");
        let data: serde_json::Value =
            serde_json::from_slice(&response.into_body().collect().await.unwrap().to_bytes())
                .unwrap();
        let next = data["key"].as_str().unwrap();
        let response = app
            .clone()
            .oneshot(
                Request::builder()
                    .method("DELETE")
                    .uri(format!("/api/keys/{}", original.id))
                    .header("x-api-key", next)
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::NO_CONTENT);
        let response = app
            .oneshot(
                Request::builder()
                    .uri("/api/keys")
                    .header("authorization", format!("Bearer {}", original.key))
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::UNAUTHORIZED);
        let (stored,): (String,) = sqlx::query_as("SELECT key_hash FROM api_keys")
            .fetch_one(&pool)
            .await
            .unwrap();
        assert_ne!(stored, next, "plaintext must not be saved");
    }

    #[tokio::test]
    async fn inference_scoped_key_is_forbidden_on_admin_routes() {
        let pool = SqlitePoolOptions::new()
            .max_connections(1)
            .connect("sqlite::memory:")
            .await
            .unwrap();
        sqlx::migrate!("./migrations").run(&pool).await.unwrap();
        let inf = super::create_key_with_scope(&pool, "lan-agent", "inference")
            .await
            .unwrap();
        let keys = Keys::load(pool).await.unwrap();
        let app = Router::new()
            .route("/api/keys", get(list))
            .route_layer(middleware::from_fn_with_state(
                keys.clone(),
                super::require_admin,
            ))
            .with_state(keys);
        let response = app
            .oneshot(
                Request::builder()
                    .uri("/api/keys")
                    .header("authorization", format!("Bearer {}", inf.key))
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::FORBIDDEN);
    }
}
