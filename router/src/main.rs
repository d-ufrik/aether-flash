pub mod audit;
pub mod catalog;
pub mod downloader;
pub mod hardware;
mod inference;
pub mod keys;
pub mod peers;
pub mod storage;
mod supervisor;
pub mod updater;
mod usage;

use std::{
    net::{Ipv4Addr, SocketAddr, SocketAddrV4},
    path::{Path, PathBuf},
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc,
    },
};

use anyhow::{Context, Result};
use axum::{
    extract::State,
    http::StatusCode,
    middleware,
    response::{IntoResponse, Response},
    routing::{get, post},
    Json, Router,
};
use serde::Serialize;
use tokio::sync::RwLock;
use tracing::info;
use tracing_subscriber::EnvFilter;

#[derive(Serialize)]
struct Health {
    status: &'static str,
    version: &'static str,
    bind_mode: &'static str,
    host_supported: bool,
    engine_track: Option<&'static str>,
    inference: &'static str,
    audit_dropped: u64,
    audit_lost: u64,
}

#[derive(Clone)]
struct HealthState {
    counters: audit::Counters,
    engine: inference::SharedEngine,
    host: hardware::HostHardware,
    lan_active: Arc<AtomicBool>,
}

async fn health(State(state): State<HealthState>) -> Json<Health> {
    let bind_mode = if state.lan_active.load(Ordering::Relaxed) {
        "lan"
    } else {
        "loopback"
    };
    Json(Health {
        status: "ok",
        version: env!("CARGO_PKG_VERSION"),
        bind_mode,
        host_supported: state.host.supported,
        engine_track: state.host.track.map(hardware::EngineTrack::as_str),
        inference: if state.engine.read().await.is_some() {
            "configured_unverified"
        } else {
            "not_configured"
        },
        audit_dropped: state.counters.dropped.load(Ordering::Relaxed),
        audit_lost: state.counters.lost.load(Ordering::Relaxed),
    })
}

#[derive(Serialize)]
struct NetworkStatusResponse {
    local_bind: String,
    lan_enabled: bool,
    lan_bind: Option<String>,
    lan_host: Option<String>,
    lan_port: Option<u16>,
}

#[derive(serde::Deserialize)]
#[serde(deny_unknown_fields)]
struct UpdateLanRequest {
    enabled: bool,
}

struct ActiveLanServer {
    addr: SocketAddr,
    shutdown_tx: Option<tokio::sync::oneshot::Sender<()>>,
    task: tokio::task::JoinHandle<()>,
}

#[derive(Clone)]
struct LanController {
    local_addr: SocketAddr,
    runtime_path: PathBuf,
    lan_router: Router,
    lan_active: Arc<AtomicBool>,
    active: Arc<tokio::sync::Mutex<Option<ActiveLanServer>>>,
}

impl LanController {
    fn new(
        local_addr: SocketAddr,
        runtime_path: PathBuf,
        lan_router: Router,
        lan_active: Arc<AtomicBool>,
    ) -> Self {
        Self {
            local_addr,
            runtime_path,
            lan_router,
            lan_active,
            active: Arc::new(tokio::sync::Mutex::new(None)),
        }
    }

    async fn status(&self) -> NetworkStatusResponse {
        let guard = self.active.lock().await;
        let lan_addr = guard.as_ref().map(|s| s.addr);
        NetworkStatusResponse {
            local_bind: self.local_addr.to_string(),
            lan_enabled: lan_addr.is_some(),
            lan_bind: lan_addr.map(|a| a.to_string()),
            lan_host: lan_addr.map(|_| detect_lan_hostname()),
            lan_port: lan_addr.map(|a| a.port()),
        }
    }

    async fn set_enabled(&self, enabled: bool) -> Result<NetworkStatusResponse> {
        let mut guard = self.active.lock().await;
        if enabled {
            if guard.is_none() {
                let listener = bind_lan_listener(self.local_addr.port()).await?;
                let addr = listener.local_addr()?;
                let (shutdown_tx, shutdown_rx) = tokio::sync::oneshot::channel::<()>();
                let router = self.lan_router.clone();
                let task = tokio::spawn(async move {
                    let server = axum::serve(listener, router).with_graceful_shutdown(async {
                        let _ = shutdown_rx.await;
                    });
                    if let Err(error) = server.await {
                        tracing::warn!(%error, "LAN listener exited with error");
                    }
                });
                info!(address = %addr, "Flash LAN listener started");
                *guard = Some(ActiveLanServer {
                    addr,
                    shutdown_tx: Some(shutdown_tx),
                    task,
                });
                self.lan_active.store(true, Ordering::Relaxed);
            }
        } else if let Some(mut active) = guard.take() {
            if let Some(tx) = active.shutdown_tx.take() {
                let _ = tx.send(());
            }
            let _ = tokio::time::timeout(std::time::Duration::from_secs(5), active.task).await;
            self.lan_active.store(false, Ordering::Relaxed);
            info!(address = %active.addr, "Flash LAN listener stopped");
        }
        let lan_addr = guard.as_ref().map(|s| s.addr);
        drop(guard);
        let _ = write_runtime_file(&self.runtime_path, self.local_addr, lan_addr);
        Ok(self.status().await)
    }

