//! LAN Peer Registry, Routing Modes & Background Health Poller for Aether Flash.
//!
//! Stores paired LAN peers in `<support_dir>/peers.json` (`0600`), never returns
//! bearer keys over `/api/peers` or `aether-flash status`, and keeps all hot-path
//! target selection in memory with zero DB or disk I/O.

use std::{
    collections::HashMap,
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
    sync::{
        atomic::{AtomicUsize, Ordering},
        Arc,
    },
    time::Duration,
};

use anyhow::{Context, Result};
use axum::{
    extract::{Path as AxumPath, State},
    http::StatusCode,
    response::IntoResponse,
    Json,
};
use serde::{Deserialize, Serialize};
use serde_json::json;
use tokio::sync::RwLock;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "snake_case")]
pub enum RoutingMode {
    #[default]
    LocalOnly,
    RemoteOnly,
    BothBalanced,
    BothRoundRobin,
}

impl RoutingMode {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::LocalOnly => "local_only",
            Self::RemoteOnly => "remote_only",
            Self::BothBalanced => "both_balanced",
            Self::BothRoundRobin => "both_round_robin",
        }
    }
}

/// Persisted peer entry (`0600` on disk in `peers.json`).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PeerConfig {
    pub name: String,
    pub url: String,
    pub api_key: String,
    #[serde(default = "default_true")]
    pub enabled: bool,
    #[serde(default = "default_slots")]
    pub slots: usize,
}

fn default_true() -> bool {
    true
}

fn default_slots() -> usize {
    4
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct PersistedPeersFile {
    #[serde(default)]
    pub local_node_name: String,
    #[serde(default)]
    pub routing_mode: RoutingMode,
    #[serde(default)]
    pub peers: Vec<PeerConfig>,
}

/// Live health snapshot refreshed off the hot path every 10s.
#[derive(Debug, Clone, Default)]
pub struct PeerHealthSnapshot {
    pub healthy: bool,
    pub version: Option<String>,
    pub model: Option<String>,
    pub context_length: Option<u64>,
    pub last_error: Option<String>,
}

/// Sanitized public DTO — NEVER contains `api_key`.
#[derive(Debug, Clone, Serialize)]
pub struct PeerPublicInfo {
    pub name: String,
    pub url: String,
    pub enabled: bool,
    pub healthy: bool,
    pub version: Option<String>,
    pub model: Option<String>,
    pub context_length: Option<u64>,
    pub slots: usize,
    pub in_flight: usize,
    pub last_error: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
pub struct PeersStatusResponse {
    pub local_node_name: String,
    pub routing_mode: RoutingMode,
    pub peers: Vec<PeerPublicInfo>,
}

#[derive(Debug, Clone)]
pub struct ActivePeerTarget {
    pub name: String,
    pub url: String,
    pub api_key: String,
    pub model: Option<String>,
    pub in_flight: Arc<AtomicUsize>,
}

impl ActivePeerTarget {
    pub fn lease(&self) -> PeerLease {
        self.in_flight.fetch_add(1, Ordering::Relaxed);
        PeerLease(self.in_flight.clone())
    }
}

pub struct PeerLease(Arc<AtomicUsize>);

impl Drop for PeerLease {
    fn drop(&mut self) {
        self.0.fetch_sub(1, Ordering::Relaxed);
    }
}

#[derive(Debug)]
pub enum RouteDecision {
    Local,
    Remote(ActivePeerTarget),
    Error(StatusCode, String),
}

struct PeerRuntime {
    config: PeerConfig,
    health: PeerHealthSnapshot,
    in_flight: Arc<AtomicUsize>,
}

struct PeerRegistryInner {
    local_node_name: String,
    routing_mode: RoutingMode,
    peers: Vec<PeerRuntime>,
}

#[derive(Clone)]
pub struct PeerRegistry {
    path: PathBuf,
    client: reqwest::Client,
    inner: Arc<RwLock<PeerRegistryInner>>,
    rr_counter: Arc<AtomicUsize>,
}

pub fn normalize_node_name(raw: &str) -> Result<String> {
    let trimmed = raw.trim().to_ascii_lowercase();
    anyhow::ensure!(
        !trimmed.is_empty() && trimmed.len() <= 32,
        "peer name must be 1..32 characters"
    );
    anyhow::ensure!(
        trimmed
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-' || b == b'_'),
        "peer name may only contain lowercase letters, digits, '-' or '_'"
    );
    anyhow::ensure!(
        !matches!(trimmed.as_str(), "local" | "remote" | "auto"),
        "peer name '{trimmed}' is reserved"
    );
    Ok(trimmed)
}

pub fn normalize_peer_url(raw: &str) -> Result<String> {
    let trimmed = raw.trim().trim_end_matches('/');
    anyhow::ensure!(
        trimmed.starts_with("http://") || trimmed.starts_with("https://"),
        "peer URL must start with http:// or https://"
    );
    let parsed = reqwest::Url::parse(trimmed).context("invalid peer URL")?;
    anyhow::ensure!(parsed.host_str().is_some(), "peer URL must include a host");
    Ok(trimmed.to_owned())
}

fn default_local_node_name() -> String {
    let host = std::env::var("COMPUTERNAME")
        .ok()
        .or_else(|| {
            std::process::Command::new("scutil")
                .args(["--get", "LocalHostName"])
                .output()
                .ok()
                .filter(|o| o.status.success())
                .and_then(|o| String::from_utf8(o.stdout).ok())
        })
        .unwrap_or_else(|| "mac".to_owned());
    let cleaned: String = host
        .trim()
        .to_ascii_lowercase()
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || c == '-' || c == '_' {
                c
            } else {
                '-'
            }
        })
        .take(28)
        .collect();
    if cleaned.is_empty() {
        "mac".to_owned()
    } else {
        cleaned
    }
}

