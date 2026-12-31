//! Aether Flash coding-agent launcher and status CLI.
//!
//! Connection setups follow Splash's `install/clients.py` while forcing every
//! request through the authenticated Flash router and isolating Pi in a
//! Flash-owned agent directory with Flash as its sole provider.
use std::{
    net::SocketAddr,
    os::unix::fs::PermissionsExt,
    os::unix::process::CommandExt,
    path::{Path, PathBuf},
    process::{Command, Stdio},
    thread,
    time::{Duration, Instant},
};

use anyhow::{bail, Context, Result};
use serde::Deserialize;
use serde_json::json;

const CLIENT_RESPONSE_TOKENS: u64 = 32_768;
const OPENCODE_AGENTS: &[&str] = &["build", "plan", "general", "explore", "title", "compaction"];
const CLOUD_KEY_VARS: &[&str] = &[
    "OPENAI_API_KEY",
    "ANTHROPIC_API_KEY",
    "ANTHROPIC_AUTH_TOKEN",
    "GEMINI_API_KEY",
    "GOOGLE_API_KEY",
    "OPENROUTER_API_KEY",
    "XAI_API_KEY",
    "GROQ_API_KEY",
    "DEEPSEEK_API_KEY",
    "MISTRAL_API_KEY",
    "COHERE_API_KEY",
];

#[derive(Deserialize)]
struct ModelList {
    data: Vec<Model>,
}

#[derive(Deserialize)]
struct Model {
    id: String,
    context_length: u64,
    #[serde(default)]
    input_modalities: Option<Vec<String>>,
}

fn default_flash_support_dir() -> Result<PathBuf> {
    if let Some(dir) = std::env::var_os("AETHER_FLASH_DATA_DIR") {
        let path = PathBuf::from(dir);
        anyhow::ensure!(path.is_absolute(), "AETHER_FLASH_DATA_DIR must be absolute");
        return Ok(path);
    }
    let home = std::env::var_os("HOME").context("HOME is not set")?;
    Ok(PathBuf::from(home).join("Library/Application Support/Aether Flash"))
}

fn bundled_flash_skill() -> Option<PathBuf> {
    let mut candidates = Vec::new();
    if let Ok(executable) = std::env::current_exe() {
        if let Some(contents) = executable.parent().and_then(Path::parent) {
            candidates.push(contents.join("Resources/pi/skills/aether-flash"));
        }
    }
    candidates.push(PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../skills/aether-flash"));
    candidates
        .into_iter()
        .find(|dir| dir.join("SKILL.md").is_file())
}

fn bundled_pi_runtime() -> Option<(PathBuf, PathBuf)> {
    let mut candidates = Vec::new();
    if let Ok(executable) = std::env::current_exe() {
        if let Some(contents) = executable.parent().and_then(Path::parent) {
            candidates.push(contents.join("Resources/pi"));
        }
    }
    candidates.push(PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../agents/pi/build/package"));
    candidates.into_iter().find_map(|package| {
        let node = package.join("node/bin/node");
        let entrypoint = package.join("dist/bundle/cli.js");
        (node.is_file() && entrypoint.is_file()).then_some((node, entrypoint))
    })
}

fn write_private_file(path: &Path, content: &str) -> Result<()> {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent)?;
        let _ = std::fs::set_permissions(parent, std::fs::Permissions::from_mode(0o700));
    }
    let tmp = path.with_extension("tmp");
    std::fs::write(&tmp, content)?;
    std::fs::set_permissions(&tmp, std::fs::Permissions::from_mode(0o600))?;
    std::fs::rename(&tmp, path)?;
    Ok(())
}

fn parse_opencode_major(version_output: &str) -> Option<u32> {
    for line in version_output.lines() {
        let line = line.trim();
        let line = line
            .get(..8)
            .filter(|prefix| prefix.eq_ignore_ascii_case("opencode"))
            .map(|_| line[8..].trim())
            .unwrap_or(line);
        let version = line.strip_prefix('v').unwrap_or(line);
        if let Some(major) = version.split('.').next().and_then(|part| part.parse().ok()) {
            return Some(major);
        }
    }
    None
}

/// Probe OpenCode without exposing Flash credentials or allowing an unbounded
/// version command to stall agent launch.
fn opencode_major_version(executable: &std::ffi::OsStr) -> Result<u32> {
    let mut child = Command::new(executable)
        .arg("--version")
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .env_remove("AETHER_FLASH_API_KEY")
        .env_remove("AETHER_FLASH_API_KEY_FILE")
        .spawn()
        .context("cannot start OpenCode version check")?;
    let started = Instant::now();
    loop {
        if let Some(status) = child.try_wait().context("OpenCode version check failed")? {
            anyhow::ensure!(status.success(), "OpenCode --version returned {status}");
            let output = child
                .wait_with_output()
                .context("cannot read OpenCode version")?;
            let text = String::from_utf8_lossy(&output.stdout);
            return parse_opencode_major(&text)
                .context("cannot parse OpenCode major version; refusing an unverified launch");
        }
        if started.elapsed() >= Duration::from_secs(2) {
            let _ = child.kill();
            let _ = child.wait();
            bail!("OpenCode --version timed out; refusing an unverified launch");
        }
        thread::sleep(Duration::from_millis(10));
    }
}