    async fn shutdown(&self) {
        let _ = self.set_enabled(false).await;
    }
}

async fn get_network_status(State(lan): State<LanController>) -> Json<NetworkStatusResponse> {
    Json(lan.status().await)
}

async fn update_lan_status(
    State(lan): State<LanController>,
    Json(req): Json<UpdateLanRequest>,
) -> Response {
    match lan.set_enabled(req.enabled).await {
        Ok(status) => Json(status).into_response(),
        Err(error) => (
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(serde_json::json!({ "error": error.to_string() })),
        )
            .into_response(),
    }
}

fn detect_lan_hostname() -> String {
    if let Ok(output) = std::process::Command::new("scutil")
        .args(["--get", "LocalHostName"])
        .output()
    {
        if output.status.success() {
            let name = String::from_utf8_lossy(&output.stdout).trim().to_owned();
            if !name.is_empty() {
                return format!("{name}.local");
            }
        }
    }
    "localhost".to_owned()
}

async fn bind_loopback_listener(explicit: Option<SocketAddr>) -> Result<tokio::net::TcpListener> {
    if let Some(addr) = explicit {
        return tokio::net::TcpListener::bind(addr)
            .await
            .with_context(|| format!("binding Flash router to {addr}"));
    }
    for port in 8281_u16..=8299 {
        let addr = SocketAddr::V4(SocketAddrV4::new(Ipv4Addr::LOCALHOST, port));
        if let Ok(listener) = tokio::net::TcpListener::bind(addr).await {
            return Ok(listener);
        }
    }
    let fallback = SocketAddr::V4(SocketAddrV4::new(Ipv4Addr::LOCALHOST, 0));
    tokio::net::TcpListener::bind(fallback)
        .await
        .context("binding Flash router to an ephemeral loopback port")
}

async fn bind_lan_listener(exclude_port: u16) -> Result<tokio::net::TcpListener> {
    for port in 8288_u16..=8309 {
        if port == exclude_port {
            continue;
        }
        let addr = SocketAddr::V4(SocketAddrV4::new(Ipv4Addr::UNSPECIFIED, port));
        if let Ok(listener) = tokio::net::TcpListener::bind(addr).await {
            return Ok(listener);
        }
    }
    anyhow::bail!("no free LAN port available in 8288..8309")
}

fn probe_free_splash_addr(exclude_port: u16) -> SocketAddr {
    for port in 8282_u16..=8319 {
        if port == exclude_port {
            continue;
        }
        let addr = SocketAddr::V4(SocketAddrV4::new(Ipv4Addr::LOCALHOST, port));
        if std::net::TcpListener::bind(addr).is_ok() {
            return addr;
        }
    }
    SocketAddr::V4(SocketAddrV4::new(Ipv4Addr::LOCALHOST, 8282))
}

fn write_runtime_file(path: &Path, local_addr: SocketAddr, lan_addr: Option<SocketAddr>) -> Result<()> {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent)?;
    }
    let payload = serde_json::json!({
        "pid": std::process::id(),
        "local_bind": local_addr.to_string(),
        "local_url": format!("http://{local_addr}"),
        "lan_enabled": lan_addr.is_some(),
        "lan_bind": lan_addr.map(|a| a.to_string()),
        "lan_host": lan_addr.map(|_| detect_lan_hostname()),
        "lan_port": lan_addr.map(|a| a.port()),
        "version": env!("CARGO_PKG_VERSION"),
    });
    let tmp = path.with_extension("json.tmp");
    std::fs::write(&tmp, serde_json::to_string_pretty(&payload)? + "\n")?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(&tmp, std::fs::Permissions::from_mode(0o600));
    }
    std::fs::rename(&tmp, path)?;
    Ok(())
}

#[derive(serde::Deserialize)]
#[serde(deny_unknown_fields)]
struct UpdateSettingsRequest {
    #[serde(default)]
    schema_version: Option<u32>,
    #[serde(default)]
    models_dir: Option<String>,
    #[serde(default)]
    cdn_base_url: Option<String>,
    #[serde(default)]
    retention_days: Option<u32>,
    #[serde(default)]
    default_max_context: Option<u32>,
    #[serde(default)]
    reset_default_max_context: bool,
    #[serde(default)]
    default_max_concurrent_requests: Option<u32>,
}

#[derive(Serialize)]
struct SettingsResponse {
    schema_version: u32,
    models_dir: Option<String>,
    cdn_base_url: String,
    retention_days: Option<u32>,
    default_max_context: Option<u32>,
    default_max_concurrent_requests: Option<u32>,
}

#[derive(Clone)]
struct SettingsState {
    pool: sqlx::SqlitePool,
    downloads: downloader::DownloadManager,
}