impl PeerRegistry {
    pub fn load(support_dir: &Path) -> Self {
        let path = support_dir.join("peers.json");
        let persisted = std::fs::read_to_string(&path)
            .ok()
            .and_then(|raw| serde_json::from_str::<PersistedPeersFile>(&raw).ok())
            .unwrap_or_default();

        let local_node_name = if persisted.local_node_name.trim().is_empty() {
            default_local_node_name()
        } else {
            persisted.local_node_name.trim().to_owned()
        };

        let peers = persisted
            .peers
            .into_iter()
            .map(|cfg| PeerRuntime {
                config: cfg,
                health: PeerHealthSnapshot::default(),
                in_flight: Arc::default(),
            })
            .collect();

        let client = reqwest::Client::builder()
            .no_proxy()
            .redirect(reqwest::redirect::Policy::none())
            .connect_timeout(Duration::from_secs(3))
            .build()
            .expect("peer HTTP client");

        Self {
            path,
            client,
            inner: Arc::new(RwLock::new(PeerRegistryInner {
                local_node_name,
                routing_mode: persisted.routing_mode,
                peers,
            })),
            rr_counter: Arc::new(AtomicUsize::new(0)),
        }
    }

    pub fn client(&self) -> &reqwest::Client {
        &self.client
    }

    async fn persist_locked(path: &Path, inner: &PeerRegistryInner) -> Result<()> {
        let file = PersistedPeersFile {
            local_node_name: inner.local_node_name.clone(),
            routing_mode: inner.routing_mode,
            peers: inner.peers.iter().map(|p| p.config.clone()).collect(),
        };
        if let Some(parent) = path.parent() {
            let _ = std::fs::create_dir_all(parent);
        }
        let tmp = path.with_extension("json.tmp");
        let body = serde_json::to_string_pretty(&file)?;
        std::fs::write(&tmp, format!("{body}\n"))?;
        let _ = std::fs::set_permissions(&tmp, std::fs::Permissions::from_mode(0o600));
        std::fs::rename(&tmp, path)?;
        Ok(())
    }

