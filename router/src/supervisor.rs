//! Splash process lifecycle, adapted from Desktop's DaemonSupervisor.

use std::{net::SocketAddr, path::PathBuf, process::Stdio, sync::Arc, time::Duration};

use anyhow::{Context, Result};
use axum::{
    extract::State,
    http::StatusCode,
    response::{IntoResponse, Response},
    Json,
};
use serde::{Deserialize, Serialize};
use tokio::{
    process::{Child, Command},
    sync::Mutex,
};
use uuid::Uuid;

use crate::{
    audit::AuditSender,
    catalog::{self, PlanRequest},
    hardware::{EngineTrack, HostHardware},
    inference::{Engine, SharedEngine},
};

#[derive(Clone)]
pub struct Supervisor {
    config: Arc<Config>,
    state: Arc<Mutex<Inner>>,
    active: SharedEngine,
    audit: AuditSender,
    lifecycle: Arc<Mutex<()>>,
}

struct Config {
    runtime: PathBuf,
    active_runtime: Option<PathBuf>,
    data: PathBuf,
    models: PathBuf,
    log: PathBuf,
    address: SocketAddr,
    host: HostHardware,
    settings: sqlx::SqlitePool,
}

struct Inner {
    child: Option<Child>,
    engine: Option<Engine>,
    generation: u64,
    status: Status,
}

#[allow(clippy::disallowed_methods)] // Flash targets macOS and requires a resolved symlink.
fn selected_runtime(
    bundled: &std::path::Path,
    active: Option<&std::path::Path>,
) -> Result<PathBuf> {
    match active {
        Some(path) if path.symlink_metadata().is_ok() => path
            .canonicalize()
            .context("resolving selected Splash update; try rolling back"),
        _ => bundled
            .canonicalize()
            .context("The Splash runtime is missing; reinstall Flash or contact support"),
    }
}

#[cfg(test)]
#[allow(clippy::disallowed_methods)]
mod runtime_tests {
    use super::selected_runtime;
    use std::os::unix::fs::symlink;

    #[test]
    fn selects_active_runtime_and_fails_on_broken_pointer() {
        let root = tempfile::tempdir().unwrap();
        let bundled = root.path().join("bundled");
        let updated = root.path().join("updated");
        let active = root.path().join("active");
        std::fs::create_dir(&bundled).unwrap();
        std::fs::create_dir(&updated).unwrap();
        assert_eq!(
            selected_runtime(&bundled, Some(&active)).unwrap(),
            bundled.canonicalize().unwrap()
        );
        symlink(&updated, &active).unwrap();
        assert_eq!(
            selected_runtime(&bundled, Some(&active)).unwrap(),
            updated.canonicalize().unwrap()
        );
        std::fs::remove_dir(&updated).unwrap();
        assert!(selected_runtime(&bundled, Some(&active)).is_err());
        std::fs::remove_file(&active).unwrap();
        symlink(&bundled, &active).unwrap();
        assert_eq!(
            selected_runtime(&bundled, Some(&active)).unwrap(),
            bundled.canonicalize().unwrap()
        );
    }
}

#[derive(Clone, Serialize)]
pub struct Status {
    phase: &'static str,
    model: Option<String>,
    track: Option<EngineTrack>,
    engine_version: Option<String>,
    planned_max_context: Option<u32>,
    effective_context_tokens: Option<u64>,
    warnings: Vec<String>,
    error: Option<String>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct StartRequest {
    model: String,
    #[serde(default)]
    max_context: Option<u32>,
    #[serde(default)]
    max_concurrent_requests: Option<u32>,
    #[serde(default)]
    max_memory_gb: Option<u32>,
    #[serde(default)]
    allow_low_memory_override: bool,
    #[serde(default)]
    allow_unvalidated_candidate: bool,
}

impl Supervisor {
    #[allow(clippy::too_many_arguments)]
    pub fn new(
        runtime: PathBuf,
        data: PathBuf,
        models: PathBuf,
        log: PathBuf,
        address: SocketAddr,
        host: HostHardware,
        active: SharedEngine,
        audit: AuditSender,
        allow_deferred_runtime: bool,
        active_runtime: Option<PathBuf>,
        lifecycle: Arc<Mutex<()>>,
        settings: sqlx::SqlitePool,
    ) -> Result<Self> {
        anyhow::ensure!(
            runtime.is_absolute()
                && data.is_absolute()
                && models.is_absolute()
                && log.is_absolute(),
            "engine paths must be absolute"
        );
        anyhow::ensure!(
            address.ip() == std::net::IpAddr::V4(std::net::Ipv4Addr::LOCALHOST)
                && address.port() != 0,
            "managed engine address must be 127.0.0.1 with a nonzero port"
        );
        if !allow_deferred_runtime {
            anyhow::ensure!(
                runtime.join("release.json").is_file()
                    && runtime.join("python/bin/python3").is_file()
                    && runtime.join("install/launcher.py").is_file(),
                "expected a packaged Splash runtime with release metadata, Python, and launcher"
            );
        }
        let track = host.track;
        Ok(Self {
            config: Arc::new(Config {
                runtime,
                active_runtime,
                data,
                models,
                log,
                address,
                host,
                settings,
            }),
            state: Arc::new(Mutex::new(Inner {
                child: None,
                engine: None,
                generation: 0,
                status: Status {
                    phase: "stopped",
                    model: None,
                    track,
                    engine_version: None,
                    planned_max_context: None,
                    effective_context_tokens: None,
                    warnings: Vec::new(),
                    error: None,
                },
            })),
            active,
            audit,
            lifecycle,
        })
    }