async fn get_settings(
    State(state): State<SettingsState>,
) -> Result<Json<SettingsResponse>, StatusCode> {
    let map = storage::get_all_settings(&state.pool)
        .await
        .map_err(|error| {
            tracing::error!(%error, "reading Flash settings failed");
            StatusCode::INTERNAL_SERVER_ERROR
        })?;
    let string = |key: &str| -> Result<Option<String>, StatusCode> {
        match map.get(key) {
            None => Ok(None),
            Some(value) => value.as_str().map(|s| Some(s.to_owned())).ok_or_else(|| {
                tracing::error!(setting = key, "stored setting has the wrong type");
                StatusCode::INTERNAL_SERVER_ERROR
            }),
        }
    };
    let number = |key: &str| -> Result<Option<u32>, StatusCode> {
        match map.get(key) {
            None => Ok(None),
            Some(value) => value
                .as_u64()
                .and_then(|n| u32::try_from(n).ok())
                .map(Some)
                .ok_or_else(|| {
                    tracing::error!(setting = key, "stored setting has the wrong type or range");
                    StatusCode::INTERNAL_SERVER_ERROR
                }),
        }
    };
    Ok(Json(SettingsResponse {
        schema_version: 1,
        models_dir: string("models_dir")?,
        cdn_base_url: state.downloads.cdn_base_url().await,
        retention_days: number("retention_days")?,
        default_max_context: number("default_max_context")?,
        default_max_concurrent_requests: number("default_max_concurrent_requests")?,
    }))
}

async fn update_settings(
    State(state): State<SettingsState>,
    Json(req): Json<UpdateSettingsRequest>,
) -> Response {
    if req.schema_version.is_some_and(|version| version != 1) {
        return (
            StatusCode::UNPROCESSABLE_ENTITY,
            Json(serde_json::json!({"error": "unsupported settings schema_version"})),
        )
            .into_response();
    }
    let mut values = Vec::new();
    if req.reset_default_max_context && req.default_max_context.is_some() {
        return (
            StatusCode::UNPROCESSABLE_ENTITY,
            Json(serde_json::json!({"error": "cannot set and reset default_max_context together"})),
        )
            .into_response();
    }
    if let Some(dir) = req.models_dir {
        let path = PathBuf::from(&dir);
        if let Err(error) = storage::validate_models_dir(&path) {
            return (
                StatusCode::UNPROCESSABLE_ENTITY,
                Json(serde_json::json!({"error": error.to_string()})),
            )
                .into_response();
        }
        let Ok(dir_json) = serde_json::to_string(&path) else {
            return StatusCode::UNPROCESSABLE_ENTITY.into_response();
        };
        values.push(("models_dir".to_owned(), dir_json));
        // Apply together to the catalog, downloader and supervisor at the next
        // router startup. An active engine keeps its current location.
    }
    let mut updated_cdn = None;
    if let Some(cdn) = req.cdn_base_url {
        let trimmed = cdn.trim().trim_end_matches('/').to_owned();
        if !(trimmed.starts_with("https://")
            || trimmed.starts_with("http://127.0.0.1")
            || trimmed.starts_with("http://localhost"))
        {
            return (
                StatusCode::UNPROCESSABLE_ENTITY,
                Json(serde_json::json!({"error": "cdn_base_url must use https:// (or loopback http:// for local QA)"})),
            )
                .into_response();
        }
        let Ok(json_str) = serde_json::to_string(&trimmed) else {
            return StatusCode::UNPROCESSABLE_ENTITY.into_response();
        };
        values.push(("cdn_base_url".to_owned(), json_str));
        updated_cdn = Some(trimmed);
    }
    if let Some(days) = req.retention_days {
        if days == 0 || days > 3650 {
            return (
                StatusCode::UNPROCESSABLE_ENTITY,
                Json(serde_json::json!({"error": "retention_days must be between 1 and 3650"})),
            )
                .into_response();
        }
        values.push(("retention_days".to_owned(), days.to_string()));
    }
    if let Some(ctx) = req.default_max_context {
        if ctx < 1024 {
            return (
                StatusCode::UNPROCESSABLE_ENTITY,
                Json(serde_json::json!({"error": "default_max_context must be at least 1024"})),
            )
                .into_response();
        }
        values.push(("default_max_context".to_owned(), ctx.to_string()));
    }
    if let Some(lanes) = req.default_max_concurrent_requests {
        if !(1..=64).contains(&lanes) {
            return (
                StatusCode::UNPROCESSABLE_ENTITY,
                Json(
                    serde_json::json!({"error": "default_max_concurrent_requests must be 1..=64"}),
                ),
            )
                .into_response();
        }
        values.push((
            "default_max_concurrent_requests".to_owned(),
            lanes.to_string(),
        ));
    }
    if let Err(error) =
        storage::save_settings_patch(&state.pool, &values, req.reset_default_max_context).await
    {
        tracing::error!(%error, "saving Flash settings transaction failed");
        return StatusCode::INTERNAL_SERVER_ERROR.into_response();
    }
    if let Some(cdn) = updated_cdn {
        state.downloads.set_cdn_base_url(cdn).await;
    }
    match get_settings(State(state)).await {
        Ok(settings) => settings.into_response(),
        Err(status) => status.into_response(),
    }
}