    pub async fn status(&self) -> PeersStatusResponse {
        let guard = self.inner.read().await;
        PeersStatusResponse {
            local_node_name: guard.local_node_name.clone(),
            routing_mode: guard.routing_mode,
            peers: guard
                .peers
                .iter()
                .map(|p| PeerPublicInfo {
                    name: p.config.name.clone(),
                    url: p.config.url.clone(),
                    enabled: p.config.enabled,
                    healthy: p.health.healthy,
                    version: p.health.version.clone(),
                    model: p.health.model.clone(),
                    context_length: p.health.context_length,
                    slots: p.config.slots.max(1),
                    in_flight: p.in_flight.load(Ordering::Relaxed),
                    last_error: p.health.last_error.clone(),
                })
                .collect(),
        }
    }

    pub async fn routing_mode(&self) -> RoutingMode {
        self.inner.read().await.routing_mode
    }

    pub async fn first_healthy_peer(&self) -> Option<ActivePeerTarget> {
        let guard = self.inner.read().await;
        guard
            .peers
            .iter()
            .find(|p| p.config.enabled && p.health.healthy)
            .or_else(|| guard.peers.iter().find(|p| p.config.enabled))
            .map(Self::to_target)
    }

    fn to_target(p: &PeerRuntime) -> ActivePeerTarget {
        ActivePeerTarget {
            name: p.config.name.clone(),
            url: p.config.url.clone(),
            api_key: p.config.api_key.clone(),
            model: p.health.model.clone(),
            in_flight: p.in_flight.clone(),
        }
    }