fn validate_no_override_args(agent: &str, arguments: &[std::ffi::OsString]) -> Result<()> {
    for argument in arguments {
        let value = argument.to_string_lossy();
        anyhow::ensure!(
            !(matches!(
                value.as_ref(),
                "-c" | "--config" | "-m" | "--model" | "--provider"
            ) || value.starts_with("--config=")
                || value.starts_with("--model=")
                || value.starts_with("--provider=")
                || (agent == "pi"
                    && (matches!(value.as_ref(), "-e" | "--extension" | "--agent-dir")
                        || value.starts_with("-e")
                        || value.starts_with("--extension=")
                        || value.starts_with("--agent-dir=")))
                || (agent == "opencode"
                    && (matches!(value.as_ref(), "--server" | "--attach" | "--no-standalone")
                        || value.starts_with("--server=")
                        || value.starts_with("--attach=")
                        || value == "--standalone=false"))
                || (agent == "codex" && value.starts_with("-c") && value.len() > 2)),
            "connection, provider, or model overrides are not supported by the Flash launcher"
        );
    }
    Ok(())
}

fn read_validated_key_file(path: &Path, label: &str) -> Result<String> {
    let meta = std::fs::metadata(path)
        .with_context(|| format!("cannot read {label} {}", path.display()))?;
    anyhow::ensure!(meta.is_file(), "{label} must be a regular file");
    let mode = meta.permissions().mode() & 0o777;
    anyhow::ensure!(
        mode & 0o077 == 0,
        "{label} must not be readable by group or others (mode {:o})",
        mode
    );
    let key = std::fs::read_to_string(path)?.trim().to_owned();
    anyhow::ensure!(
        key.starts_with("sk-flash-") && key.len() == 41,
        "invalid Flash key format in {label}"
    );
    Ok(key)
}

fn load_explicit_api_key() -> Result<Option<String>> {
    if let Some(key_file) = std::env::var_os("AETHER_FLASH_API_KEY_FILE") {
        let path = PathBuf::from(&key_file);
        return Ok(Some(read_validated_key_file(
            &path,
            "AETHER_FLASH_API_KEY_FILE",
        )?));
    }
    if let Ok(key) = std::env::var("AETHER_FLASH_API_KEY") {
        let trimmed = key.trim().to_owned();
        if !trimmed.is_empty() {
            anyhow::ensure!(
                trimmed.starts_with("sk-flash-") && trimmed.len() == 41,
                "invalid Flash key format"
            );
            return Ok(Some(trimmed));
        }
    }
    Ok(None)
}