#[derive(Clone)]
struct CatalogState {
    host: hardware::HostHardware,
    downloads: downloader::DownloadManager,
    pool: sqlx::SqlitePool,
}

async fn get_hardware(State(state): State<CatalogState>) -> Json<hardware::HostHardware> {
    Json(state.host)
}

async fn get_catalog(State(state): State<CatalogState>) -> Json<catalog::CatalogResponse> {
    let dir = state.downloads.models_dir().await;
    Json(catalog::list_for_host_with_dir(&state.host, Some(&dir)))
}

async fn get_catalog_recommend(
    State(state): State<CatalogState>,
) -> Json<catalog::HostRecommendation> {
    let dir = state.downloads.models_dir().await;
    Json(catalog::recommend_for_host_with_dir(
        &state.host,
        Some(&dir),
    ))
}

async fn plan_engine(
    State(state): State<CatalogState>,
    Json(mut request): Json<catalog::PlanRequest>,
) -> Response {
    if let Err(error) = catalog::apply_saved_defaults(&state.pool, &mut request).await {
        tracing::error!(%error, "reading engine defaults failed");
        return StatusCode::INTERNAL_SERVER_ERROR.into_response();
    }
    match catalog::plan_launch(&state.host, &request) {
        Ok(plan) => Json(plan).into_response(),
        Err(error) => (
            StatusCode::UNPROCESSABLE_ENTITY,
            Json(serde_json::json!({ "error": error.to_string() })),
        )
            .into_response(),
    }
}

#[derive(Clone)]
struct PackagesState {
    store: updater::PackageStore,
    downloads: downloader::DownloadManager,
    host: hardware::HostHardware,
    engine: inference::SharedEngine,
    supervisor: Option<supervisor::Supervisor>,
    lifecycle: Arc<tokio::sync::Mutex<()>>,
}

#[derive(serde::Deserialize)]
struct DownloadModelRequest {
    model: String,
}

async fn get_packages(State(state): State<PackagesState>) -> Json<updater::PackageInventory> {
    let mut inventory = state.store.inventory(state.host.track);
    if let Ok(Some(runtime)) = bundled_runtime(&state.host) {
        inventory.bundled_version = std::fs::read(runtime.join("release.json"))
            .ok()
            .and_then(|bytes| serde_json::from_slice::<serde_json::Value>(&bytes).ok())
            .and_then(|value| {
                value
                    .get("version")
                    .and_then(|v| v.as_str())
                    .map(str::to_owned)
            });
    }
    Json(inventory)
}

fn bundled_runtime(host: &hardware::HostHardware) -> Result<Option<PathBuf>> {
    let Some(root) = std::env::var_os("AETHER_FLASH_BUNDLED_ENGINES") else {
        return Ok(None);
    };
    let root = PathBuf::from(root);
    anyhow::ensure!(
        root.is_absolute(),
        "bundled engines directory must be absolute"
    );
    Ok(host.track.map(|track| root.join(track.as_str())))
}

async fn install_engine_package(State(state): State<PackagesState>) -> Response {
    let Ok(guard) = state.lifecycle.clone().try_lock_owned() else {
        return (
            StatusCode::CONFLICT,
            "an engine lifecycle operation is in progress",
        )
            .into_response();
    };
    let running = engine_is_running(&state).await;
    match state.downloads.start_engine_install(running, guard).await {
        Ok(job) => (StatusCode::ACCEPTED, Json(job)).into_response(),
        Err(error) => (
            StatusCode::CONFLICT,
            Json(serde_json::json!({ "error": error.to_string() })),
        )
            .into_response(),
    }
}

async fn rollback_package(State(state): State<PackagesState>) -> Response {
    let Ok(_guard) = state.lifecycle.try_lock() else {
        return (
            StatusCode::CONFLICT,
            "an engine lifecycle operation is in progress",
        )
            .into_response();
    };
    let running = engine_is_running(&state).await;
    match state.store.rollback(running) {
        Ok(version) => Json(serde_json::json!({ "restored_version": version })).into_response(),
        Err(error) => (
            StatusCode::CONFLICT,
            Json(serde_json::json!({ "error": error.to_string() })),
        )
            .into_response(),
    }
}

async fn engine_is_running(state: &PackagesState) -> bool {
    if let Some(supervisor) = &state.supervisor {
        return supervisor.is_running().await;
    }
    state.engine.read().await.is_some()
}