    /// Select which node should serve an inference request.
    /// Zero DB or disk I/O — reads only in-memory registry + atomic counters.
    pub async fn select_target(
        &self,
        header_target: Option<&str>,
        local_available: bool,
        local_in_flight: usize,
        local_slots: usize,
    ) -> RouteDecision {
        let guard = self.inner.read().await;

        // 1. Explicit per-request header override (`X-Aether-Target`).
        // Hard rule: when the user explicitly sets RoutingMode::RemoteOnly, NEVER route to
        // `local` even if an agent sends `X-Aether-Target: local` (agents often pass `--target local`
        // thinking "local Flash"); fall through to remote peer selection instead.
        if let Some(raw) = header_target.map(str::trim).filter(|s| !s.is_empty()) {
            let lower = raw.to_ascii_lowercase();
            if lower == "local" {
                if guard.routing_mode != RoutingMode::RemoteOnly {
                    return if local_available {
                        RouteDecision::Local
                    } else {
                        RouteDecision::Error(
                            StatusCode::SERVICE_UNAVAILABLE,
                            "Local Flash engine is not running (explicit target: local)".into(),
                        )
                    };
                }
                // Fall through to RemoteOnly selection below.
            } else if lower == "remote" {
                if let Some(peer) = guard
                    .peers
                    .iter()
                    .find(|p| p.config.enabled && p.health.healthy)
                    .or_else(|| guard.peers.iter().find(|p| p.config.enabled))
                {
                    return RouteDecision::Remote(Self::to_target(peer));
                }
                return RouteDecision::Error(
                    StatusCode::SERVICE_UNAVAILABLE,
                    "No enabled remote Aether Flash peer is configured".into(),
                );
            } else if lower != "auto" {
                if let Some(peer) = guard
                    .peers
                    .iter()
                    .find(|p| p.config.name.eq_ignore_ascii_case(&lower))
                {
                    if !peer.config.enabled {
                        return RouteDecision::Error(
                            StatusCode::SERVICE_UNAVAILABLE,
                            format!("Peer '{}' is currently disabled in Settings", peer.config.name),
                        );
                    }
                    return RouteDecision::Remote(Self::to_target(peer));
                }
                return RouteDecision::Error(
                    StatusCode::NOT_FOUND,
                    format!("Unknown Aether Flash peer target '{raw}'"),
                );
            }
        }

        // 2. Global routing mode.
        let healthy_peers: Vec<&PeerRuntime> = guard
            .peers
            .iter()
            .filter(|p| p.config.enabled && p.health.healthy)
            .collect();
        let enabled_peers: Vec<&PeerRuntime> =
            guard.peers.iter().filter(|p| p.config.enabled).collect();
        let candidate_peers = if !healthy_peers.is_empty() {
            healthy_peers
        } else {
            enabled_peers
        };

        match guard.routing_mode {
            RoutingMode::LocalOnly => {
                if local_available {
                    RouteDecision::Local
                } else {
                    RouteDecision::Error(
                        StatusCode::SERVICE_UNAVAILABLE,
                        "No Flash engine is configured".into(),
                    )
                }
            }
            RoutingMode::RemoteOnly => {
                if let Some(peer) = candidate_peers
                    .iter()
                    .min_by_key(|p| p.in_flight.load(Ordering::Relaxed))
                {
                    RouteDecision::Remote(Self::to_target(peer))
                } else {
                    RouteDecision::Error(
                        StatusCode::SERVICE_UNAVAILABLE,
                        "Routing mode is Remote Only, but no enabled LAN peer is configured".into(),
                    )
                }
            }
            RoutingMode::BothBalanced => {
                if !local_available && candidate_peers.is_empty() {
                    return RouteDecision::Error(
                        StatusCode::SERVICE_UNAVAILABLE,
                        "Neither local Flash engine nor any LAN peer is available".into(),
                    );
                }
                if !local_available {
                    let best = candidate_peers
                        .iter()
                        .min_by_key(|p| p.in_flight.load(Ordering::Relaxed))
                        .unwrap();
                    return RouteDecision::Remote(Self::to_target(best));
                }
                if candidate_peers.is_empty() {
                    return RouteDecision::Local;
                }
                // Pick lowest utilization (in_flight / slots) across local + healthy peers.
                let local_ratio = local_in_flight as f64 / (local_slots.max(1) as f64);
                let mut best_peer: Option<(&PeerRuntime, f64)> = None;
                for peer in &candidate_peers {
                    let ratio = peer.in_flight.load(Ordering::Relaxed) as f64
                        / (peer.config.slots.max(1) as f64);
                    if best_peer.is_none_or(|(_, best_r)| ratio < best_r) {
                        best_peer = Some((*peer, ratio));
                    }
                }
                if let Some((peer, peer_ratio)) = best_peer {
                    if peer_ratio < local_ratio {
                        return RouteDecision::Remote(Self::to_target(peer));
                    }
                }
                RouteDecision::Local
            }
            RoutingMode::BothRoundRobin => {
                let total = usize::from(local_available) + candidate_peers.len();
                if total == 0 {
                    return RouteDecision::Error(
                        StatusCode::SERVICE_UNAVAILABLE,
                        "Neither local Flash engine nor any LAN peer is available".into(),
                    );
                }
                let tick = self.rr_counter.fetch_add(1, Ordering::Relaxed) % total;
                if local_available && tick == 0 {
                    RouteDecision::Local
                } else {
                    let idx = if local_available { tick - 1 } else { tick };
                    RouteDecision::Remote(Self::to_target(candidate_peers[idx]))
                }
            }
        }
    }

