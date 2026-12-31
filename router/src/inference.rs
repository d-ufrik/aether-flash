//! Native Splash protocol relay and bounded response-usage observation.
//!
//! Stream lifecycle follows Desktop's `AuditingStream`; byte framing and
//! nullable usage are adapted for Splash's native protocol responses.

use std::{
    net::SocketAddr,
    pin::Pin,
    sync::{
        atomic::{AtomicUsize, Ordering},
        Arc,
    },
    task::{Context, Poll},
    time::Instant,
};

use axum::{
    body::Body,
    extract::{rejection::JsonRejection, Extension, State},
    http::{header, HeaderMap, StatusCode},
    response::{IntoResponse, Response},
    Json,
};
use bytes::Bytes;
use chrono::Utc;
use futures_util::Stream;
use serde_json::{json, Value};
use tokio::sync::RwLock;
use uuid::Uuid;

use crate::{
    audit::{AuditEvent, AuditSender},
    catalog,
    keys::KeyId,
    peers::{PeerLease, PeerRegistry, RouteDecision, RoutingMode},
};

/// Live model selection shared by the supervisor and request handlers.
pub type SharedEngine = Arc<RwLock<Option<Engine>>>;

#[derive(Clone)]
pub struct InferenceState {
    pub engine: SharedEngine,
    pub peers: PeerRegistry,
    pub audit: AuditSender,
}

fn extract_target_header(headers: &HeaderMap) -> Option<String> {
    let raw = headers.get("x-aether-target")?.to_str().ok()?.trim();
    if raw.is_empty()
        || raw.len() > 32
        || !raw
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
    {
        return None;
    }
    Some(raw.to_owned())
}

fn extract_task_id(headers: &HeaderMap) -> Option<String> {
    let raw = headers.get("x-aether-task-id")?.to_str().ok()?.trim();
    let cleaned = raw.strip_prefix("task-").unwrap_or(raw);
    if cleaned.is_empty()
        || cleaned.len() > 64
        || !cleaned
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
    {
        return None;
    }
    Some(cleaned.to_owned())
}

fn record_rejection(
    audit: &AuditSender,
    client: &str,
    path: &str,
    status: StatusCode,
    error: &str,
    start: Instant,
) {
    let now = Utc::now();
    audit.submit(AuditEvent {
        request_id: Uuid::new_v4().to_string(),
        started_at: now.to_rfc3339(),
        bucket_utc: now.format("%Y-%m-%dT%H:00:00Z").to_string(),
        client: Some(client.to_owned()),
        task_id: None,
        served_node: None,
        requested_model: None,
        served_model: None,
        engine_family: None,
        engine_version: None,
        protocol: path.to_owned(),
        streaming: false,
        status_code: Some(i64::from(status.as_u16())),
        prompt_tokens: None,
        completion_tokens: None,
        latency_ms: Some(elapsed_ms(start)),
        ttft_ms: None,
        error_type: Some(error.to_owned()),
    });
}

/// Fixed local engine connection for the initial development relay.
#[derive(Clone)]
pub struct Engine {
    endpoint: String,
    alias: String,
    public_name: String,
    model: String,
    engine_family: Option<String>,
    engine_version: Option<String>,
    client: reqwest::Client,
    audit: AuditSender,
    splash_key: Option<String>,
    in_flight: Arc<AtomicUsize>,
}

impl Engine {
    /// Validate the explicit loopback endpoint and candidate model before use.
    pub fn new(address: SocketAddr, model: String, audit: AuditSender) -> anyhow::Result<Self> {
        anyhow::ensure!(
            address.ip().is_loopback() && address.port() != 0,
            "Splash endpoint must be loopback with a nonzero port"
        );
        let entry = catalog::find_model(&model)
            .ok_or_else(|| anyhow::anyhow!("model is not in Flash's candidate allowlist"))?;
        let client = reqwest::Client::builder()
            .no_proxy()
            .redirect(reqwest::redirect::Policy::none())
            .connect_timeout(std::time::Duration::from_secs(5))
            .build()?;
        Ok(Self {
            endpoint: format!("http://{address}"),
            alias: entry.alias.to_owned(),
            public_name: entry.family.to_owned(),
            model: entry.engine_id.to_owned(),
            engine_family: None,
            engine_version: None,
            client,
            audit,
            splash_key: None,
            in_flight: Arc::default(),
        })
    }