async fn start_model_download(
    State(state): State<PackagesState>,
    Json(req): Json<DownloadModelRequest>,
) -> Response {
    match state.downloads.start_model_download(&req.model).await {
        Ok(job) => (StatusCode::ACCEPTED, Json(job)).into_response(),
        Err(error) => (
            StatusCode::CONFLICT,
            Json(serde_json::json!({ "error": error.to_string() })),
        )
            .into_response(),
    }
}

async fn list_downloads(
    State(state): State<PackagesState>,
) -> Json<Vec<downloader::DownloadJobStatus>> {
    Json(state.downloads.list_jobs().await)
}

async fn cancel_download(
    State(state): State<PackagesState>,
    axum::extract::Path(id): axum::extract::Path<String>,
) -> StatusCode {
    if state.downloads.cancel_job(&id).await {
        StatusCode::NO_CONTENT
    } else {
        StatusCode::NOT_FOUND
    }
}

async fn delete_model(
    State(state): State<PackagesState>,
    axum::extract::Path(alias): axum::extract::Path<String>,
) -> Response {
    let dir = state.downloads.models_dir().await;
    match downloader::remove_installed_model(&dir, &alias) {
        Ok(()) => StatusCode::NO_CONTENT.into_response(),
        Err(error) => (
            StatusCode::UNPROCESSABLE_ENTITY,
            Json(serde_json::json!({ "error": error.to_string() })),
        )
            .into_response(),
    }
}

async fn shutdown_signal() {
    #[cfg(unix)]
    {
        match tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate()) {
            Ok(mut terminate) => {
                tokio::select! {
                    _ = tokio::signal::ctrl_c() => tracing::info!("router received SIGINT"),
                    _ = terminate.recv() => tracing::info!("router received SIGTERM"),
                }
            }
            Err(error) => {
                tracing::error!(%error, "could not install SIGTERM handler");
                let _ = tokio::signal::ctrl_c().await;
            }
        }
    }
    #[cfg(not(unix))]
    {
        let _ = tokio::signal::ctrl_c().await;
    }
}

fn parse_parent_pid(raw: Option<&str>) -> Option<u32> {
    raw.and_then(|value| value.parse::<u32>().ok())
        .filter(|pid| *pid > 1)
}

/// Resolve when the native Flash app that owns this router has exited.
/// Standalone router service launches omit the parent marker and never resolve.
async fn parent_exit_signal() {
    let Some(expected_parent) =
        parse_parent_pid(std::env::var("AETHER_FLASH_PARENT_PID").ok().as_deref())
    else {
        std::future::pending::<()>().await;
        return;
    };
    let mut tick = tokio::time::interval(std::time::Duration::from_millis(250));
    tick.tick().await;
    loop {
        tick.tick().await;
        let actual_parent = unsafe { libc::getppid() } as u32;
        if actual_parent != expected_parent {
            tracing::warn!(
                expected_parent,
                actual_parent,
                "native Flash app exited; stopping managed router"
            );
            return;
        }
    }
}