    pub async fn probe_peer(&self, url: &str, api_key: &str) -> PeerHealthSnapshot {
        let mut snap = PeerHealthSnapshot::default();
        let health_resp = self
            .client
            .get(format!("{url}/health"))
            .timeout(Duration::from_secs(3))
            .send()
            .await;
        match health_resp {
            Ok(resp) if resp.status().is_success() => {
                if let Ok(val) = resp.json::<serde_json::Value>().await {
                    snap.version = val
                        .get("version")
                        .and_then(serde_json::Value::as_str)
                        .map(str::to_owned);
                }
            }
            Ok(resp) => {
                snap.last_error = Some(format!("HTTP {} on /health", resp.status()));
                return snap;
            }
            Err(err) => {
                snap.last_error = Some(err.to_string());
                return snap;
            }
        }

        let models_resp = self
            .client
            .get(format!("{url}/v1/models"))
            .bearer_auth(api_key)
            .timeout(Duration::from_secs(4))
            .send()
            .await;
        match models_resp {
            Ok(resp) if resp.status().is_success() => {
                snap.healthy = true;
                if let Ok(val) = resp.json::<serde_json::Value>().await {
                    if let Some(first) = val
                        .get("data")
                        .and_then(serde_json::Value::as_array)
                        .and_then(|arr| arr.first())
                    {
                        snap.model = first
                            .get("id")
                            .and_then(serde_json::Value::as_str)
                            .map(str::to_owned);
                        snap.context_length = first
                            .get("context_length")
                            .and_then(serde_json::Value::as_u64);
                    }
                }
            }
            Ok(resp) => {
                snap.last_error = Some(format!("HTTP {} on /v1/models (check peer key)", resp.status()));
            }
            Err(err) => {
                snap.last_error = Some(err.to_string());
            }
        }
        snap
    }

    pub async fn refresh_all_health(&self) {
        let targets: Vec<(String, String, String)> = {
            let guard = self.inner.read().await;
            guard
                .peers
                .iter()
                .filter(|p| p.config.enabled)
                .map(|p| (p.config.name.clone(), p.config.url.clone(), p.config.api_key.clone()))
                .collect()
        };
        if targets.is_empty() {
            return;
        }
        let mut results: HashMap<String, PeerHealthSnapshot> = HashMap::new();
        for (name, url, key) in targets {
            let snap = self.probe_peer(&url, &key).await;
            results.insert(name, snap);
        }
        let mut guard = self.inner.write().await;
        for peer in &mut guard.peers {
            if let Some(snap) = results.remove(&peer.config.name) {
                peer.health = snap;
            }
        }
    }

    pub fn spawn_health_poller(&self) -> tokio::task::JoinHandle<()> {
        let registry = self.clone();
        tokio::spawn(async move {
            registry.refresh_all_health().await;
            let mut interval = tokio::time::interval(Duration::from_secs(10));
            interval.tick().await;
            loop {
                interval.tick().await;
                registry.refresh_all_health().await;
            }
        })
    }
}

// --- Loopback Admin HTTP Handlers (/api/peers) ---

#[derive(Deserialize)]
pub struct UpdatePeersRequest {
    pub local_node_name: Option<String>,
    pub routing_mode: Option<RoutingMode>,
    pub upsert_peer: Option<UpsertPeerInput>,
}

#[derive(Deserialize)]
pub struct UpsertPeerInput {
    pub name: String,
    pub url: String,
    pub api_key: Option<String>,
    #[serde(default = "default_true")]
    pub enabled: bool,
    #[serde(default = "default_slots")]
    pub slots: usize,
}

#[derive(Deserialize)]
pub struct TestPeerRequest {
    pub url: String,
    pub api_key: String,
}

pub async fn get_peers(State(registry): State<PeerRegistry>) -> Json<PeersStatusResponse> {
    Json(registry.status().await)
}