    pub async fn status(&self) -> Status {
        self.state.lock().await.status.clone()
    }

    pub async fn is_running(&self) -> bool {
        let state = self.state.lock().await;
        state.child.is_some() || state.status.phase == "stopping"
    }

    async fn start(&self, req: StartRequest) -> Result<Status> {
        let _lifecycle = self
            .lifecycle
            .try_lock()
            .map_err(|_| anyhow::anyhow!("an engine update or rollback is in progress"))?;
        let mut request = PlanRequest {
            model: req.model,
            max_context: req.max_context,
            max_concurrent_requests: req.max_concurrent_requests,
            max_memory_gb: req.max_memory_gb,
            allow_low_memory_override: req.allow_low_memory_override,
            allow_unvalidated_candidate: req.allow_unvalidated_candidate,
        };
        catalog::apply_saved_defaults(&self.config.settings, &mut request).await?;
        let plan = catalog::plan_launch(&self.config.host, &request)?;
        let model = plan.engine_id.to_owned();
        let secret = format!("flash-engine-{}", Uuid::new_v4().simple());
        let engine = Engine::new(self.config.address, model.clone(), self.audit.clone())?
            .with_splash_key(secret.clone())
            .with_provenance(Some(plan.track.as_str().to_owned()), None);
        let mut state = self.state.lock().await;
        anyhow::ensure!(
            state.child.is_none() && state.status.phase != "stopping",
            "an engine is already running or stopping"
        );
        // Refuse an occupied port before creating a child. The generated Splash
        // key also prevents forwarding Flash requests to an unrelated server.
        let probe = std::net::TcpListener::bind(self.config.address)
            .context("Splash port is already occupied")?;
        drop(probe);
        // Isolate Splash's HOME inside Flash's data directory so upstream
        // `install/paths.py` (`RUNTIME` locks and `PIN_OWNERS`) cannot collide
        // with a separate Splash installation under ~/Library/Application Support/Splash.
        let splash_home = self.config.data.join("home");
        tokio::fs::create_dir_all(&self.config.data).await?;
        tokio::fs::create_dir_all(&splash_home).await?;
        tokio::fs::create_dir_all(&self.config.models).await?;
        if let Some(parent) = self.config.log.parent() {
            tokio::fs::create_dir_all(parent).await?;
        }
        let log = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(&self.config.log)
            .context("open Splash log")?;
        let stderr = log.try_clone()?;
        // Resolve once so an update cannot change the runtime between exec and
        // the child's later reads through the original pointer.
        let runtime_dir =
            selected_runtime(&self.config.runtime, self.config.active_runtime.as_deref())?;
        anyhow::ensure!(
            runtime_dir.join("release.json").is_file()
                && runtime_dir.join("python/bin/python3").is_file()
                && runtime_dir.join("install/launcher.py").is_file(),
            "The selected Splash runtime is incomplete; roll back the update or reinstall Flash"
        );
        let runtime_version = std::fs::read(runtime_dir.join("release.json"))
            .ok()
            .and_then(|bytes| serde_json::from_slice::<serde_json::Value>(&bytes).ok())
            .and_then(|release| {
                release
                    .get("version")
                    .and_then(|v| v.as_str())
                    .map(str::to_owned)
            });
        let mut command = Command::new(runtime_dir.join("python/bin/python3"));
        command
            .args(["-s", "-B"])
            .arg(runtime_dir.join("install/launcher.py"))
            .args([
                "serve",
                "--model",
                &model,
                "--offline",
                "--host",
                "127.0.0.1",
                "--port",
                &self.config.address.port().to_string(),
                "--max-context",
                &plan.effective_max_context.to_string(),
                "--max-concurrent-requests",
                &plan.max_concurrent_requests.to_string(),
                "--no-webui",
            ]);
        // Forward --max-memory when explicitly requested OR on <=16 GB Macs so
        // Splash stays below macOS GUI memory-pressure guards during warmup.
        if (request.max_memory_gb.is_some() || self.config.host.total_memory_gb <= 16)
            && plan.max_memory_bytes > 0
        {
            let mem_gb = (plan.max_memory_bytes / (1024 * 1024 * 1024)).max(1);
            command.args(["--max-memory", &format!("{mem_gb}G")]);
        }
        // When the model was installed from Flash's R2 CDN into <models_dir>/<alias>,
        // pass --model-dir (and --draft-model if present) so Splash never touches HF.
        let r2_model_dir = self.config.models.join(plan.alias);
        if r2_model_dir.join("installed.json").is_file() {
            crate::downloader::validate_installed_bundle(
                &self.config.models,
                plan.alias,
                plan.track,
            )?;
            command.arg("--model-dir").arg(&r2_model_dir);
            let draft_dir = r2_model_dir.join("draft");
            anyhow::ensure!(
                draft_dir.join("config.json").is_file(),
                "installed model is missing its DFlash2 draft configuration"
            );
            anyhow::ensure!(
                std::fs::read_dir(&draft_dir)?
                    .filter_map(Result::ok)
                    .any(|entry| entry
                        .path()
                        .extension()
                        .is_some_and(|ext| ext == "safetensors")),
                "installed model is missing its DFlash2 draft weights"
            );
            command.arg("--draft-model").arg(&draft_dir);
        }
        command
            .env("HOME", &splash_home)
            .env("HF_HUB_CACHE", &self.config.models)
            .env("SPLASH_DATA_DIR", &self.config.data)
            .env("HF_HUB_OFFLINE", "1")
            .env("PYTHONNOUSERSITE", "1")
            .env("PYTHONDONTWRITEBYTECODE", "1")
            .env("SPLASH_API_KEY", secret)
            .env_remove("PYTHONPATH")
            .env_remove("PYTHONHOME")
            .stdin(Stdio::null())
            .stdout(Stdio::from(log))
            .stderr(Stdio::from(stderr))
            .kill_on_drop(true);
        #[cfg(unix)]
        command.process_group(0);
        let child = command.spawn().context("starting packaged Splash")?;
        state.generation = state.generation.wrapping_add(1);
        let generation = state.generation;
        state.child = Some(child);
        state.engine = Some(engine.clone());
        state.status = Status {
            phase: "starting",
            model: Some(model),
            track: Some(plan.track),
            engine_version: runtime_version,
            planned_max_context: Some(plan.effective_max_context),
            effective_context_tokens: None,
            warnings: plan.warnings,
            error: None,
        };
        let status = state.status.clone();
        drop(state);
        let supervisor = self.clone();
        tokio::spawn(async move {
            supervisor.monitor(generation, engine).await;
        });
        Ok(status)
    }