    // The caller must hold the active engine read lock while taking a lease.
    fn lease(&self) -> RequestLease {
        self.in_flight.fetch_add(1, Ordering::Relaxed);
        RequestLease(self.in_flight.clone())
    }

    pub(crate) fn has_active_requests(&self) -> bool {
        self.in_flight.load(Ordering::Relaxed) != 0
    }

    pub(crate) fn in_flight_count(&self) -> usize {
        self.in_flight.load(Ordering::Relaxed)
    }

    pub fn with_splash_key(mut self, key: String) -> Self {
        self.splash_key = Some(key);
        self
    }

    pub fn with_provenance(mut self, family: Option<String>, version: Option<String>) -> Self {
        self.engine_family = family;
        self.engine_version = version;
        self
    }

    pub(crate) fn client(&self) -> &reqwest::Client {
        &self.client
    }
    pub(crate) fn endpoint(&self) -> &str {
        &self.endpoint
    }
    pub(crate) fn model(&self) -> &str {
        &self.model
    }
    pub(crate) fn authorize(&self, request: reqwest::RequestBuilder) -> reqwest::RequestBuilder {
        match &self.splash_key {
            Some(key) => request.bearer_auth(key),
            None => request,
        }
    }
}

struct RequestLease(Arc<AtomicUsize>);

impl Drop for RequestLease {
    fn drop(&mut self) {
        self.0.fetch_sub(1, Ordering::Relaxed);
    }
}

/// Expose the selected model from local engine or paired remote peer(s).
pub async fn models(State(state): State<InferenceState>, headers: HeaderMap) -> Response {
    let target_hdr = extract_target_header(&headers);
    let mode = state.peers.routing_mode().await;
    let engine = state.engine.read().await.clone();

    let prefer_remote = if mode == RoutingMode::RemoteOnly {
        true
    } else {
        match target_hdr.as_deref().map(str::to_ascii_lowercase).as_deref() {
            Some("local") => false,
            Some(_) => true,
            None => engine.is_none() && mode != RoutingMode::LocalOnly,
        }
    };

    if prefer_remote {
        if let Some(peer) = state.peers.first_healthy_peer().await {
            if let Ok(resp) = state
                .peers
                .client()
                .get(format!("{}/v1/models", peer.url))
                .bearer_auth(&peer.api_key)
                .timeout(std::time::Duration::from_secs(5))
                .send()
                .await
            {
                if resp.status().is_success() {
                    if let Ok(val) = resp.json::<Value>().await {
                        return Json(val).into_response();
                    }
                }
            }
        }
        if mode == RoutingMode::RemoteOnly {
            return (
                StatusCode::SERVICE_UNAVAILABLE,
                Json(json!({"error":{"message":"Remote Aether Flash peer is unavailable"}})),
            )
                .into_response();
        }
    }

    let Some(engine) = engine else {
        return Json(json!({"object": "list", "data": []})).into_response();
    };
    let response = match engine
        .authorize(engine.client.get(format!("{}/v1/models", engine.endpoint)))
        .timeout(std::time::Duration::from_secs(5))
        .send()
        .await
    {
        Ok(response) if response.status().is_success() => response,
        _ => {
            return (
                StatusCode::SERVICE_UNAVAILABLE,
                Json(json!({"error":{"message":"Splash is unavailable"}})),
            )
                .into_response()
        }
    };
    let value: Value = match response.json().await {
        Ok(value) => value,
        Err(_) => {
            return (
                StatusCode::BAD_GATEWAY,
                Json(json!({"error":{"message":"Splash returned an invalid model list"}})),
            )
                .into_response()
        }
    };
    let models: Vec<Value> = value
        .get("data")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter(|entry| entry.get("id").and_then(Value::as_str) == Some(engine.model.as_str()))
        .cloned()
        .map(|mut entry| {
            if let Some(obj) = entry.as_object_mut() {
                obj.insert("id".into(), Value::String(engine.public_name.clone()));
            }
            entry
        })
        .collect();
    Json(json!({"object": "list", "data": models})).into_response()
}