#[tokio::main]
async fn main() -> Result<()> {
    tracing_subscriber::fmt()
        .with_env_filter(EnvFilter::try_from_default_env().unwrap_or_else(|_| "info".into()))
        .init();

    let database = PathBuf::from(
        std::env::var_os("AETHER_FLASH_DB_PATH")
            .context("set AETHER_FLASH_DB_PATH to a dedicated Flash SQLite database path")?,
    );
    let mut args = std::env::args().skip(1);
    if let Some(command) = args.next() {
        anyhow::ensure!(command == "create-key", "unknown command: {command}");
        let name = args
            .next()
            .context("usage: aether-flash-router create-key NAME [--scope admin|inference]")?;
        let scope = match args.next().as_deref() {
            None => "admin".to_owned(),
            Some("--scope") => args
                .next()
                .context("usage: aether-flash-router create-key NAME [--scope admin|inference]")?,
            Some(other) => anyhow::bail!("unexpected argument: {other}"),
        };
        anyhow::ensure!(
            args.next().is_none(),
            "usage: aether-flash-router create-key NAME [--scope admin|inference]"
        );
        let pool = storage::open(&database).await?;
        let key = keys::create_key_with_scope(&pool, &name, &scope).await?;
        println!("{}", serde_json::to_string(&key)?);
        return Ok(());
    }

    // Internal loopback listener is always managed automatically unless an explicit
    // AETHER_FLASH_BIND is supplied (e.g. 127.0.0.1:0 in tests).
    let allow_lan = std::env::var("AETHER_FLASH_ALLOW_LAN").is_ok_and(|v| v == "1" || v == "true");
    let explicit_bind: Option<SocketAddr> = match std::env::var("AETHER_FLASH_BIND") {
        Ok(raw) if !raw.trim().is_empty() && !raw.eq_ignore_ascii_case("auto") => {
            let parsed: SocketAddr = raw
                .parse()
                .context("AETHER_FLASH_BIND must be an IP address and port")?;
            anyhow::ensure!(
                parsed.ip().is_loopback() || allow_lan,
                "non-loopback binding requires explicit opt-in via AETHER_FLASH_ALLOW_LAN=1"
            );
            Some(parsed)
        }
        _ => None,
    };
    let listener = bind_loopback_listener(explicit_bind).await?;
    let local_addr = listener.local_addr()?;
    let lan_active = Arc::new(AtomicBool::new(!local_addr.ip().is_loopback()));
    let default_models_dir = PathBuf::from(
        std::env::var_os("AETHER_FLASH_MODELS_DIR")
            .context("set AETHER_FLASH_MODELS_DIR to an absolute Flash model storage path")?,
    );
    storage::validate_models_dir(&default_models_dir)?;
    let host = hardware::detect_host();
    info!(
        chip = %host.chip_brand,
        memory_gb = host.total_memory_gb,
        macos = %host.macos_version,
        supported = host.supported,
        track = ?host.track,
        "Detected host hardware"
    );
    let pool = storage::open(&database).await?;
    storage::migrate_settings(&pool, &default_models_dir).await?;
    let saved_settings = storage::get_all_settings(&pool).await?;
    let models_dir = match saved_settings.get("models_dir") {
        Some(value) => PathBuf::from(
            value
                .as_str()
                .context("saved model directory is not a string")?,
        ),
        None => {
            storage::save_models_dir(&pool, &default_models_dir).await?;
            default_models_dir
        }
    };
    storage::validate_models_dir(&models_dir).context("saved model directory is invalid")?;
    let keys = keys::Keys::load(pool.clone()).await?;
    let db_dir = database
        .parent()
        .context("database path has no parent")?
        .to_path_buf();
    let packages_store = updater::PackageStore::new(db_dir.join("engines"));
    let cdn_base_url = std::env::var("AETHER_FLASH_CDN_URL")
        .ok()
        .filter(|s| !s.trim().is_empty())
        .or_else(|| {
            saved_settings
                .get("cdn_base_url")
                .and_then(serde_json::Value::as_str)
                .map(ToOwned::to_owned)
        })
        .unwrap_or_else(|| downloader::DEFAULT_CDN_BASE_URL.to_owned());
    let lifecycle = Arc::new(tokio::sync::Mutex::new(()));
    let downloads = downloader::DownloadManager::new(
        cdn_base_url,
        models_dir.clone(),
        packages_store.clone(),
        host.clone(),
    )?;
    let usage_routes = Router::new()
        .route(
            "/api/usage/traces",
            get(usage::traces).delete(usage::delete_traces),
        )
        .route("/api/usage/traces/:id", get(usage::trace))
        .route("/api/usage/summary", get(usage::summary))
        .route("/api/usage/by-model", get(usage::by_model))
        .route("/api/usage/by-client", get(usage::by_client))
        .route("/api/usage/series", get(usage::series))
        .route("/api/usage/export", get(usage::export_traces))
        .route("/api/usage/prune", post(usage::prune_traces))
        .route_layer(middleware::from_fn_with_state(
            keys.clone(),
            keys::require_admin,
        ))
        .with_state(pool.clone());
    let settings_routes = Router::new()
        .route("/api/settings", get(get_settings).put(update_settings))
        .route_layer(middleware::from_fn_with_state(
            keys.clone(),
            keys::require_admin,
        ))
        .with_state(SettingsState {
            pool: pool.clone(),
            downloads: downloads.clone(),
        });
    let protected = Router::new()
        .route("/api/keys", get(keys::list).post(keys::create))
        .route("/api/keys/:id", axum::routing::delete(keys::revoke))
        .route_layer(middleware::from_fn_with_state(
            keys.clone(),
            keys::require_admin,
        ))
        .with_state(keys.clone());
    let (audit_sender, counters, audit_task) = audit::spawn(pool.clone(), 256);
    let explicit_runtime = std::env::var_os("AETHER_FLASH_SPLASH_RUNTIME").map(PathBuf::from);
    let runtime = match explicit_runtime.clone() {
        Some(path) => Some(path),
        None => bundled_runtime(&host)?,
    };
    let engine = match (
        std::env::var("AETHER_FLASH_SPLASH_ADDR"),
        std::env::var("AETHER_FLASH_MODEL_ID"),
        runtime.as_ref(),
    ) {
        (Ok(address), Ok(model), None) => Some(inference::Engine::new(
            address.parse().context("invalid Splash socket address")?,
            model,
            audit_sender.clone(),
        )?),
        (Ok(_), Err(std::env::VarError::NotPresent), Some(_))
        | (Err(std::env::VarError::NotPresent), Err(std::env::VarError::NotPresent), Some(_))
        | (Ok(_), Err(std::env::VarError::NotPresent), None)
        | (Err(std::env::VarError::NotPresent), Err(std::env::VarError::NotPresent), None) => None,
        _ => {
            anyhow::bail!("set a managed runtime and Splash address, or an external Splash address and model, or neither")
        }
    };
    let is_external_relay = engine.is_some();
    let engine = Arc::new(RwLock::new(engine));
    let supervisor = if let Some(runtime) = runtime {
        let data = std::env::var_os("AETHER_FLASH_SPLASH_DATA_DIR")
            .map(PathBuf::from)
            .unwrap_or_else(|| db_dir.join("splash-data"));
        let addr: SocketAddr = match std::env::var("AETHER_FLASH_SPLASH_ADDR") {
            Ok(raw) if !raw.trim().is_empty() => raw.parse().context("invalid Splash socket address")?,
            _ => probe_free_splash_addr(local_addr.port()),
        };
        anyhow::ensure!(
            addr.ip().is_ipv4(),
            "managed Splash currently requires an IPv4 loopback address"
        );
        let log = db_dir.join("logs/splash.log");
        Some(supervisor::Supervisor::new(
            runtime,
            data,
            models_dir,
            log,
            addr,
            host.clone(),
            engine.clone(),
            audit_sender.clone(),
            false,
            explicit_runtime
                .is_none()
                .then(|| packages_store.active_link()),
            lifecycle.clone(),
            pool.clone(),
        )?)
    } else if !is_external_relay {
        // Development router without an app bundle can use a staged runtime.
        let data = std::env::var_os("AETHER_FLASH_SPLASH_DATA_DIR")
            .map(PathBuf::from)
            .unwrap_or_else(|| db_dir.join("splash-data"));
        let addr: SocketAddr = match std::env::var("AETHER_FLASH_SPLASH_ADDR") {
            Ok(raw) if !raw.trim().is_empty() => raw.parse().context("invalid Splash socket address")?,
            _ => probe_free_splash_addr(local_addr.port()),
        };
        let log = db_dir.join("logs/splash.log");
        Some(supervisor::Supervisor::new(
            packages_store.active_link(),
            data,
            models_dir,
            log,
            addr,
            host.clone(),
            engine.clone(),
            audit_sender.clone(),
            true,
            None,
            lifecycle.clone(),
            pool.clone(),
        )?)
    } else {
        None
    };
    let system_routes = Router::new()
        .route("/api/system/hardware", get(get_hardware))
        .route("/api/catalog", get(get_catalog))
        .route("/api/catalog/recommend", get(get_catalog_recommend))
        .route("/api/engine/plan", post(plan_engine))
        .route_layer(middleware::from_fn_with_state(
            keys.clone(),
            keys::require_key,
        ))
        .with_state(CatalogState {
            host: host.clone(),
            downloads: downloads.clone(),
            pool: pool.clone(),
        });
    let supervisor_routes = Router::new()
        .route("/api/engine/status", get(supervisor::get_status))
        .route(
            "/api/engine/start",
            axum::routing::post(supervisor::start_engine),
        )
        .route(
            "/api/engine/stop",
            axum::routing::post(supervisor::stop_engine),
        )
        .route_layer(middleware::from_fn_with_state(
            keys.clone(),
            keys::require_admin,
        ))
        .with_state(supervisor.clone());
    let packages_routes = Router::new()
        .route("/api/engine/packages", get(get_packages))
        .route("/api/engine/packages/install", post(install_engine_package))
        .route("/api/engine/packages/rollback", post(rollback_package))
        .route("/api/models/download", post(start_model_download))
        .route("/api/models/downloads", get(list_downloads))
        .route("/api/models/downloads/:id/cancel", post(cancel_download))
        .route("/api/models/:alias", axum::routing::delete(delete_model))
        .route_layer(middleware::from_fn_with_state(
            keys.clone(),
            keys::require_admin,
        ))
        .with_state(PackagesState {
            store: packages_store,
            downloads,
            host: host.clone(),
            engine: engine.clone(),
            supervisor: supervisor.clone(),
            lifecycle,
        });
    let health_state = HealthState {
        counters,
        engine: engine.clone(),
        host,
        lan_active: lan_active.clone(),
    };
    let peer_registry = peers::PeerRegistry::load(&db_dir);
    let _peer_poller = peer_registry.spawn_health_poller();
    let peers_routes = Router::new()
        .route("/api/peers", get(peers::get_peers).put(peers::update_peers))
        .route("/api/peers/test", post(peers::test_peer))
        .route("/api/peers/:name", axum::routing::delete(peers::delete_peer))
        .route_layer(middleware::from_fn_with_state(
            keys.clone(),
            keys::require_admin,
        ))
        .with_state(peer_registry.clone());
    let inference_routes = Router::new()
        .route("/v1/models", get(inference::models))
        .route(
            "/v1/chat/completions",
            axum::routing::post(inference::relay),
        )
        .route("/v1/responses", axum::routing::post(inference::relay))
        .route("/v1/messages", axum::routing::post(inference::relay))
        .route(
            "/v1/messages/count_tokens",
            axum::routing::post(inference::relay),
        )
        .layer(axum::extract::DefaultBodyLimit::max(32 * 1024 * 1024))
        .route_layer(middleware::from_fn_with_state(
            keys.clone(),
            keys::require_key,
        ))
        .with_state(inference::InferenceState {
            engine,
            peers: peer_registry.clone(),
            audit: audit_sender.clone(),
        });
    let health_router = Router::new()
        .route("/health", get(health))
        .with_state(health_state);
    // Optional LAN listener exposes ONLY inference (/v1/*) + /health; admin routes stay loopback-only.
    let lan_only_router = health_router.clone().merge(inference_routes.clone());
    let runtime_path = db_dir.join("runtime.json");
    let lan_controller = LanController::new(
        local_addr,
        runtime_path.clone(),
        lan_only_router,
        lan_active,
    );
    let _ = write_runtime_file(&runtime_path, local_addr, None);
    if allow_lan && local_addr.ip().is_loopback() {
        if let Err(error) = lan_controller.set_enabled(true).await {
            tracing::warn!(%error, "could not start optional LAN listener at boot");
        }
    }
    let network_routes = Router::new()
        .route("/api/network", get(get_network_status))
        .route("/api/network/lan", axum::routing::put(update_lan_status))
        .route_layer(middleware::from_fn_with_state(
            keys.clone(),
            keys::require_admin,
        ))
        .with_state(lan_controller.clone());
    info!(address = %local_addr, "Flash router listening");
    {
        let (shutdown_tx, shutdown_rx) = tokio::sync::oneshot::channel::<()>();
        let server = axum::serve(
            listener,
            health_router
                .merge(protected)
                .merge(system_routes)
                .merge(settings_routes)
                .merge(network_routes)
                .merge(peers_routes)
                .merge(usage_routes)
                .merge(supervisor_routes)
                .merge(packages_routes)
                .merge(inference_routes),
        )
        .with_graceful_shutdown(async {
            let _ = shutdown_rx.await;
        });
        use std::future::IntoFuture;
        let server = server.into_future();
        tokio::pin!(server);
        tokio::select! {
            result = &mut server => result?,
            _ = async {
                tokio::select! {
                    _ = shutdown_signal() => {},
                    _ = parent_exit_signal() => {},
                }
            } => {
                let _ = shutdown_tx.send(());
                match tokio::time::timeout(std::time::Duration::from_secs(1), &mut server).await {
                    Ok(result) => result?,
                    Err(_) => tracing::warn!("closing idle/active connections after shutdown grace period"),
                }
            }
        }
    }
    lan_controller.shutdown().await;
    let _ = std::fs::remove_file(&runtime_path);
    if let Some(supervisor) = supervisor {
        let _ = tokio::time::timeout(std::time::Duration::from_secs(3), supervisor.stop(true)).await;
    }
    drop(audit_sender);
    let _ = tokio::time::timeout(std::time::Duration::from_secs(2), audit_task).await;
    Ok(())
}