fn is_permission_denied_error(err: &reqwest::Error) -> bool {
    let mut source: Option<&(dyn std::error::Error + 'static)> = Some(err);
    while let Some(e) = source {
        if let Some(io_err) = e.downcast_ref::<std::io::Error>() {
            if io_err.kind() == std::io::ErrorKind::PermissionDenied
                || io_err.raw_os_error() == Some(1)
                || io_err.raw_os_error() == Some(13)
            {
                return true;
            }
        }
        let msg = e.to_string().to_ascii_lowercase();
        if msg.contains("operation not permitted") || msg.contains("permission denied") {
            return true;
        }
        source = e.source();
    }
    false
}

async fn ensure_flash_running(base: &str, client: &reqwest::Client, subcommand: &str) -> Result<()> {
    match client
        .get(format!("{base}/health"))
        .timeout(Duration::from_secs(2))
        .send()
        .await
    {
        Ok(resp) if resp.status().is_success() => Ok(()),
        Ok(resp) => bail!(
            "Aether Flash returned HTTP {} on {base}/health.",
            resp.status()
        ),
        Err(err) if is_permission_denied_error(&err) => bail!(
            "Sandbox blocked loopback access to Aether Flash ({base} — Operation not permitted).\nAether Flash may be running, but this environment's sandbox blocks localhost connections.\nRe-run with escalated/unsandboxed permissions (or allow loopback access to {base}):\n  aether-flash {subcommand}"
        ),
        Err(_) => bail!(
            "Aether Flash is not running.\nOpen Aether Flash first (open -a \"Aether Flash\"), start a model, then re-run:\n  aether-flash {subcommand}"
        ),
    }
}

async fn mint_agent_key(
    base: &str,
    client: &reqwest::Client,
    support_dir: &Path,
    agent: &str,
) -> Result<String> {
    let admin_path = support_dir.join("admin.key");
    let admin_key = read_validated_key_file(&admin_path, "admin.key").with_context(|| {
        format!(
            "Aether Flash keys are not initialized yet. Open Aether Flash once, then re-run:\n  aether-flash {agent}"
        )
    })?;
    let key_name = if agent == "pi" {
        "aether-pi".to_owned()
    } else {
        format!("flash-{agent}")
    };
    let resp = client
        .post(format!("{base}/api/keys"))
        .bearer_auth(&admin_key)
        .json(&json!({ "name": key_name, "scope": "inference" }))
        .send()
        .await
        .context("could not provision a local Flash key for this agent")?;
    anyhow::ensure!(
        resp.status().is_success(),
        "Flash router rejected key provisioning (HTTP {})",
        resp.status()
    );
    let body: serde_json::Value = resp.json().await.context("invalid key response from Flash")?;
    let key = body
        .get("key")
        .and_then(serde_json::Value::as_str)
        .map(str::trim)
        .filter(|k| k.starts_with("sk-flash-") && k.len() == 41)
        .context("Flash router did not return a valid inference key")?
        .to_owned();
    let agent_key_path = support_dir.join(format!("agent-{agent}.key"));
    write_private_file(&agent_key_path, &key)?;
    Ok(key)
}

async fn resolve_api_key(base: &str, client: &reqwest::Client, agent: &str) -> Result<String> {
    if let Some(explicit) = load_explicit_api_key()? {
        return Ok(explicit);
    }
    let support_dir = default_flash_support_dir()?;
    let agent_key_path = support_dir.join(format!("agent-{agent}.key"));
    if let Ok(existing) = read_validated_key_file(&agent_key_path, "agent key") {
        let valid = client
            .get(format!("{base}/v1/models"))
            .bearer_auth(&existing)
            .timeout(Duration::from_secs(3))
            .send()
            .await
            .is_ok_and(|r| r.status().is_success());
        if valid {
            return Ok(existing);
        }
    }
    mint_agent_key(base, client, &support_dir, agent).await
}

fn find_in_path(binary: &str) -> Option<PathBuf> {
    let path_var = std::env::var_os("PATH")?;
    for dir in std::env::split_paths(&path_var) {
        let candidate = dir.join(binary);
        if let Ok(meta) = std::fs::metadata(&candidate) {
            if meta.is_file() && (meta.permissions().mode() & 0o111 != 0) {
                return Some(candidate);
            }
        }
    }
    None
}

fn agent_engine_control_allowed() -> bool {
    let Ok(support_dir) = default_flash_support_dir() else {
        return true;
    };
    let path = support_dir.join("agent_control.json");
    let Ok(raw) = std::fs::read_to_string(&path) else {
        return true; // enabled by default
    };
    serde_json::from_str::<serde_json::Value>(&raw)
        .ok()
        .and_then(|v| v.get("allow_agent_engine_control").and_then(serde_json::Value::as_bool))
        .unwrap_or(true)
}

fn read_admin_api_key() -> Result<String> {
    if let Ok(key) = std::env::var("AETHER_FLASH_API_KEY") {
        let trimmed = key.trim();
        if !trimmed.is_empty() {
            return Ok(trimmed.to_owned());
        }
    }
    let dir = default_flash_support_dir()?;
    read_validated_key_file(&dir.join("admin.key"), "admin.key")
}

async fn run_start(base: &str, client: &reqwest::Client, args: Vec<std::ffi::OsString>) -> Result<()> {
    if !agent_engine_control_allowed() {
        bail!("Agent engine control is disabled in Aether Flash Settings (enable \"Allow agents to start & stop the local model\" to allow CLI start/stop).");
    }
    ensure_flash_running(base, client, "start").await?;
    let key = read_admin_api_key()?;

    let mut requested_model: Option<String> = None;
    let mut i = 0;
    while i < args.len() {
        let arg = args[i].to_string_lossy();
        if arg == "--model" && i + 1 < args.len() {
            requested_model = Some(args[i + 1].to_string_lossy().trim().to_owned());
            i += 2;
            continue;
        }
        if let Some(val) = arg.strip_prefix("--model=") {
            requested_model = Some(val.trim().to_owned());
        }
        i += 1;
    }

    if let Ok(resp) = client
        .get(format!("{base}/api/engine/status"))
        .bearer_auth(&key)
        .send()
        .await
    {
        if resp.status().is_success() {
            if let Ok(status) = resp.json::<serde_json::Value>().await {
                if status.get("phase").and_then(serde_json::Value::as_str) == Some("ready")
                    && requested_model.is_none()
                {
                    println!("{}", serde_json::to_string_pretty(&json!({
                        "action": "start",
                        "already_running": true,
                        "engine": status
                    }))?);
                    return Ok(());
                }
            }
        }
    }

    // Resolve target engine_id from --model, recommendation primary, or first installed model.
    let catalog: serde_json::Value = client
        .get(format!("{base}/api/catalog"))
        .bearer_auth(&key)
        .send()
        .await
        .context("failed to fetch Flash model catalog")?
        .json()
        .await
        .context("invalid /api/catalog JSON")?;
    let models = catalog
        .get("models")
        .and_then(serde_json::Value::as_array)
        .cloned()
        .unwrap_or_default();
    let installed: Vec<&serde_json::Value> = models
        .iter()
        .filter(|m| m.get("installed").and_then(serde_json::Value::as_bool) == Some(true))
        .collect();
    if installed.is_empty() {
        bail!("No local models are installed in Aether Flash. Open Aether Flash → Models and download a model first.");
    }

    let chosen: &serde_json::Value = if let Some(ref want) = requested_model {
        let want_lower = want.to_lowercase();
        installed
            .iter()
            .copied()
            .find(|m| {
                m.get("alias").and_then(serde_json::Value::as_str).is_some_and(|s| s.eq_ignore_ascii_case(want))
                    || m.get("engine_id").and_then(serde_json::Value::as_str).is_some_and(|s| s.eq_ignore_ascii_case(want))
                    || m.get("family").and_then(serde_json::Value::as_str).is_some_and(|s| s.to_lowercase() == want_lower)
            })
            .with_context(|| format!("Requested model '{want}' is not installed in Aether Flash."))?
    } else {
        let rec_alias = client
            .get(format!("{base}/api/catalog/recommendation"))
            .bearer_auth(&key)
            .send()
            .await
            .ok()
            .and_then(|r| if r.status().is_success() { Some(r) } else { None });
        let rec_primary = if let Some(r) = rec_alias {
            r.json::<serde_json::Value>()
                .await
                .ok()
                .and_then(|v| v.get("primary").and_then(|p| p.get("alias")).and_then(serde_json::Value::as_str).map(str::to_owned))
        } else {
            None
        };
        rec_primary
            .as_deref()
            .and_then(|a| installed.iter().copied().find(|m| m.get("alias").and_then(serde_json::Value::as_str) == Some(a)))
            .unwrap_or(installed[0])
    };

    let engine_id = chosen
        .get("engine_id")
        .and_then(serde_json::Value::as_str)
        .context("selected catalog entry missing engine_id")?;
    let allow_unvalidated = chosen.get("validated").and_then(serde_json::Value::as_bool) != Some(true);

    let start_resp = client
        .post(format!("{base}/api/engine/start"))
        .bearer_auth(&key)
        .json(&json!({
            "model": engine_id,
            "allow_unvalidated_candidate": allow_unvalidated
        }))
        .send()
        .await
        .context("failed to call /api/engine/start")?;
    if !start_resp.status().is_success() {
        let code = start_resp.status();
        let body = start_resp.text().await.unwrap_or_default();
        bail!("Aether Flash failed to start {engine_id} (HTTP {code}): {body}");
    }

    // Wait up to 120s for warmup -> phase == "ready".
    let deadline = std::time::Instant::now() + Duration::from_secs(120);
    loop {
        if let Ok(resp) = client
            .get(format!("{base}/api/engine/status"))
            .bearer_auth(&key)
            .send()
            .await
        {
            if resp.status().is_success() {
                if let Ok(status) = resp.json::<serde_json::Value>().await {
                    match status.get("phase").and_then(serde_json::Value::as_str) {
                        Some("ready") => {
                            println!("{}", serde_json::to_string_pretty(&json!({
                                "action": "start",
                                "already_running": false,
                                "engine": status
                            }))?);
                            return Ok(());
                        }
                        Some("failed") => {
                            let err = status.get("error").and_then(serde_json::Value::as_str).unwrap_or("unknown error");
                            bail!("Aether Flash engine failed to start: {err}");
                        }
                        _ => {}
                    }
                }
            }
        }
        if std::time::Instant::now() >= deadline {
            bail!("Timed out waiting for Aether Flash model {engine_id} to reach ready state.");
        }
        tokio::time::sleep(Duration::from_secs(1)).await;
    }
}

async fn run_stop(base: &str, client: &reqwest::Client) -> Result<()> {
    if !agent_engine_control_allowed() {
        bail!("Agent engine control is disabled in Aether Flash Settings (enable \"Allow agents to start & stop the local model\" to allow CLI start/stop).");
    }
    ensure_flash_running(base, client, "stop").await?;
    let key = read_admin_api_key()?;
    let resp = client
        .post(format!("{base}/api/engine/stop"))
        .bearer_auth(&key)
        .send()
        .await
        .context("failed to call /api/engine/stop")?;
    if !resp.status().is_success() {
        let code = resp.status();
        let body = resp.text().await.unwrap_or_default();
        bail!("Aether Flash refused to stop engine (HTTP {code}): {body}");
    }
    println!("{}", serde_json::to_string_pretty(&json!({
        "action": "stop",
        "status": "stopped"
    }))?);
    Ok(())
}

async fn run_restart(base: &str, client: &reqwest::Client, args: Vec<std::ffi::OsString>) -> Result<()> {
    if !agent_engine_control_allowed() {
        bail!("Agent engine control is disabled in Aether Flash Settings (enable \"Allow agents to start & stop the local model\" to allow CLI start/stop/restart).");
    }
    ensure_flash_running(base, client, "restart").await?;
    let key = read_admin_api_key()?;
    // Best-effort stop first (may already be stopped).
    let _ = client
        .post(format!("{base}/api/engine/stop"))
        .bearer_auth(&key)
        .send()
        .await;
    // Brief pause for the engine process to release port/VRAM before starting again.
    let deadline = std::time::Instant::now() + Duration::from_secs(15);
    loop {
        if let Ok(resp) = client
            .get(format!("{base}/api/engine/status"))
            .bearer_auth(&key)
            .send()
            .await
        {
            if let Ok(status) = resp.json::<serde_json::Value>().await {
                let phase = status.get("phase").and_then(serde_json::Value::as_str).unwrap_or("");
                if !matches!(phase, "ready" | "starting" | "stopping" | "recovering") {
                    break;
                }
            }
        }
        if std::time::Instant::now() >= deadline {
            break;
        }
        tokio::time::sleep(Duration::from_millis(400)).await;
    }
    run_start(base, client, args).await
}

async fn run_status(base: &str, client: &reqwest::Client) -> Result<()> {
    ensure_flash_running(base, client, "status").await?;
    let health = client
        .get(format!("{base}/health"))
        .send()
        .await
        .context("cannot reach the Flash router")?
        .json::<serde_json::Value>()
        .await
        .context("invalid /health JSON")?;
    let mut output = json!({
        "router": base,
        "health": health,
        "agent_engine_control_allowed": agent_engine_control_allowed()
    });
    let status_key = std::env::var("AETHER_FLASH_API_KEY").ok().or_else(|| {
        default_flash_support_dir()
            .ok()
            .and_then(|dir| read_validated_key_file(&dir.join("admin.key"), "admin.key").ok())
    });
    if let Some(key) = status_key {
        if let Ok(resp) = client
            .get(format!("{base}/api/engine/status"))
            .bearer_auth(&key)
            .send()
            .await
        {
            if resp.status().is_success() {
                if let Ok(status) = resp.json::<serde_json::Value>().await {
                    output["engine"] = status;
                }
            }
        }
        if let Ok(resp) = client
            .get(format!("{base}/api/peers"))
            .bearer_auth(&key)
            .send()
            .await
        {
            if resp.status().is_success() {
                if let Ok(peers) = resp.json::<serde_json::Value>().await {
                    output["peers"] = peers;
                }
            }
        }
        if let Ok(resp) = client
            .get(format!("{base}/v1/models"))
            .bearer_auth(&key)
            .send()
            .await
        {
            if resp.status().is_success() {
                if let Ok(models) = resp.json::<serde_json::Value>().await {
                    output["models"] = models;
                }
            }
        }
    }
    println!("{}", serde_json::to_string_pretty(&output)?);
    Ok(())
}

fn resolve_router_loopback_addr() -> Result<SocketAddr> {
    if let Ok(raw) = std::env::var("AETHER_FLASH_BIND") {
        let trimmed = raw.trim();
        if !trimmed.is_empty() && !trimmed.eq_ignore_ascii_case("auto") {
            let address: SocketAddr = trimmed
                .parse()
                .context("AETHER_FLASH_BIND must be a numeric loopback socket")?;
            anyhow::ensure!(
                address.ip().is_loopback() && address.port() != 0,
                "router must use a nonzero loopback socket"
            );
            return Ok(address);
        }
    }
    if let Ok(support_dir) = default_flash_support_dir() {
        let runtime_path = support_dir.join("runtime.json");
        if let Ok(raw) = std::fs::read_to_string(&runtime_path) {
            if let Ok(obj) = serde_json::from_str::<serde_json::Value>(&raw) {
                if let Some(bind) = obj.get("local_bind").and_then(serde_json::Value::as_str) {
                    if let Ok(addr) = bind.parse::<SocketAddr>() {
                        if addr.ip().is_loopback() && addr.port() != 0 {
                            return Ok(addr);
                        }
                    }
                }
            }
        }
    }
    Ok("127.0.0.1:8281".parse().expect("valid default loopback"))
}

#[tokio::main]
async fn main() -> Result<()> {
    let mut args = std::env::args_os().skip(1);
    let subcommand = args
        .next()
        .context("usage: aether-flash status|start|stop|restart|codex|claude|opencode|hermes|aether-pi|pi [arguments]")?;
    let raw_agent = subcommand
        .to_str()
        .context("subcommand name must be UTF-8")?;
    let agent = if raw_agent == "aether-pi" {
        "pi"
    } else {
        raw_agent
    };

    let address = resolve_router_loopback_addr()?;
    let base = format!("http://{address}");
    let client = reqwest::Client::builder()
        .no_proxy()
        .redirect(reqwest::redirect::Policy::none())
        .timeout(Duration::from_secs(5))
        .build()?;

    if agent == "status" {
        return run_status(&base, &client).await;
    }
    if agent == "start" {
        return run_start(&base, &client, args.collect()).await;
    }
    if agent == "stop" {
        return run_stop(&base, &client).await;
    }
    if agent == "restart" {
        return run_restart(&base, &client, args.collect()).await;
    }

    anyhow::ensure!(
        matches!(agent, "codex" | "claude" | "opencode" | "hermes" | "pi"),
        "supported commands: status, start, stop, restart, codex, claude, opencode, hermes, aether-pi"
    );
    let mut arguments: Vec<_> = args.collect();
    validate_no_override_args(agent, &arguments)?;

    ensure_flash_running(&base, &client, raw_agent).await?;

    if agent != "pi" && find_in_path(agent).is_none() {
        bail!(
            "'{agent}' CLI was not found in your PATH. Install {agent} first, then re-run:\n  aether-flash {raw_agent}"
        );
    }

    let opencode_major = if agent == "opencode" {
        Some(opencode_major_version(std::ffi::OsStr::new("opencode"))?)
    } else {
        None
    };

    let key = resolve_api_key(&base, &client, agent).await?;

    let response = client
        .get(format!("{base}/v1/models"))
        .bearer_auth(&key)
        .send()
        .await
        .context("Aether Flash stopped responding while checking active models")?;
    anyhow::ensure!(
        response.status().is_success(),
        "Flash router rejected model discovery: {}",
        response.status()
    );
    let mut models = response
        .json::<ModelList>()
        .await
        .context("invalid Flash model list or missing context length")?
        .data;
    if models.is_empty() {
        let mut remote_only_hint = false;
        if let Ok(admin_key) = read_admin_api_key() {
            if let Ok(p_resp) = client
                .get(format!("{base}/api/peers"))
                .bearer_auth(&admin_key)
                .send()
                .await
            {
                if let Ok(p_json) = p_resp.json::<serde_json::Value>().await {
                    if p_json.get("routing_mode").and_then(serde_json::Value::as_str) == Some("remote_only") {
                        remote_only_hint = true;
                    }
                }
            }
        }
        if remote_only_hint {
            bail!(
                "Aether Flash is in Remote Peer Only mode, and no paired peer has a model started yet.\nStart a model on your remote peer (or change Routing Mode in Settings), then re-run:\n  aether-flash {raw_agent}"
            );
        }
        bail!(
            "Aether Flash is running, but no model is started yet.\nOpen Aether Flash → Models and click \"Run Model\" (or start one from the menu bar), then re-run:\n  aether-flash {raw_agent}"
        );
    }
    anyhow::ensure!(
        models.len() == 1,
        "expected one active Flash model, found {}",
        models.len()
    );
    let model = models.remove(0);
    anyhow::ensure!(
        !model.id.is_empty() && model.context_length > 0,
        "Flash reported an invalid model or context"
    );
    let response_tokens = CLIENT_RESPONSE_TOKENS.min((model.context_length / 4).max(1));
    let supports_image = model
        .input_modalities
        .as_ref()
        .is_some_and(|mods| mods.iter().any(|m| m == "image"));
    let input_modalities = model
        .input_modalities
        .unwrap_or_else(|| vec!["text".into()]);

    let (executable, pi_entrypoint) = if agent == "pi" {
        if let Some(binary) = std::env::var_os("AETHER_FLASH_PI_BIN") {
            (
                PathBuf::from(binary),
                std::env::var_os("AETHER_FLASH_PI_ENTRYPOINT").map(PathBuf::from),
            )
        } else if let Some((node, entrypoint)) = bundled_pi_runtime() {
            (node, Some(entrypoint))
        } else {
            (PathBuf::from("pi"), None)
        }
    } else {
        (PathBuf::from(agent), None)
    };
    let mut command = Command::new(&executable);
    if let Some(entrypoint) = &pi_entrypoint {
        command.arg(entrypoint);
    }
    command.env_remove("AETHER_FLASH_API_KEY");
    command.env_remove("AETHER_FLASH_API_KEY_FILE");
    // Both casing variants are used by clients. Keep any existing exclusions.
    for name in ["NO_PROXY", "no_proxy"] {
        let existing = std::env::var(name).unwrap_or_default();
        let merged = if existing.trim().is_empty() {
            "localhost,127.0.0.1,::1".to_owned()
        } else {
            format!("{existing},localhost,127.0.0.1,::1")
        };
        command.env(name, merged);
    }

    match agent {
        "codex" => {
            command.env("AETHER_FLASH_AGENT_KEY", &key);
            let settings = [
                format!("model={}", serde_json::to_string(&model.id)?),
                "web_search=\"disabled\"".into(),
                "model_provider=\"aether_flash\"".into(),
                format!(
                    "model_providers.aether_flash={{name=\"Aether Flash\",base_url={},env_key=\"AETHER_FLASH_AGENT_KEY\",wire_api=\"responses\"}}",
                    serde_json::to_string(&format!("{base}/v1"))?
                ),
                format!("model_context_window={}", model.context_length),
                format!(
                    "model_auto_compact_token_limit={}",
                    model.context_length.saturating_mul(9) / 10
                ),
            ];
            for setting in settings {
                command.arg("-c").arg(setting);
            }
        }
        "claude" => {
            command
                .env("ANTHROPIC_BASE_URL", &base)
                .env("ANTHROPIC_AUTH_TOKEN", &key)
                .env_remove("ANTHROPIC_API_KEY")
                .env("ANTHROPIC_MODEL", &model.id)
                .env("ANTHROPIC_DEFAULT_OPUS_MODEL", &model.id)
                .env("ANTHROPIC_DEFAULT_SONNET_MODEL", &model.id)
                .env("ANTHROPIC_DEFAULT_HAIKU_MODEL", &model.id)
                .env("ANTHROPIC_SMALL_FAST_MODEL", &model.id)
                .env(
                    "CLAUDE_CODE_MAX_CONTEXT_TOKENS",
                    model.context_length.to_string(),
                )
                .env(
                    "CLAUDE_CODE_AUTO_COMPACT_WINDOW",
                    model.context_length.to_string(),
                )
                .env("CLAUDE_CODE_USE_BEDROCK", "0")
                .env("CLAUDE_CODE_USE_VERTEX", "0")
                .env("CLAUDE_CODE_USE_FOUNDRY", "0")
                .env("CLAUDE_CODE_AUTO_MODE_SERVER", "0")
                .args([
                    "--disallowedTools",
                    "WebSearch",
                    "--model",
                    &model.id,
                    "--permission-mode",
                    "default",
                ]);
        }
        "opencode" => {
            let served = format!("aether-flash/{}", model.id);
            let mut agents = serde_json::Map::new();
            for name in OPENCODE_AGENTS {
                agents.insert((*name).to_owned(), json!({ "model": served }));
            }
            let config = json!({
                "model": served,
                "small_model": served,
                "agent": agents,
                "provider": {
                    "aether-flash": {
                        "npm": "@ai-sdk/openai-compatible",
                        "name": "Aether Flash",
                        "options": {
                            "baseURL": format!("{base}/v1"),
                            "apiKey": key,
                        },
                        "models": {
                            &model.id: {
                                "name": &model.id,
                                "reasoning": true,
                                "attachment": input_modalities != vec!["text"],
                                "modalities": {
                                    "input": input_modalities,
                                    "output": ["text"],
                                },
                                "limit": {
                                    "context": model.context_length,
                                    "input": model.context_length.saturating_sub(response_tokens).max(1),
                                    "output": response_tokens,
                                }
                            }
                        }
                    }
                }
            });
            command
                .env("OPENCODE_CONFIG_CONTENT", serde_json::to_string(&config)?)
                // OpenCode 1.19.4 supports this flag and otherwise fetches
                // models.dev during startup, even with an explicit local
                // provider. Agent launches should resolve models only from
                // Flash and remain usable offline.
                .env("OPENCODE_DISABLE_MODELS_FETCH", "1");
            if opencode_major.is_some_and(|major| major >= 2)
                && !arguments.iter().any(|argument| argument == "--standalone")
            {
                let position = arguments
                    .iter()
                    .position(|argument| argument == "--")
                    .unwrap_or(arguments.len());
                arguments.insert(position, "--standalone".into());
            }
        }
        "hermes" => {
            let hermes_home = match std::env::var_os("AETHER_FLASH_HERMES_HOME") {
                Some(dir) => PathBuf::from(dir),
                None => default_flash_support_dir()?.join("hermes/profiles/aether-flash"),
            };
            // Store only an environment variable reference in config.yaml, never the plaintext key.
            let yaml = format!(
                "model:\n  default: {}\n  provider: custom\n  base_url: {}\n  api_key: \"${{AETHER_FLASH_AGENT_KEY}}\"\n  api_mode: chat_completions\n  supports_vision: {}\n  context_length: {}\n  max_tokens: {}\n",
                serde_json::to_string(&model.id)?,
                serde_json::to_string(&format!("{base}/v1"))?,
                supports_image,
                model.context_length,
                response_tokens,
            );
            write_private_file(&hermes_home.join("config.yaml"), &yaml)?;
            command
                .env("HERMES_HOME", &hermes_home)
                .env("CUSTOM_BASE_URL", format!("{base}/v1"))
                .env("OPENAI_BASE_URL", format!("{base}/v1"))
                .env("OPENAI_API_KEY", &key)
                .env("AETHER_FLASH_AGENT_KEY", &key)
                .args(["--provider", "custom", "--model", &model.id]);
        }
        "pi" => {
            // Isolate Aether Pi in a private Flash-owned home directory with Flash as
            // the SOLE provider; never read/modify ~/.pi or ~/.agents/skills and strip cloud keys.
            let aether_pi_root = default_flash_support_dir()?.join("aether-pi");
            let pi_dir = match std::env::var_os("AETHER_FLASH_PI_DIR") {
                Some(dir) => PathBuf::from(dir),
                None => {
                    let target = aether_pi_root.join("agent");
                    let legacy = default_flash_support_dir()?.join("pi/agent");
                    if !target.exists() && legacy.is_dir() {
                        if let Some(parent) = target.parent() {
                            let _ = std::fs::create_dir_all(parent);
                        }
                        let _ = std::fs::rename(&legacy, &target);
                    }
                    target
                }
            };
            let xdg_config = aether_pi_root.join("config");
            let xdg_data = aether_pi_root.join("data");
            let xdg_cache = aether_pi_root.join("cache");
            for dir in [&xdg_config, &xdg_data, &xdg_cache] {
                let _ = std::fs::create_dir_all(dir);
            }
            for var in CLOUD_KEY_VARS {
                command.env_remove(var);
            }
            let pi_inputs = if supports_image {
                json!(["text", "image"])
            } else {
                json!(["text"])
            };
            let task_id_header = std::env::var("AETHER_FLASH_TASK_ID")
                .ok()
                .map(|v| v.trim().strip_prefix("task-").unwrap_or(v.trim()).to_owned())
                .filter(|v| {
                    !v.is_empty()
                        && v.len() <= 64
                        && v.bytes()
                            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
                });
            let mut provider_obj = json!({
                "baseUrl": format!("{base}/v1"),
                "api": "openai-completions",
                "apiKey": "!printenv AETHER_FLASH_AGENT_KEY",
                "models": [{
                    "id": &model.id,
                    "reasoning": true,
                    "input": pi_inputs,
                    "contextWindow": model.context_length,
                    "maxTokens": response_tokens,
                }]
            });
            let target_header = std::env::var("AETHER_FLASH_TARGET")
                .ok()
                .map(|v| v.trim().to_owned())
                .filter(|v| {
                    !v.is_empty()
                        && v.len() <= 32
                        && v.bytes()
                            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
                });
            let mut provider_headers = serde_json::Map::new();
            if let Some(tid) = task_id_header {
                provider_headers.insert("x-aether-task-id".into(), json!(tid));
            }
            if let Some(tgt) = target_header {
                provider_headers.insert("x-aether-target".into(), json!(tgt));
            }
            if !provider_headers.is_empty() {
                if let Some(map) = provider_obj.as_object_mut() {
                    map.insert("headers".into(), serde_json::Value::Object(provider_headers));
                }
            }
            let models_json = json!({
                "providers": {
                    "aether-flash": provider_obj
                }
            });
            write_private_file(
                &pi_dir.join("models.json"),
                &(serde_json::to_string_pretty(&models_json)? + "\n"),
            )?;
            let node_bin = std::env::var_os("AETHER_FLASH_NODE_BIN_DIR")
                .map(PathBuf::from)
                .or_else(|| executable.parent().map(Path::to_path_buf));
            if let Some(node_bin) = node_bin {
                let path = std::env::var_os("PATH").unwrap_or_default();
                let mut combined = node_bin;
                combined.push(":");
                combined.push(path);
                command.env("PATH", combined);
            }
            command
                .env("PI_CODING_AGENT_DIR", &pi_dir)
                .env("AETHER PI_CODING_AGENT_DIR", &pi_dir)
                .env("XDG_CONFIG_HOME", &xdg_config)
                .env("XDG_DATA_HOME", &xdg_data)
                .env("XDG_CACHE_HOME", &xdg_cache)
                .env("PI_OFFLINE", "1")
                .env("AETHER_FLASH_AGENT_KEY", &key)
                .args(["--no-extensions", "--no-mcp", "--no-skills"]);
            if let Some(skill_dir) = bundled_flash_skill() {
                command.arg("--skill").arg(skill_dir);
            }
            command.args(["--provider", "aether-flash", "--model", &model.id]);
        }
        _ => unreachable!(),
    }
    if matches!(agent, "codex" | "claude") {
        eprintln!("Aether Flash: hosted web search is disabled for {agent}; Flash does not provide that service.");
    }
    command.args(arguments);
    let error = command.exec();
    bail!("cannot start {}: {error}", executable.display())
}