/// Relay an authenticated OpenAI Chat, Responses, or Anthropic Messages request.
pub async fn relay(
    State(state): State<InferenceState>,
    Extension(key): Extension<KeyId>,
    headers: HeaderMap,
    uri: axum::http::Uri,
    body: Result<Json<Value>, JsonRejection>,
) -> Response {
    let start = Instant::now();
    let Json(mut body) = match body {
        Ok(body) => body,
        Err(error) => {
            record_rejection(
                &state.audit,
                &key.name,
                uri.path(),
                error.status(),
                "invalid_request",
                start,
            );
            return error.into_response();
        }
    };
    let target_hdr = extract_target_header(&headers);
    let local_snap = {
        let active = state.engine.read().await;
        active
            .as_ref()
            .map(|e| (e.clone(), e.in_flight_count()))
    };
    let decision = state
        .peers
        .select_target(
            target_hdr.as_deref(),
            local_snap.is_some(),
            local_snap.as_ref().map_or(0, |(_, n)| *n),
            4,
        )
        .await;

    match decision {
        RouteDecision::Error(code, msg) => {
            record_rejection(
                &state.audit,
                &key.name,
                uri.path(),
                code,
                "engine_unavailable",
                start,
            );
            return (code, Json(json!({"error":{"message": msg}}))).into_response();
        }
        RouteDecision::Remote(peer) => {
            let peer_lease = peer.lease();
            let Some(object) = body.as_object_mut() else {
                record_rejection(
                    &state.audit,
                    &key.name,
                    uri.path(),
                    StatusCode::BAD_REQUEST,
                    "invalid_request",
                    start,
                );
                return (
                    StatusCode::BAD_REQUEST,
                    Json(json!({"error":{"message":"Request must be a JSON object"}})),
                )
                    .into_response();
            };
            let requested = object
                .get("model")
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_owned();
            if requested.is_empty() {
                if let Some(ref m) = peer.model {
                    object.insert("model".into(), Value::String(m.clone()));
                }
            }
            let streaming = object
                .get("stream")
                .and_then(Value::as_bool)
                .unwrap_or(false);
            let path = uri.path();
            if streaming && path == "/v1/chat/completions" {
                let options = object.entry("stream_options").or_insert_with(|| json!({}));
                if let Some(options) = options.as_object_mut() {
                    options.entry("include_usage").or_insert(Value::Bool(true));
                }
            }
            let now = Utc::now();
            let task_id = extract_task_id(&headers);
            let served_model = peer
                .model
                .clone()
                .or_else(|| (!requested.is_empty()).then_some(requested.clone()));
            let event = AuditEvent {
                request_id: Uuid::new_v4().to_string(),
                started_at: now.to_rfc3339(),
                bucket_utc: now.format("%Y-%m-%dT%H:00:00Z").to_string(),
                client: Some(key.name),
                task_id: task_id.clone(),
                served_node: Some(peer.name.clone()),
                requested_model: if requested.is_empty() { served_model.clone() } else { Some(requested) },
                served_model,
                engine_family: Some(format!("peer:{}", peer.name)),
                engine_version: None,
                protocol: path.to_owned(),
                streaming,
                status_code: None,
                prompt_tokens: None,
                completion_tokens: None,
                latency_ms: None,
                ttft_ms: None,
                error_type: None,
            };
            let mut upstream = state
                .peers
                .client()
                .post(format!("{}{path}", peer.url))
                .bearer_auth(&peer.api_key)
                .json(&body);
            for name in ["anthropic-version", "anthropic-beta", "x-aether-task-id"] {
                if let Some(value) = headers.get(name) {
                    upstream = upstream.header(name, value);
                }
            }
            let upstream = match upstream.send().await {
                Ok(response) => response,
                Err(error) => {
                    tracing::warn!(%error, peer = %peer.name, "Remote Flash peer request failed");
                    let mut event = event;
                    event.status_code = Some(502);
                    event.error_type = Some("peer_unavailable".into());
                    event.latency_ms = Some(elapsed_ms(start));
                    state.audit.submit(event);
                    return (
                        StatusCode::BAD_GATEWAY,
                        Json(json!({"error":{"message": format!("Remote peer '{}' is unavailable", peer.name)}})),
                    )
                        .into_response();
                }
            };
            let status = upstream.status();
            let content_type = upstream.headers().get(header::CONTENT_TYPE).cloned();
            let mut event = event;
            event.status_code = Some(i64::from(status.as_u16()));
            if status.is_client_error() {
                event.error_type = Some("upstream_client_error".into());
            } else if status.is_server_error() {
                event.error_type = Some("upstream_server_error".into());
            }
            let request_id = event.request_id.clone();
            let observer = ObservedStream {
                _lease: None,
                _peer_lease: Some(peer_lease),
                inner: Box::pin(upstream.bytes_stream()),
                event: Some(event),
                audit: state.audit.clone(),
                start,
                streaming,
                buffer: Vec::new(),
                discarded: false,
                ended: false,
            };
            let mut response = Response::new(Body::from_stream(observer));
            *response.status_mut() = status;
            if let Some(value) = content_type {
                response.headers_mut().insert(header::CONTENT_TYPE, value);
            }
            if let Ok(value) = request_id.parse() {
                response.headers_mut().insert("x-request-id", value);
            }
            if let Ok(value) = peer.name.parse() {
                response.headers_mut().insert("x-aether-served-node", value);
            }
            return response;
        }
        RouteDecision::Local => {}
    }

    let selected = {
        let active = state.engine.read().await;
        active
            .as_ref()
            .map(|engine| (engine.clone(), engine.lease()))
    };
    let Some((engine, lease)) = selected else {
        record_rejection(
            &state.audit,
            &key.name,
            uri.path(),
            StatusCode::SERVICE_UNAVAILABLE,
            "engine_unavailable",
            start,
        );
        return (
            StatusCode::SERVICE_UNAVAILABLE,
            Json(json!({"error":{"message":"No Flash engine is configured"}})),
        )
            .into_response();
    };
    let Some(object) = body.as_object_mut() else {
        record_rejection(
            &state.audit,
            &key.name,
            uri.path(),
            StatusCode::BAD_REQUEST,
            "invalid_request",
            start,
        );
        return (
            StatusCode::BAD_REQUEST,
            Json(json!({"error":{"message":"Request must be a JSON object"}})),
        )
            .into_response();
    };
    let requested = object.get("model").and_then(Value::as_str).unwrap_or("");
    if !requested.is_empty()
        && requested != engine.public_name
        && requested != engine.model
        && requested != engine.alias
    {
        record_rejection(
            &state.audit,
            &key.name,
            uri.path(),
            StatusCode::NOT_FOUND,
            "model_not_selected",
            start,
        );
        return (
            StatusCode::NOT_FOUND,
            Json(json!({"error":{"message":"Model is not the selected Flash model"}})),
        )
            .into_response();
    }
    let requested_model = if requested.is_empty()
        || requested == engine.model
        || requested == engine.alias
        || requested == engine.public_name
    {
        engine.public_name.clone()
    } else {
        requested.to_owned()
    };
    object.insert("model".into(), Value::String(engine.model.clone()));
    let streaming = object
        .get("stream")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let path = uri.path();
    if streaming && path == "/v1/chat/completions" {
        let options = object.entry("stream_options").or_insert_with(|| json!({}));
        if let Some(options) = options.as_object_mut() {
            options.entry("include_usage").or_insert(Value::Bool(true));
        }
    }
    let now = Utc::now();
    let task_id = extract_task_id(&headers);
    let event = AuditEvent {
        request_id: Uuid::new_v4().to_string(),
        started_at: now.to_rfc3339(),
        bucket_utc: now.format("%Y-%m-%dT%H:00:00Z").to_string(),
        client: Some(key.name),
        task_id,
        served_node: Some("local".into()),
        requested_model: Some(requested_model),
        served_model: Some(engine.public_name.clone()),
        engine_family: engine.engine_family.clone(),
        engine_version: engine.engine_version.clone(),
        protocol: path.to_owned(),
        streaming,
        status_code: None,
        prompt_tokens: None,
        completion_tokens: None,
        latency_ms: None,
        ttft_ms: None,
        error_type: None,
    };
    let mut upstream = engine
        .authorize(engine.client.post(format!("{}{path}", engine.endpoint)))
        .json(&body);
    // Never forward the Flash credential to Splash.
    for name in ["anthropic-version", "anthropic-beta"] {
        if let Some(value) = headers.get(name) {
            upstream = upstream.header(name, value);
        }
    }
    let upstream = match upstream.send().await {
        Ok(response) => response,
        Err(error) => {
            tracing::warn!(%error, "Splash request failed");
            let mut event = event;
            event.status_code = Some(502);
            event.error_type = Some("upstream_unavailable".into());
            event.latency_ms = Some(elapsed_ms(start));
            engine.audit.submit(event);
            return (
                StatusCode::BAD_GATEWAY,
                Json(json!({"error":{"message":"Splash is unavailable"}})),
            )
                .into_response();
        }
    };
    let status = upstream.status();
    let content_type = upstream.headers().get(header::CONTENT_TYPE).cloned();
    let mut event = event;
    event.status_code = Some(i64::from(status.as_u16()));
    if status.is_client_error() {
        event.error_type = Some("upstream_client_error".into());
    } else if status.is_server_error() {
        event.error_type = Some("upstream_server_error".into());
    }
    let request_id = event.request_id.clone();
    let observer = ObservedStream {
        _lease: Some(lease),
        _peer_lease: None,
        inner: Box::pin(upstream.bytes_stream()),
        event: Some(event),
        audit: engine.audit,
        start,
        streaming,
        buffer: Vec::new(),
        discarded: false,
        ended: false,
    };
    let mut response = Response::new(Body::from_stream(observer));
    *response.status_mut() = status;
    if let Some(value) = content_type {
        response.headers_mut().insert(header::CONTENT_TYPE, value);
    }
    if let Ok(value) = request_id.parse() {
        response.headers_mut().insert("x-request-id", value);
    }
    response
}