pub async fn update_peers(
    State(registry): State<PeerRegistry>,
    Json(input): Json<UpdatePeersRequest>,
) -> impl IntoResponse {
    {
        let mut guard = registry.inner.write().await;
        if let Some(node_name) = input.local_node_name {
            let trimmed = node_name.trim();
            if !trimmed.is_empty() && trimmed.len() <= 32 {
                guard.local_node_name = trimmed.to_owned();
            }
        }
        if let Some(mode) = input.routing_mode {
            guard.routing_mode = mode;
        }
        if let Some(up) = input.upsert_peer {
            let name = match normalize_node_name(&up.name) {
                Ok(n) => n,
                Err(e) => {
                    return (StatusCode::BAD_REQUEST, Json(json!({"error":{"message": e.to_string()}}))).into_response();
                }
            };
            let url = match normalize_peer_url(&up.url) {
                Ok(u) => u,
                Err(e) => {
                    return (StatusCode::BAD_REQUEST, Json(json!({"error":{"message": e.to_string()}}))).into_response();
                }
            };
            if let Some(existing) = guard.peers.iter_mut().find(|p| p.config.name == name) {
                existing.config.url = url;
                if let Some(k) = up.api_key.map(|s| s.trim().to_owned()).filter(|s| !s.is_empty()) {
                    existing.config.api_key = k;
                }
                existing.config.enabled = up.enabled;
                existing.config.slots = up.slots.clamp(1, 64);
            } else {
                let api_key = up.api_key.unwrap_or_default().trim().to_owned();
                if api_key.is_empty() {
                    return (
                        StatusCode::BAD_REQUEST,
                        Json(json!({"error":{"message":"api_key is required when adding a new peer"}})),
                    )
                        .into_response();
                }
                guard.peers.push(PeerRuntime {
                    config: PeerConfig {
                        name,
                        url,
                        api_key,
                        enabled: up.enabled,
                        slots: up.slots.clamp(1, 64),
                    },
                    health: PeerHealthSnapshot::default(),
                    in_flight: Arc::default(),
                });
            }
        }
        if let Err(err) = PeerRegistry::persist_locked(&registry.path, &guard).await {
            return (
                StatusCode::INTERNAL_SERVER_ERROR,
                Json(json!({"error":{"message": format!("failed to save peers.json: {err}")}})),
            )
                .into_response();
        }
    }
    registry.refresh_all_health().await;
    Json(registry.status().await).into_response()
}

pub async fn delete_peer(
    State(registry): State<PeerRegistry>,
    AxumPath(name): AxumPath<String>,
) -> impl IntoResponse {
    {
        let mut guard = registry.inner.write().await;
        let before = guard.peers.len();
        guard
            .peers
            .retain(|p| !p.config.name.eq_ignore_ascii_case(name.trim()));
        if guard.peers.len() == before {
            return (
                StatusCode::NOT_FOUND,
                Json(json!({"error":{"message": format!("Peer '{name}' not found")}})),
            )
                .into_response();
        }
        if let Err(err) = PeerRegistry::persist_locked(&registry.path, &guard).await {
            return (
                StatusCode::INTERNAL_SERVER_ERROR,
                Json(json!({"error":{"message": format!("failed to save peers.json: {err}")}})),
            )
                .into_response();
        }
    }
    Json(registry.status().await).into_response()
}

pub async fn test_peer(
    State(registry): State<PeerRegistry>,
    Json(input): Json<TestPeerRequest>,
) -> impl IntoResponse {
    let url = match normalize_peer_url(&input.url) {
        Ok(u) => u,
        Err(e) => {
            return (
                StatusCode::BAD_REQUEST,
                Json(json!({"error":{"message": e.to_string()}})),
            )
                .into_response();
        }
    };
    let snap = registry.probe_peer(&url, input.api_key.trim()).await;
    Json(json!({
        "healthy": snap.healthy,
        "version": snap.version,
        "model": snap.model,
        "context_length": snap.context_length,
        "error": snap.last_error,
    }))
    .into_response()
}

#[cfg(test)]
mod tests {
    use super::*;

    async fn make_registry_with_peer(mode: RoutingMode) -> PeerRegistry {
        let dir = std::env::temp_dir().join(format!("flash-peers-test-{}", uuid::Uuid::new_v4()));
        let _ = std::fs::create_dir_all(&dir);
        let reg = PeerRegistry::load(&dir);
        {
            let mut g = reg.inner.write().await;
            g.routing_mode = mode;
            g.peers.push(PeerRuntime {
                config: PeerConfig {
                    name: "sun".into(),
                    url: "http://sun.local:8281".into(),
                    api_key: "sk-flash-secret-key-should-never-leak-123".into(),
                    enabled: true,
                    slots: 4,
                },
                health: PeerHealthSnapshot {
                    healthy: true,
                    version: Some("0.6.30".into()),
                    model: Some("Qwen4-35B-A3B".into()),
                    context_length: Some(262144),
                    last_error: None,
                },
                in_flight: Arc::default(),
            });
        }
        reg
    }