#[cfg(test)]
mod parent_watchdog_tests {
    use super::*;

    #[test]
    fn parent_marker_accepts_only_a_real_process_id() {
        assert_eq!(parse_parent_pid(Some("4821")), Some(4821));
        assert_eq!(parse_parent_pid(None), None);
        assert_eq!(parse_parent_pid(Some("not-a-pid")), None);
        assert_eq!(parse_parent_pid(Some("0")), None);
        assert_eq!(parse_parent_pid(Some("1")), None);
    }

    #[tokio::test]
    async fn smart_loopback_and_live_lan_listener_toggle_cleanly() {
        let tmp = tempfile::tempdir().unwrap();
        let runtime_path = tmp.path().join("runtime.json");
        let primary = bind_loopback_listener(Some("127.0.0.1:0".parse().unwrap()))
            .await
            .unwrap();
        let local_addr = primary.local_addr().unwrap();
        let lan_active = Arc::new(AtomicBool::new(false));
        let lan_router = Router::new().route("/health", get(|| async { "ok" }));
        let controller = LanController::new(
            local_addr,
            runtime_path.clone(),
            lan_router,
            lan_active.clone(),
        );

        let initial = controller.status().await;
        assert!(!initial.lan_enabled);
        assert_eq!(initial.local_bind, local_addr.to_string());

        let enabled = controller.set_enabled(true).await.unwrap();
        assert!(enabled.lan_enabled);
        assert!(lan_active.load(Ordering::Relaxed));
        let lan_port = enabled.lan_port.expect("LAN port assigned");
        assert_ne!(lan_port, local_addr.port());
        let saved: serde_json::Value =
            serde_json::from_str(&std::fs::read_to_string(&runtime_path).unwrap()).unwrap();
        assert_eq!(saved["local_bind"].as_str(), Some(local_addr.to_string().as_str()));
        assert_eq!(saved["lan_enabled"].as_bool(), Some(true));

        let disabled = controller.set_enabled(false).await.unwrap();
        assert!(!disabled.lan_enabled);
        assert!(!lan_active.load(Ordering::Relaxed));
        assert!(disabled.lan_port.is_none());
    }
}