fn elapsed_ms(start: Instant) -> i64 {
    i64::try_from(start.elapsed().as_millis()).unwrap_or(i64::MAX)
}

type UpstreamStream = Pin<Box<dyn Stream<Item = Result<Bytes, reqwest::Error>> + Send>>;
const MAX_OBSERVED_BYTES: usize = 1024 * 1024;

struct ObservedStream {
    _lease: Option<RequestLease>,
    _peer_lease: Option<PeerLease>,
    inner: UpstreamStream,
    event: Option<AuditEvent>,
    audit: AuditSender,
    start: Instant,
    streaming: bool,
    buffer: Vec<u8>,
    discarded: bool,
    ended: bool,
}

impl ObservedStream {
    fn parse_usage(&mut self, bytes: &[u8]) {
        let Ok(value) = serde_json::from_slice::<Value>(bytes) else {
            return;
        };
        let Some(event) = self.event.as_mut() else {
            return;
        };
        // The first SSE frame can be metadata or prompt progress. Only record
        // TTFT for a recognizable generated delta; otherwise leave it unknown.
        if self.streaming && event.ttft_ms.is_none() {
            let text = |pointer: &str| {
                value
                    .pointer(pointer)
                    .and_then(Value::as_str)
                    .is_some_and(|s| !s.is_empty())
            };
            let token_delta = text("/choices/0/delta/content")
                || text("/choices/0/delta/reasoning_content")
                || value
                    .pointer("/choices/0/delta/tool_calls")
                    .and_then(Value::as_array)
                    .is_some_and(|calls| !calls.is_empty())
                || text("/delta/text")
                || text("/delta/thinking")
                || text("/delta/partial_json")
                || (value
                    .get("type")
                    .and_then(Value::as_str)
                    .is_some_and(|kind| kind.ends_with(".delta"))
                    && value
                        .get("delta")
                        .and_then(Value::as_str)
                        .is_some_and(|s| !s.is_empty()));
            if token_delta {
                event.ttft_ms = Some(elapsed_ms(self.start));
            }
        }
        // Chat: usage; Responses: response.usage; Messages: message.usage
        // at start and usage at message_delta. Preserve previously seen fields.
        let usage = value
            .get("usage")
            .or_else(|| value.pointer("/response/usage"))
            .or_else(|| value.pointer("/message/usage"));
        if let Some(usage) = usage {
            if let Some(count) = usage
                .get("prompt_tokens")
                .or_else(|| usage.get("input_tokens"))
                .and_then(Value::as_i64)
                .filter(|n| *n >= 0)
            {
                // Anthropic reports uncached input separately from cache reads.
                let total = if event.protocol == "/v1/messages" {
                    let cached = usage
                        .get("cache_read_input_tokens")
                        .and_then(Value::as_i64)
                        .filter(|n| *n >= 0)
                        .unwrap_or(0);
                    let created = usage
                        .get("cache_creation_input_tokens")
                        .and_then(Value::as_i64)
                        .filter(|n| *n >= 0)
                        .unwrap_or(0);
                    count
                        .checked_add(cached)
                        .and_then(|n| n.checked_add(created))
                } else {
                    Some(count)
                };
                event.prompt_tokens = total;
            }
            if let Some(count) = usage
                .get("completion_tokens")
                .or_else(|| usage.get("output_tokens"))
                .and_then(Value::as_i64)
                .filter(|n| *n >= 0)
            {
                event.completion_tokens = Some(count);
            }
        }
    }