    #[tokio::test]
    async fn status_never_exposes_peer_api_keys() {
        let reg = make_registry_with_peer(RoutingMode::BothBalanced).await;
        let json_str = serde_json::to_string(&reg.status().await).unwrap();
        assert!(!json_str.contains("sk-flash-secret"));
        assert!(json_str.contains("\"name\":\"sun\""));
        assert!(json_str.contains("\"routing_mode\":\"both_balanced\""));
    }

    #[tokio::test]
    async fn explicit_header_overrides_routing_mode() {
        let reg = make_registry_with_peer(RoutingMode::LocalOnly).await;
        match reg.select_target(Some("sun"), true, 0, 4).await {
            RouteDecision::Remote(p) => assert_eq!(p.name, "sun"),
            other => panic!("expected Remote(sun), got {other:?}"),
        }
        match reg.select_target(Some("remote"), true, 0, 4).await {
            RouteDecision::Remote(p) => assert_eq!(p.name, "sun"),
            other => panic!("expected Remote(sun), got {other:?}"),
        }
        match reg.select_target(Some("nonexistent"), true, 0, 4).await {
            RouteDecision::Error(code, _) => assert_eq!(code, StatusCode::NOT_FOUND),
            other => panic!("expected 404, got {other:?}"),
        }
    }

    #[tokio::test]
    async fn both_balanced_splits_load_across_local_and_peer() {
        let reg = make_registry_with_peer(RoutingMode::BothBalanced).await;
        // Both idle -> local first
        assert!(matches!(reg.select_target(None, true, 0, 4).await, RouteDecision::Local));
        // Local has 1 in-flight, peer has 0 -> picks peer ("one for each")
        match reg.select_target(None, true, 1, 4).await {
            RouteDecision::Remote(p) => assert_eq!(p.name, "sun"),
            other => panic!("expected Remote(sun), got {other:?}"),
        }
        // Local unavailable -> falls back to peer
        match reg.select_target(None, false, 0, 4).await {
            RouteDecision::Remote(p) => assert_eq!(p.name, "sun"),
            other => panic!("expected Remote(sun), got {other:?}"),
        }
    }

    #[tokio::test]
    async fn both_round_robin_alternates_local_and_peer() {
        let reg = make_registry_with_peer(RoutingMode::BothRoundRobin).await;
        let d1 = reg.select_target(None, true, 0, 4).await;
        let d2 = reg.select_target(None, true, 0, 4).await;
        let d3 = reg.select_target(None, true, 0, 4).await;
        assert!(matches!(d1, RouteDecision::Local));
        assert!(matches!(d2, RouteDecision::Remote(_)));
        assert!(matches!(d3, RouteDecision::Local));
    }

    #[tokio::test]
    async fn remote_only_never_routes_local_even_with_local_header() {
        let reg = make_registry_with_peer(RoutingMode::RemoteOnly).await;
        // Even with local_available=true and explicit X-Aether-Target: local, RemoteOnly MUST route to sun.
        match reg.select_target(Some("local"), true, 0, 4).await {
            RouteDecision::Remote(p) => assert_eq!(p.name, "sun"),
            other => panic!("expected Remote(sun) under RemoteOnly, got {other:?}"),
        }
        match reg.select_target(None, true, 0, 4).await {
            RouteDecision::Remote(p) => assert_eq!(p.name, "sun"),
            other => panic!("expected Remote(sun) under RemoteOnly, got {other:?}"),
        }
    }
}