    async fn warmup_engine(engine: &Engine) -> std::result::Result<(), String> {
        let payload = serde_json::json!({
            "model": engine.model(),
            "messages": [{ "role": "user", "content": "Hi" }],
            "max_tokens": 1,
            "temperature": 0.0,
            "stream": false
        });
        let response = engine
            .authorize(
                engine
                    .client()
                    .post(format!("{}/v1/chat/completions", engine.endpoint()))
                    .json(&payload),
            )
            .timeout(Duration::from_secs(45))
            .send()
            .await
            .map_err(|err| format!("Model warmup request failed: {err}"))?;
        if !response.status().is_success() {
            return Err(format!("Model warmup returned HTTP {}", response.status()));
        }
        // Drain response body so Splash finishes cleanly before we publish Ready.
        let _ = response.bytes().await;
        Ok(())
    }

    async fn monitor(&self, generation: u64, engine: Engine) {
        let deadline = tokio::time::Instant::now() + Duration::from_secs(900);
        let mut ever_ready = false;
        let mut warmed_up = false;
        loop {
            {
                let mut state = self.state.lock().await;
                if state.generation != generation {
                    return;
                }
                let Some(child) = state.child.as_mut() else {
                    return;
                };
                match child.try_wait() {
                    Ok(Some(exit)) => {
                        state.child = None;
                        state.status.phase = "failed";
                        state.status.error =
                            Some(format!("Splash exited ({exit}); see the engine log"));
                        *self.active.write().await = None;
                        return;
                    }
                    Err(error) => {
                        state.status.phase = "recovering";
                        state.status.error =
                            Some(format!("Cannot inspect Splash process: {error}"));
                        *self.active.write().await = None;
                        drop(state);
                        tokio::time::sleep(Duration::from_secs(2)).await;
                        continue;
                    }
                    Ok(None) => {}
                }
            }
            let ready = engine
                .client()
                .get(format!("{}/ready", engine.endpoint()))
                .timeout(Duration::from_secs(2))
                .send()
                .await
                .is_ok_and(|r| r.status().is_success());
            let guarded = if ready {
                engine
                    .client()
                    .get(format!("{}/v1/models", engine.endpoint()))
                    .timeout(Duration::from_secs(2))
                    .send()
                    .await
                    .is_ok_and(|response| response.status() == StatusCode::UNAUTHORIZED)
            } else {
                false
            };
            let (verified, reported_context) = if guarded {
                match engine
                    .authorize(
                        engine
                            .client()
                            .get(format!("{}/v1/models", engine.endpoint())),
                    )
                    .timeout(Duration::from_secs(2))
                    .send()
                    .await
                {
                    Ok(response) if response.status().is_success() => response
                        .json::<serde_json::Value>()
                        .await
                        .ok()
                        .and_then(|v| {
                            v.get("data").and_then(|d| d.as_array()).and_then(|data| {
                                data.iter()
                                    .find(|entry| {
                                        entry.get("id").and_then(|id| id.as_str())
                                            == Some(engine.model())
                                    })
                                    .map(|entry| {
                                        (true, entry.get("context_length").and_then(|c| c.as_u64()))
                                    })
                            })
                        })
                        .unwrap_or((false, None)),
                    _ => (false, None),
                }
            } else {
                (false, None)
            };
            let (status_context, status_version) = if verified {
                match engine
                    .authorize(engine.client().get(format!("{}/status", engine.endpoint())))
                    .timeout(Duration::from_secs(2))
                    .send()
                    .await
                {
                    Ok(response) if response.status().is_success() => response
                        .json::<serde_json::Value>()
                        .await
                        .ok()
                        .map(|v| {
                            let ctx = v
                                .get("maximum_context_tokens")
                                .and_then(|c| c.as_u64())
                                .or_else(|| {
                                    v.pointer("/memory_plan/maximum_context_tokens")
                                        .and_then(|c| c.as_u64())
                                });
                            let ver = v
                                .get("version")
                                .and_then(|s| s.as_str())
                                .or_else(|| v.pointer("/identity/version").and_then(|s| s.as_str()))
                                .map(ToOwned::to_owned);
                            (ctx, ver)
                        })
                        .unwrap_or((None, None)),
                    _ => (None, None),
                }
            } else {
                (None, None)
            };
            let mut warmup_error: Option<String> = None;
            let ready_for_traffic = if verified && !warmed_up {
                match Self::warmup_engine(&engine).await {
                    Ok(()) => {
                        warmed_up = true;
                        true
                    }
                    Err(err) => {
                        warmup_error = Some(err);
                        false
                    }
                }
            } else {
                verified
            };
            let mut state = self.state.lock().await;
            if state.generation != generation {
                return;
            }
            if let Some(child) = state.child.as_mut() {
                match child.try_wait() {
                    Ok(Some(exit)) => {
                        state.child = None;
                        state.status.phase = "failed";
                        state.status.error =
                            Some(format!("Splash exited ({exit}); see the engine log"));
                        *self.active.write().await = None;
                        return;
                    }
                    Err(error) => {
                        state.status.phase = "recovering";
                        state.status.error =
                            Some(format!("Cannot inspect Splash process: {error}"));
                        *self.active.write().await = None;
                        drop(state);
                        tokio::time::sleep(Duration::from_secs(2)).await;
                        continue;
                    }
                    Ok(None) => {}
                }
            } else {
                return;
            }
            if ready_for_traffic {
                ever_ready = true;
                state.status.phase = "ready";
                state.status.error = None;
                state.status.effective_context_tokens = status_context.or(reported_context);
                if status_version.is_some() {
                    state.status.engine_version = status_version.clone();
                }
                let active_engine = engine.clone().with_provenance(
                    state.status.track.map(|t| t.as_str().to_owned()),
                    state.status.engine_version.clone(),
                );
                *self.active.write().await = Some(active_engine);
            } else {
                state.status.phase = if ever_ready { "recovering" } else { "starting" };
                if let Some(err) = warmup_error {
                    state.status.error = Some(err);
                }
                *self.active.write().await = None;
            }
            if !ever_ready && tokio::time::Instant::now() >= deadline {
                state.status.error =
                    Some("Splash is still starting; inspect the engine log or stop it".into());
            }
            drop(state);
            tokio::time::sleep(Duration::from_secs(2)).await;
        }
    }