    fn observe(&mut self, bytes: &[u8]) {
        if self.streaming {
            for segment in bytes.split_inclusive(|byte| *byte == b'\n') {
                let complete = segment.last() == Some(&b'\n');
                if self.discarded {
                    if complete {
                        self.discarded = false;
                    }
                    continue;
                }
                if self.buffer.len().saturating_add(segment.len()) > MAX_OBSERVED_BYTES {
                    self.buffer.clear();
                    self.discarded = !complete;
                    continue;
                }
                self.buffer.extend_from_slice(segment);
                if complete {
                    let line = std::mem::take(&mut self.buffer);
                    let line = line.strip_suffix(b"\n").unwrap_or(&line);
                    let line = line.strip_suffix(b"\r").unwrap_or(line);
                    if let Some(data) = line.strip_prefix(b"data:") {
                        self.parse_usage(data.strip_prefix(b" ").unwrap_or(data));
                    }
                }
            }
        } else if !self.discarded {
            if self.buffer.len().saturating_add(bytes.len()) > MAX_OBSERVED_BYTES {
                self.buffer.clear();
                self.discarded = true;
            } else {
                self.buffer.extend_from_slice(bytes);
            }
        }
    }

    fn finish(&mut self, error: Option<&str>) {
        if !self.streaming && !self.discarded {
            let bytes = std::mem::take(&mut self.buffer);
            self.parse_usage(&bytes);
        }
        if let Some(mut event) = self.event.take() {
            event.latency_ms = Some(elapsed_ms(self.start));
            if let Some(error) = error {
                event.error_type = Some(error.into());
            }
            self.audit.submit(event);
        }
    }
}