    pub async fn stop(&self, shutting_down: bool) -> Result<Status> {
        let mut state = self.state.lock().await;
        let mut active = self.active.write().await;
        anyhow::ensure!(
            shutting_down
                || state.child.is_none()
                || !state
                    .engine
                    .as_ref()
                    .is_some_and(Engine::has_active_requests),
            "Splash is serving active requests. Wait for them to finish and try again."
        );
        state.engine = None;
        let Some(mut child) = state.child.take() else {
            anyhow::ensure!(
                state.status.phase != "stopping",
                "engine is already stopping"
            );
            state.status = Status {
                phase: "stopped",
                model: None,
                track: self.config.host.track,
                engine_version: None,
                planned_max_context: None,
                effective_context_tokens: None,
                warnings: Vec::new(),
                error: None,
            };
            return Ok(state.status.clone());
        };
        state.generation = state.generation.wrapping_add(1);
        let generation = state.generation;
        state.status.phase = "stopping";
        *active = None;
        drop(active);
        drop(state);
        if let Some(pid) = child.id() {
            let pid = i32::try_from(pid).context("invalid child PID")?;
            // SAFETY: process_group(0) created a process group owned by our
            // unreaped child; a negative PID targets only that group.
            let result = unsafe { libc::kill(-pid, libc::SIGTERM) };
            if result != 0 && std::io::Error::last_os_error().raw_os_error() != Some(libc::ESRCH) {
                tracing::warn!(pid, "could not signal Splash process group");
            }
        }
        let result = match tokio::time::timeout(Duration::from_secs(8), child.wait()).await {
            Ok(result) => result.map(|_| ()).context("wait for Splash"),
            Err(_) => {
                if let Some(pid) = child.id().and_then(|value| i32::try_from(value).ok()) {
                    // SAFETY: this process group belongs to the unreaped child.
                    unsafe {
                        libc::kill(-pid, libc::SIGKILL);
                    }
                }
                child.wait().await.map(|_| ()).context("force stop Splash")
            }
        };
        let mut state = self.state.lock().await;
        if state.generation == generation {
            state.status = Status {
                phase: if result.is_ok() { "stopped" } else { "failed" },
                model: None,
                track: self.config.host.track,
                engine_version: None,
                planned_max_context: None,
                effective_context_tokens: None,
                warnings: Vec::new(),
                error: result.as_ref().err().map(ToString::to_string),
            };
        }
        result?;
        Ok(state.status.clone())
    }
}

pub async fn get_status(State(supervisor): State<Option<Supervisor>>) -> Response {
    match supervisor {
        Some(supervisor) => Json(supervisor.status().await).into_response(),
        None => (
            StatusCode::SERVICE_UNAVAILABLE,
            "Managed Splash runtime is not configured",
        )
            .into_response(),
    }
}

pub async fn start_engine(
    State(supervisor): State<Option<Supervisor>>,
    Json(request): Json<StartRequest>,
) -> Response {
    let Some(supervisor) = supervisor else {
        return (
            StatusCode::SERVICE_UNAVAILABLE,
            "Managed Splash runtime is not configured",
        )
            .into_response();
    };
    match supervisor.start(request).await {
        Ok(status) => (StatusCode::ACCEPTED, Json(status)).into_response(),
        Err(error) => (StatusCode::CONFLICT, error.to_string()).into_response(),
    }
}

pub async fn stop_engine(State(supervisor): State<Option<Supervisor>>) -> Response {
    let Some(supervisor) = supervisor else {
        return (
            StatusCode::SERVICE_UNAVAILABLE,
            "Managed Splash runtime is not configured",
        )
            .into_response();
    };
    match supervisor.stop(false).await {
        Ok(status) => Json(status).into_response(),
        Err(error) => (StatusCode::CONFLICT, error.to_string()).into_response(),
    }
}