impl Stream for ObservedStream {
    type Item = Result<Bytes, reqwest::Error>;
    fn poll_next(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Option<Self::Item>> {
        match self.inner.as_mut().poll_next(cx) {
            Poll::Ready(Some(Ok(bytes))) => {
                self.observe(&bytes);
                Poll::Ready(Some(Ok(bytes)))
            }
            Poll::Ready(Some(Err(error))) => {
                self.ended = true;
                self.finish(Some("upstream_stream_error"));
                Poll::Ready(Some(Err(error)))
            }
            Poll::Ready(None) => {
                self.ended = true;
                self.finish(None);
                Poll::Ready(None)
            }
            Poll::Pending => Poll::Pending,
        }
    }
}

impl Drop for ObservedStream {
    fn drop(&mut self) {
        if !self.ended {
            self.finish(Some("client_disconnected"));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::{Engine, ObservedStream, MAX_OBSERVED_BYTES};
    use crate::audit::{self, AuditEvent};
    use futures_util::stream;
    use sqlx::sqlite::SqlitePoolOptions;
    use std::{net::SocketAddr, time::Instant};

    #[tokio::test]
    async fn records_authenticated_request_when_engine_is_absent() {
        use super::{relay, InferenceState};
        use crate::keys::KeyId;
        use axum::{
            extract::{Extension, State},
            http::{HeaderMap, StatusCode, Uri},
            Json,
        };
        let pool = SqlitePoolOptions::new()
            .max_connections(1)
            .connect("sqlite::memory:")
            .await
            .unwrap();
        sqlx::migrate!("./migrations").run(&pool).await.unwrap();
        let (sender, _, task) = audit::spawn(pool.clone(), 4);
        let state = InferenceState {
            engine: std::sync::Arc::new(tokio::sync::RwLock::new(None)),
            peers: crate::peers::PeerRegistry::load(&std::env::temp_dir().join(format!("flash-inf-test-{}", uuid::Uuid::new_v4()))),
            audit: sender.clone(),
        };
        let key = KeyId {
            id: "test".into(),
            name: "codex".into(),
            scope: "inference".into(),
        };
        let response = relay(
            State(state),
            Extension(key),
            HeaderMap::new(),
            Uri::from_static("/v1/responses"),
            Ok(Json(serde_json::json!({"model": "candidate"}))),
        )
        .await;
        assert_eq!(response.status(), StatusCode::SERVICE_UNAVAILABLE);
        drop(sender);
        task.await.unwrap();
        let row: (String, i64, String) =
            sqlx::query_as("SELECT client, status_code, error_type FROM usage_traces")
                .fetch_one(&pool)
                .await
                .unwrap();
        assert_eq!(row, ("codex".into(), 503, "engine_unavailable".into()));
    }

    #[tokio::test]
    async fn observes_split_sse_and_recovers_after_oversized_line() {
        let pool = SqlitePoolOptions::new()
            .max_connections(1)
            .connect("sqlite::memory:")
            .await
            .unwrap();
        sqlx::migrate!("./migrations").run(&pool).await.unwrap();
        let (sender, _, task) = audit::spawn(pool.clone(), 4);
        let event = AuditEvent {
            request_id: "request".into(),
            started_at: "2026-12-20T12:15:00Z".into(),
            bucket_utc: "2026-12-20T12:00:00Z".into(),
            client: None,
            task_id: None,
            served_node: None,
            requested_model: None,
            served_model: None,
            engine_family: None,
            engine_version: None,
            protocol: "messages".into(),
            streaming: true,
            status_code: Some(200),
            prompt_tokens: None,
            completion_tokens: None,
            latency_ms: None,
            ttft_ms: None,
            error_type: None,
        };
        let mut observed = ObservedStream {
            _lease: None,
            _peer_lease: None,
            inner: Box::pin(stream::pending()),
            event: Some(event),
            audit: sender.clone(),
            start: Instant::now(),
            streaming: true,
            buffer: Vec::new(),
            discarded: false,
            ended: false,
        };
        observed.observe(b"data: {\"message\":{\"usage\":{\"input_");
        observed.observe(b"tokens\":12}}}\r\n\r\n");
        observed.observe(&vec![b'x'; MAX_OBSERVED_BYTES + 1]);
        observed.observe(b"discard rest\ndata: {\"usage\":{\"output_tokens\":7}}\n\n");
        observed.ended = true;
        observed.finish(None);
        drop(observed);
        drop(sender);
        task.await.unwrap();
        let usage: (Option<i64>, Option<i64>) = sqlx::query_as(
            "SELECT prompt_tokens, completion_tokens FROM usage_traces WHERE request_id='request'",
        )
        .fetch_one(&pool)
        .await
        .unwrap();
        assert_eq!(usage, (Some(12), Some(7)));
    }

    #[tokio::test]
    async fn refuses_non_loopback_and_unlisted_models() {
        let pool = SqlitePoolOptions::new()
            .max_connections(1)
            .connect("sqlite::memory:")
            .await
            .unwrap();
        let (sender, _, task) = audit::spawn(pool, 2);
        let loopback: SocketAddr = "127.0.0.1:8000".parse().unwrap();
        let remote: SocketAddr = "192.0.2.1:8000".parse().unwrap();
        let model = "mlx-community/Qwen4-35B-A3B-4bit";
        assert!(Engine::new(remote, model.into(), sender.clone()).is_err());
        assert!(Engine::new(loopback, "unlisted/model".into(), sender.clone()).is_err());
        assert!(Engine::new(loopback, model.into(), sender.clone()).is_ok());
        drop(sender);
        task.await.unwrap();
    }
}
