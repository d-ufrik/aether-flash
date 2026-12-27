//! Model CDN prototype and signed per-track Splash runtime updater (zero
//! Hugging Face runtime dependency).
//!
//! Features HTTP Range resume, streaming SHA-256 verification, atomic
//! `.partial` -> final promotion, cancellation, and live progress tracking.

use std::{
    collections::{HashMap, HashSet},
    path::{Component, Path, PathBuf},
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc,
    },
    time::{Duration, Instant},
};

use anyhow::{Context, Result};
use flate2::read::GzDecoder;
use futures_util::StreamExt;
use serde::{Deserialize, Serialize};
use tar::{Archive, EntryType};
use tokio::{fs::OpenOptions, io::AsyncWriteExt, sync::RwLock};

use crate::{
    catalog,
    hardware::HostHardware,
    updater::{
        sha256_file, verify_ed25519_hex, verify_engine_runtime_package,
        verify_manifest_compatibility, PackageManifest, PackageStore,
    },
};

/// Default Flash R2 CDN base URL; override via `AETHER_FLASH_CDN_URL` or Settings.
pub const DEFAULT_CDN_BASE_URL: &str = "https://flash-models.deivid.ws";
const ENGINE_RELEASE_PUBLIC_KEY_HEX: Option<&str> =
    option_env!("AETHER_FLASH_ENGINE_RELEASE_PUBLIC_KEY_HEX");
const ENGINE_RELEASE_URL: Option<&str> = option_env!("AETHER_FLASH_ENGINE_RELEASE_URL");

fn validate_engine_release_url(url: &reqwest::Url) -> Result<()> {
    let loopback = matches!(url.host_str(), Some("127.0.0.1" | "[::1]"));
    anyhow::ensure!(
        url.host_str().is_some()
            && url.username().is_empty()
            && url.password().is_none()
            && (url.scheme() == "https"
                || (cfg!(debug_assertions) && url.scheme() == "http" && loopback)),
        "engine release URLs require HTTPS (debug fixtures may use loopback HTTP)"
    );
    Ok(())
}

fn engine_release_base() -> Result<reqwest::Url> {
    #[cfg(debug_assertions)]
    if let Ok(fixture) = std::env::var("AETHER_FLASH_TEST_ENGINE_RELEASE_URL") {
        let url = parse_engine_release_base(&fixture)?;
        anyhow::ensure!(
            matches!(url.host_str(), Some("127.0.0.1" | "[::1]")),
            "the engine release fixture must use an IP loopback address"
        );
        return Ok(url);
    }
    parse_engine_release_base(ENGINE_RELEASE_URL.context(
        "engine updates are disabled because this Flash build has no project release URL",
    )?)
}

fn parse_engine_release_base(value: &str) -> Result<reqwest::Url> {
    let parsed = reqwest::Url::parse(value).context("invalid project engine release URL")?;
    validate_engine_release_url(&parsed)?;
    anyhow::ensure!(
        parsed.query().is_none() && parsed.fragment().is_none(),
        "project engine release URL must be a base path without a query or fragment"
    );
    reqwest::Url::parse(&format!("{}/", parsed.as_str().trim_end_matches('/')))
        .context("invalid project engine release base path")
}

#[derive(Clone, Debug, Deserialize, Serialize)]
pub struct ModelFileEntry {
    pub path: String,
    pub url: String,
    pub size_bytes: u64,
    pub sha256: String,
}

#[derive(Clone, Debug, Deserialize, Serialize)]
pub struct ModelBundleManifest {
    pub schema_version: u32,
    pub alias: String,
    pub engine_id: String,
    pub engine_track: String,
    pub revision: String,
    pub draft_repo: String,
    pub files: Vec<ModelFileEntry>,
    #[serde(default)]
    pub draft_dir: Option<String>,
}

#[derive(Clone, Debug, Deserialize, Serialize)]
pub struct RemoteEngineManifest {
    #[serde(flatten)]
    pub package: PackageManifest,
    pub archive_url: String,
    #[serde(default)]
    pub archive_size_bytes: Option<u64>,
    /// Detached signature over this structure serialized with the field omitted.
    #[serde(skip_serializing)]
    pub signature_ed25519: String,
}

impl RemoteEngineManifest {
    fn verify_signature(&self, public_key_hex: &str) -> Result<()> {
        let payload = serde_json::to_vec(self).context("serializing canonical engine manifest")?;
        verify_ed25519_hex(public_key_hex, &self.signature_ed25519, &payload)
    }
}

#[cfg(test)]
mod engine_manifest_tests {
    use super::RemoteEngineManifest;
    use crate::updater::PackageManifest;
    use ring::signature::{Ed25519KeyPair, KeyPair};

    #[test]
    fn verifies_canonical_typed_engine_manifest_and_rejects_tampering() {
        let pair = Ed25519KeyPair::from_seed_unchecked(&[0x3c; 32]).unwrap();
        let public_key_hex = pair
            .public_key()
            .as_ref()
            .iter()
            .map(|byte| format!("{byte:02x}"))
            .collect::<String>();
        let mut manifest = RemoteEngineManifest {
            package: PackageManifest {
                schema_version: 1,
                engine_family: "splash-m3-plus".into(),
                version: "1.9.1-flash.1".into(),
                source_repository: "https://github.com/incoai/splash".into(),
                source_commit: "f3e5792cbc15d0faeea8236c0e62cb3caba0f9d4".into(),
                python_version: "3.13.15".into(),
                minimum_macos: "26.4".into(),
                arch: "aarch64".into(),
                archive_sha256: "a".repeat(64),
            },
            archive_url: "engines/splash-m3-plus-1.9.1-flash.1.tar.gz".into(),
            archive_size_bytes: Some(1234),
            signature_ed25519: String::new(),
        };
        let payload = serde_json::to_vec(&manifest).unwrap();
        manifest.signature_ed25519 = pair
            .sign(&payload)
            .as_ref()
            .iter()
            .map(|byte| format!("{byte:02x}"))
            .collect();
        manifest.verify_signature(&public_key_hex).unwrap();

        manifest.archive_url.push_str(".tampered");
        assert!(manifest.verify_signature(&public_key_hex).is_err());
    }
}

#[derive(Clone, Debug, Serialize)]
pub struct DownloadJobStatus {
    pub id: String,
    pub kind: &'static str,
    pub phase: &'static str,
    pub received_bytes: u64,
    pub total_bytes: u64,
    pub bytes_per_sec: f64,
    pub current_file: Option<String>,
    pub error: Option<String>,
}

struct JobEntry {
    status: DownloadJobStatus,
    cancel: Arc<AtomicBool>,
}

#[derive(Clone, Copy)]
struct DownloadTransfer {
    base_received: u64,
    expected_size: u64,
    started: Instant,
}

#[derive(Clone)]
pub struct DownloadManager {
    client: reqwest::Client,
    cdn_base_url: Arc<RwLock<String>>,
    models_dir: Arc<RwLock<PathBuf>>,
    packages: PackageStore,
    host: HostHardware,
    jobs: Arc<RwLock<HashMap<String, JobEntry>>>,
}

/// Validate a relative manifest file path against path traversal.
pub fn validate_relative_path(raw: &str) -> Result<PathBuf> {
    anyhow::ensure!(
        !raw.is_empty() && !raw.contains('\\'),
        "invalid manifest file path '{raw}'"
    );
    let path = Path::new(raw);
    anyhow::ensure!(
        !path.is_absolute(),
        "manifest path must be relative: '{raw}'"
    );
    for comp in path.components() {
        match comp {
            Component::Normal(_) => {}
            _ => anyhow::bail!("unsafe manifest path component in '{raw}'"),
        }
    }
    Ok(path.to_path_buf())
}

const PARTIAL_MANIFEST_KEY: &str = ".manifest-key";

/// Resume only files staged under the same manifest and feed.
async fn prepare_model_staging(root: &Path, manifest_key: &str) -> Result<()> {
    let key_path = root.join(PARTIAL_MANIFEST_KEY);
    match tokio::fs::read_to_string(&key_path).await {
        Ok(existing) if existing == manifest_key => return Ok(()),
        Ok(_) => {}
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
        Err(error) => return Err(error).context("reading staged model manifest key"),
    }
    match tokio::fs::remove_dir_all(root).await {
        Ok(()) => {}
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
        Err(error) => return Err(error).context("discarding obsolete partial model files"),
    }
    tokio::fs::create_dir_all(root).await?;
    tokio::fs::write(key_path, manifest_key).await?;
    Ok(())
}

/// Promote a verified bundle. A replacement keeps the old directory in place
/// until the filesystem can atomically exchange it with the new one.
fn promote_model_bundle(staging: &Path, installed: &Path, alias: &str) -> Result<()> {
    match std::fs::symlink_metadata(installed) {
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            return std::fs::rename(staging, installed).context("installing verified model");
        }
        Err(error) => return Err(error).context("inspecting installed model"),
        Ok(metadata) => anyhow::ensure!(metadata.is_dir(), "model destination is not a directory"),
    }
    let current: ModelBundleManifest = serde_json::from_slice(
        &std::fs::read(installed.join("installed.json"))
            .context("model destination is not a Flash installation")?,
    )
    .context("reading existing model installation metadata")?;
    anyhow::ensure!(
        current.alias == alias,
        "model destination belongs to a different installation"
    );

    #[cfg(target_os = "macos")]
    {
        use std::{ffi::CString, os::unix::ffi::OsStrExt};

        let source = CString::new(staging.as_os_str().as_bytes())?;
        let destination = CString::new(installed.as_os_str().as_bytes())?;
        // SAFETY: both absolute path arguments are NUL-terminated and live
        // through the call. RENAME_SWAP changes both directory names atomically.
        let result = unsafe {
            libc::renameatx_np(
                libc::AT_FDCWD,
                source.as_ptr(),
                libc::AT_FDCWD,
                destination.as_ptr(),
                libc::RENAME_SWAP,
            )
        };
        if result != 0 {
            return Err(std::io::Error::last_os_error()).context("replacing model atomically");
        }
        if let Err(error) = std::fs::remove_dir_all(staging) {
            tracing::warn!(%error, "could not remove displaced model files from staging");
        }
        Ok(())
    }
    #[cfg(not(target_os = "macos"))]
    anyhow::bail!("atomic model replacement is supported on macOS")
}

/// Validate and unpack a gzip-compressed engine archive without allowing paths,
/// hard links, special files or symlink targets to escape the staging root.
fn extract_engine_archive(archive_path: &Path, destination: &Path) -> Result<PathBuf> {
    let file = std::fs::File::open(archive_path)?;
    let mut archive = Archive::new(GzDecoder::new(file));
    let mut root: Option<std::ffi::OsString> = None;
    let mut paths = HashSet::new();
    for item in archive
        .entries()
        .context("reading engine archive entries")?
    {
        let entry = item.context("reading engine archive entry")?;
        let path = entry
            .path()
            .context("reading engine archive path")?
            .into_owned();
        let text = path
            .to_str()
            .context("engine archive paths must be valid UTF-8")?;
        let safe_path = validate_relative_path(text)?;
        let mut components = safe_path.components();
        let first = match components.next() {
            Some(Component::Normal(name)) => name.to_os_string(),
            _ => anyhow::bail!("engine archive entry has no safe root directory: '{text}'"),
        };
        if let Some(expected) = &root {
            anyhow::ensure!(
                expected == &first,
                "engine archive must have exactly one top-level directory"
            );
        } else {
            root = Some(first);
        }
        anyhow::ensure!(
            paths.insert(safe_path.clone()),
            "duplicate engine archive path '{text}'"
        );

        match entry.header().entry_type() {
            EntryType::Regular | EntryType::Continuous | EntryType::Directory => {}
            EntryType::Symlink => {
                let target = entry
                    .link_name()
                    .context("reading engine archive symlink target")?
                    .context("engine archive symlink has no target")?;
                anyhow::ensure!(
                    !target.is_absolute()
                        && target.components().all(|part| {
                            matches!(part, Component::Normal(_) | Component::CurDir)
                        }),
                    "unsafe engine archive symlink target '{}'",
                    target.display()
                );
            }
            _ => anyhow::bail!(
                "unsupported engine archive entry type {:?} at '{text}'",
                entry.header().entry_type()
            ),
        }
    }
    let root = root.context("engine archive is empty")?;

    std::fs::create_dir_all(destination)?;
    let file = std::fs::File::open(archive_path)?;
    let mut archive = Archive::new(GzDecoder::new(file));
    archive
        .unpack(destination)
        .context("safely unpacking engine archive")?;
    let extracted_root = destination.join(root);
    anyhow::ensure!(
        extracted_root.is_dir(),
        "engine archive top-level directory was not extracted"
    );
    Ok(extracted_root)
}

fn resolve_url(base: &str, path_or_url: &str) -> Result<String> {
    if path_or_url.starts_with("https://")
        || path_or_url.starts_with("http://127.0.0.1")
        || path_or_url.starts_with("http://localhost")
    {
        return Ok(path_or_url.to_owned());
    }
    anyhow::ensure!(
        !path_or_url.starts_with("http://"),
        "refusing insecure non-loopback HTTP URL '{path_or_url}'"
    );
    let base = base.trim_end_matches('/');
    let rel = path_or_url.trim_start_matches('/');
    Ok(format!("{base}/{rel}"))
}

pub fn is_model_installed(
    models_dir: &Path,
    alias: &str,
    track: crate::hardware::EngineTrack,
) -> bool {
    validate_installed_bundle(models_dir, alias, track).is_ok()
}

/// Keep every split GGUF target together before publishing an install marker.
fn validate_gguf_target(
    entry: &catalog::CatalogEntry,
    files: &[ModelFileEntry],
    installed_root: Option<&Path>,
) -> Result<()> {
    if !matches!(entry.format, catalog::ModelFormat::Gguf) {
        return Ok(());
    }
    let mut targets = HashSet::new();
    for file in files {
        let path = validate_relative_path(&file.path)?;
        let name = path
            .file_name()
            .and_then(|name| name.to_str())
            .unwrap_or("");
        if path.starts_with("draft") || !name.ends_with(".gguf") || name.starts_with("mmproj") {
            continue;
        }
        anyhow::ensure!(
            targets.insert(file.path.as_str()),
            "duplicate GGUF target path"
        );
        if let Some(root) = installed_root {
            let metadata = std::fs::metadata(root.join(path))
                .with_context(|| format!("missing installed GGUF target '{}'", file.path))?;
            anyhow::ensure!(
                metadata.is_file() && metadata.len() == file.size_bytes,
                "installed GGUF target has an unexpected size: {}",
                file.path
            );
        }
    }
    let first = targets
        .iter()
        .next()
        .context("model bundle has no GGUF target")?;
    let stem = first
        .strip_suffix(".gguf")
        .expect("target has a GGUF extension");
    if let Some((prefix_and_index, total)) = stem.rsplit_once("-of-") {
        let (prefix, _) = prefix_and_index
            .rsplit_once('-')
            .context("invalid GGUF shard filename")?;
        let count: usize = total.parse().context("invalid GGUF shard count")?;
        anyhow::ensure!(
            total.len() == 5 && count > 1 && targets.len() == count,
            "incomplete GGUF shard set"
        );
        for index in 1..=count {
            anyhow::ensure!(
                targets.contains(format!("{prefix}-{index:05}-of-{count:05}.gguf").as_str()),
                "missing GGUF shard {index} of {count}"
            );
        }
    } else {
        anyhow::ensure!(targets.len() == 1, "ambiguous GGUF target files");
        anyhow::ensure!(
            entry.alias != "flash__qwen4-35b-a3b-iq4nl",
            "Qwen4 IQ4_NL requires its split GGUF files"
        );
    }
    Ok(())
}

/// Ensure a locally installed bundle records the selected model's matching
/// DFlash2 draft and retains its basic files. Splash performs its own detailed
/// format/compatibility checks; this does not authenticate an unsigned marker.
pub fn validate_installed_bundle(
    models_dir: &Path,
    alias: &str,
    track: crate::hardware::EngineTrack,
) -> Result<()> {
    let entry = catalog::find_model(alias).context("unknown model")?;
    anyhow::ensure!(
        entry.supports_track(track),
        "model is not available for this Splash track"
    );
    let expected_draft_repo = entry.draft_repo_for_track(track);
    let root = models_dir.join(entry.alias);
    let bytes =
        std::fs::read(root.join("installed.json")).context("missing installation metadata")?;
    let manifest: ModelBundleManifest =
        serde_json::from_slice(&bytes).context("invalid installation metadata")?;
    anyhow::ensure!(
        manifest.schema_version == 2
            && manifest.alias == entry.alias
            && manifest.engine_id == entry.engine_id
            && manifest.engine_track == track.as_str()
            && manifest.draft_repo == expected_draft_repo
            && manifest.draft_dir.as_deref() == Some("draft"),
        "installed model does not identify the required DFlash2 draft"
    );
    validate_gguf_target(entry, &manifest.files, Some(&root))?;
    let has_draft_weights = manifest.files.iter().any(|file| {
        file.path.starts_with("draft/")
            && file.path.ends_with(".safetensors")
            && validate_relative_path(&file.path).is_ok_and(|path| root.join(path).is_file())
    });
    anyhow::ensure!(
        manifest
            .files
            .iter()
            .any(|file| file.path == "draft/config.json")
            && root.join("draft/config.json").is_file()
            && has_draft_weights,
        "installed model is missing DFlash2 draft configuration or weights"
    );
    Ok(())
}

pub fn remove_installed_model(models_dir: &Path, alias: &str) -> Result<()> {
    anyhow::ensure!(
        catalog::find_model(alias).is_some(),
        "unknown model alias '{alias}'"
    );
    let target = models_dir.join(alias);
    if target.exists() {
        std::fs::remove_dir_all(&target)
            .with_context(|| format!("removing model directory {}", target.display()))?;
    }
    let partial = models_dir.join(".partial").join(alias);
    if partial.exists() {
        let _ = std::fs::remove_dir_all(&partial);
    }
    Ok(())
}

impl DownloadManager {
    pub fn new(
        cdn_base_url: String,
        models_dir: PathBuf,
        packages: PackageStore,
        host: HostHardware,
    ) -> Result<Self> {
        let client = reqwest::Client::builder()
            .connect_timeout(Duration::from_secs(15))
            .build()?;
        Ok(Self {
            client,
            cdn_base_url: Arc::new(RwLock::new(cdn_base_url)),
            models_dir: Arc::new(RwLock::new(models_dir)),
            packages,
            host,
            jobs: Arc::new(RwLock::new(HashMap::new())),
        })
    }

    pub async fn set_cdn_base_url(&self, url: String) {
        *self.cdn_base_url.write().await = url;
    }

    pub async fn cdn_base_url(&self) -> String {
        self.cdn_base_url.read().await.clone()
    }

    pub async fn set_models_dir(&self, dir: PathBuf) {
        *self.models_dir.write().await = dir;
    }

    pub async fn models_dir(&self) -> PathBuf {
        self.models_dir.read().await.clone()
    }

    pub async fn list_jobs(&self) -> Vec<DownloadJobStatus> {
        let jobs = self.jobs.read().await;
        let mut out: Vec<_> = jobs.values().map(|e| e.status.clone()).collect();
        out.sort_by(|a, b| a.id.cmp(&b.id));
        out
    }

    pub async fn cancel_job(&self, id: &str) -> bool {
        let jobs = self.jobs.read().await;
        if let Some(entry) = jobs.get(id).filter(|entry| {
            matches!(
                entry.status.phase,
                "fetching_manifest" | "downloading" | "verifying"
            )
        }) {
            entry.cancel.store(true, Ordering::Relaxed);
            true
        } else {
            false
        }
    }

    async fn update_job<F: FnOnce(&mut DownloadJobStatus)>(&self, id: &str, f: F) {
        let mut jobs = self.jobs.write().await;
        if let Some(entry) = jobs.get_mut(id) {
            f(&mut entry.status);
        }
    }

    /// Start an asynchronous R2 model download for an allowlisted model alias/ID.
    pub async fn start_model_download(&self, identifier: &str) -> Result<DownloadJobStatus> {
        let entry = catalog::find_model(identifier)
            .ok_or_else(|| anyhow::anyhow!("model '{identifier}' is not in Flash's allowlist"))?;
        anyhow::ensure!(
            catalog::is_offered(entry),
            "model '{}' is no longer offered for new installations",
            entry.engine_id
        );
        let track = self
            .host
            .track
            .ok_or_else(|| anyhow::anyhow!("host has no supported Splash engine track"))?;
        anyhow::ensure!(
            entry.supports_track(track),
            "model '{}' is not allowlisted for track '{}'",
            entry.engine_id,
            track.as_str()
        );
        anyhow::ensure!(
            self.host.total_memory_gb >= entry.minimum_for_track(track),
            "model '{}' is not compatible with this device's memory",
            entry.engine_id
        );
        let id = entry.alias.to_owned();
        let draft_repo = entry.draft_repo_for_track(track);
        let mut jobs = self.jobs.write().await;
        if jobs.get(&id).is_some_and(|existing| {
            matches!(
                existing.status.phase,
                "fetching_manifest" | "downloading" | "verifying" | "installing"
            )
        }) {
            anyhow::bail!("download already in progress for '{id}'");
        }
        let status = DownloadJobStatus {
            id: id.clone(),
            kind: "model",
            phase: "fetching_manifest",
            received_bytes: 0,
            total_bytes: 0,
            bytes_per_sec: 0.0,
            current_file: None,
            error: None,
        };
        let cancel = Arc::new(AtomicBool::new(false));
        jobs.insert(
            id.clone(),
            JobEntry {
                status: status.clone(),
                cancel: cancel.clone(),
            },
        );
        drop(jobs);
        let mgr = self.clone();
        let alias = entry.alias;
        let engine_id = entry.engine_id;
        let track_name = track.as_str();
        tokio::spawn(async move {
            if let Err(error) = mgr
                .run_model_download(alias, engine_id, track_name, draft_repo, cancel)
                .await
            {
                let cancelled = error.to_string().contains("cancelled");
                mgr.update_job(alias, |s| {
                    s.phase = if cancelled { "cancelled" } else { "failed" };
                    s.error = Some(error.to_string());
                })
                .await;
            }
        });
        Ok(status)
    }

    async fn run_model_download(
        &self,
        alias: &str,
        expected_engine_id: &str,
        expected_engine_track: &str,
        expected_draft_repo: &str,
        cancel: Arc<AtomicBool>,
    ) -> Result<()> {
        let cdn = self.cdn_base_url().await;
        let models_dir = self.models_dir().await;
        let manifest_url = resolve_url(
            &cdn,
            &format!("models/{expected_engine_track}/{alias}/manifest.json"),
        )?;
        let manifest: ModelBundleManifest = self
            .client
            .get(&manifest_url)
            .send()
            .await
            .with_context(|| format!("fetching model manifest from {manifest_url}"))?
            .error_for_status()
            .context("R2 model manifest returned error status")?
            .json()
            .await
            .context("parsing R2 model manifest JSON")?;
        anyhow::ensure!(
            manifest.schema_version == 2
                && manifest.alias == alias
                && manifest.engine_id == expected_engine_id
                && manifest.engine_track == expected_engine_track
                && manifest.draft_repo == expected_draft_repo
                && manifest.draft_dir.as_deref() == Some("draft")
                && !manifest.files.is_empty(),
            "model manifest identity mismatch for '{alias}'"
        );
        anyhow::ensure!(
            manifest.files.iter().any(|f| f.path == "draft/config.json")
                && manifest
                    .files
                    .iter()
                    .any(|f| f.path.starts_with("draft/") && f.path.ends_with(".safetensors")),
            "model bundle must include its DFlash2 draft configuration and weights"
        );
        let entry = catalog::find_model(alias).context("unknown model")?;
        validate_gguf_target(entry, &manifest.files, None)?;
        let mut paths = HashSet::new();
        let mut total_bytes = 0_u64;
        for file in &manifest.files {
            let path = validate_relative_path(&file.path)?;
            anyhow::ensure!(
                !path.starts_with(PARTIAL_MANIFEST_KEY) && !path.starts_with("installed.json"),
                "reserved model bundle path: {}",
                file.path
            );
            anyhow::ensure!(paths.insert(path), "duplicate model path: {}", file.path);
            total_bytes = total_bytes
                .checked_add(file.size_bytes)
                .context("model bundle size overflow")?;
        }
        let manifest_key =
            crate::keys::sha256_hex(&serde_json::to_string(&(&cdn, &manifest))?);
        self.update_job(alias, |s| {
            s.phase = "downloading";
            s.total_bytes = total_bytes;
        })
        .await;

        let partial_root = models_dir.join(".partial").join(alias);
        prepare_model_staging(&partial_root, &manifest_key).await?;

        let mut completed_bytes: u64 = 0;
        let started = Instant::now();
        for file in &manifest.files {
            let rel = validate_relative_path(&file.path)?;
            let dest = partial_root.join(&rel);
            let url = resolve_url(&cdn, &file.url)?;
            self.update_job(alias, |s| {
                s.current_file = Some(file.path.clone());
            })
            .await;
            self.download_file_resumable(
                alias,
                &url,
                &dest,
                DownloadTransfer {
                    base_received: completed_bytes,
                    expected_size: file.size_bytes,
                    started,
                },
                &cancel,
            )
            .await?;
            self.update_job(alias, |s| {
                s.phase = "verifying";
            })
            .await;
            let dest_clone = dest.clone();
            let actual_hash =
                tokio::task::spawn_blocking(move || sha256_file(&dest_clone)).await??;
            if !actual_hash.eq_ignore_ascii_case(file.sha256.trim()) {
                let _ = tokio::fs::remove_file(&dest).await;
                anyhow::bail!(
                    "SHA-256 mismatch for '{}': expected {}, got {actual_hash}",
                    file.path,
                    file.sha256
                );
            }
            completed_bytes = completed_bytes.saturating_add(file.size_bytes);
            self.update_job(alias, |s| {
                s.phase = "downloading";
                s.received_bytes = completed_bytes;
            })
            .await;
        }

        {
            let mut jobs = self.jobs.write().await;
            anyhow::ensure!(!cancel.load(Ordering::Relaxed), "download cancelled");
            if let Some(entry) = jobs.get_mut(alias) {
                entry.status.phase = "installing";
            }
        }
        let marker = serde_json::to_string_pretty(&manifest)?;
        tokio::fs::write(partial_root.join("installed.json"), marker).await?;

        let final_dir = models_dir.join(alias);
        let installed = final_dir.clone();
        let model_alias = alias.to_owned();
        tokio::task::spawn_blocking(move || {
            promote_model_bundle(&partial_root, &installed, &model_alias)
        })
        .await??;
        let _ = tokio::fs::remove_file(final_dir.join(PARTIAL_MANIFEST_KEY)).await;
        self.update_job(alias, |s| {
            s.phase = "done";
            s.received_bytes = total_bytes;
            s.current_file = None;
            s.error = None;
        })
        .await;
        Ok(())
    }

    /// Start an independently signed engine update for the detected track.
    pub async fn start_engine_install(
        &self,
        engine_running: bool,
        lifecycle: tokio::sync::OwnedMutexGuard<()>,
    ) -> Result<DownloadJobStatus> {
        anyhow::ensure!(
            ENGINE_RELEASE_PUBLIC_KEY_HEX.is_some(),
            "engine updates are disabled because this Flash build has no trusted release signing key"
        );
        anyhow::ensure!(
            !engine_running,
            "stop the active Splash engine before installing or updating the engine runtime"
        );
        let release_base = engine_release_base()?;
        let track = self
            .host
            .track
            .ok_or_else(|| anyhow::anyhow!("host has no supported Splash engine track"))?;
        anyhow::ensure!(
            self.host.supported,
            "{}",
            self.host
                .unsupported_reason
                .as_deref()
                .unwrap_or("host is unsupported")
        );
        let id = format!("engine:{}", track.as_str());
        {
            let jobs = self.jobs.read().await;
            if let Some(existing) = jobs.get(&id) {
                if matches!(
                    existing.status.phase,
                    "fetching_manifest" | "downloading" | "verifying" | "extracting"
                ) {
                    anyhow::bail!("engine runtime installation already in progress");
                }
            }
        }
        let status = DownloadJobStatus {
            id: id.clone(),
            kind: "engine",
            phase: "fetching_manifest",
            received_bytes: 0,
            total_bytes: 0,
            bytes_per_sec: 0.0,
            current_file: None,
            error: None,
        };
        let cancel = Arc::new(AtomicBool::new(false));
        self.jobs.write().await.insert(
            id.clone(),
            JobEntry {
                status: status.clone(),
                cancel: cancel.clone(),
            },
        );
        let mgr = self.clone();
        let job_id = id.clone();
        tokio::spawn(async move {
            let _lifecycle = lifecycle;
            if let Err(error) = mgr
                .run_engine_install(&job_id, track.as_str(), release_base, cancel)
                .await
            {
                let cancelled = error.to_string().contains("cancelled");
                mgr.update_job(&job_id, |s| {
                    s.phase = if cancelled { "cancelled" } else { "failed" };
                    s.error = Some(error.to_string());
                })
                .await;
            }
        });
        Ok(status)
    }

    async fn run_engine_install(
        &self,
        job_id: &str,
        track_name: &str,
        release_base: reqwest::Url,
        cancel: Arc<AtomicBool>,
    ) -> Result<()> {
        let manifest_url = release_base.join(&format!("engines/{track_name}/manifest.json"))?;
        let remote: RemoteEngineManifest = self
            .client
            .get(manifest_url.clone())
            .send()
            .await
            .with_context(|| format!("fetching engine manifest from {manifest_url}"))?
            .error_for_status()
            .context("engine release manifest returned error status")?
            .json()
            .await
            .context("parsing engine release manifest JSON")?;
        remote.verify_signature(ENGINE_RELEASE_PUBLIC_KEY_HEX.expect("checked above"))?;
        verify_manifest_compatibility(&remote.package, &self.host)?;
        let archive_size = remote
            .archive_size_bytes
            .filter(|size| *size > 0)
            .context("signed engine manifest must declare a non-zero archive_size_bytes")?;

        let staged_parent = self
            .packages
            .releases_dir()
            .parent()
            .unwrap()
            .join("staged");
        tokio::fs::create_dir_all(&staged_parent).await?;
        let archive_path = staged_parent.join(format!("{}.tar.gz.partial", remote.package.version));
        let archive_url = release_base
            .join(&remote.archive_url)
            .context("invalid signed engine archive URL")?;
        validate_engine_release_url(&archive_url)?;

        self.update_job(job_id, |s| {
            s.phase = "downloading";
            s.total_bytes = archive_size;
            s.current_file = Some(format!("splash-{}.tar.gz", remote.package.version));
        })
        .await;

        let started = Instant::now();
        self.download_file_resumable(
            job_id,
            archive_url.as_str(),
            &archive_path,
            DownloadTransfer {
                base_received: 0,
                expected_size: archive_size,
                started,
            },
            &cancel,
        )
        .await?;

        // Authenticate the exact downloaded bytes before asking the system tar
        // utility to parse or extract them. PackageStore repeats the digest
        // check during promotion as defense in depth.
        let archive_for_hash = archive_path.clone();
        let expected_hash = remote.package.archive_sha256.clone();
        tokio::task::spawn_blocking(move || -> Result<()> {
            let actual = sha256_file(&archive_for_hash)?;
            anyhow::ensure!(
                actual.eq_ignore_ascii_case(expected_hash.trim()),
                "engine archive SHA-256 mismatch: expected {}, got {actual}",
                expected_hash
            );
            Ok(())
        })
        .await??;

        self.update_job(job_id, |s| {
            s.phase = "extracting";
        })
        .await;

        let extract_dir = staged_parent.join(format!("extract-{}", remote.package.version));
        if extract_dir.exists() {
            tokio::fs::remove_dir_all(&extract_dir).await?;
        }
        tokio::fs::create_dir_all(&extract_dir).await?;
        let packages = self.packages.clone();
        let pkg_manifest = remote.package.clone();
        let host = self.host.clone();
        let arch_clone = archive_path.clone();
        let extract_clone = extract_dir.clone();
        let install_result = tokio::task::spawn_blocking(move || -> Result<()> {
            let staged_runtime = extract_engine_archive(&arch_clone, &extract_clone)?;
            verify_engine_runtime_package(&staged_runtime, &pkg_manifest)?;
            packages.install_staged(&arch_clone, &staged_runtime, &pkg_manifest, &host)?;
            packages.activate(&pkg_manifest.version, false)?;
            Ok(())
        })
        .await
        .context("engine package worker failed")?;
        let _ = tokio::fs::remove_dir_all(&extract_dir).await;
        install_result?;

        let _ = tokio::fs::remove_file(&archive_path).await;
        self.update_job(job_id, |s| {
            s.phase = "done";
            s.current_file = None;
            s.error = None;
        })
        .await;
        Ok(())
    }

    async fn download_file_resumable(
        &self,
        job_id: &str,
        url: &str,
        dest: &Path,
        transfer: DownloadTransfer,
        cancel: &Arc<AtomicBool>,
    ) -> Result<()> {
        let DownloadTransfer {
            base_received,
            expected_size,
            started,
        } = transfer;
        if let Some(parent) = dest.parent() {
            tokio::fs::create_dir_all(parent).await?;
        }
        let existing_len = tokio::fs::metadata(dest)
            .await
            .map(|m| m.len())
            .unwrap_or(0);
        anyhow::ensure!(
            existing_len <= expected_size,
            "partial download already exceeds declared size ({existing_len} > {expected_size})"
        );
        if existing_len == expected_size && expected_size > 0 {
            self.update_job(job_id, |s| {
                s.received_bytes = base_received.saturating_add(existing_len);
            })
            .await;
            return Ok(());
        }
        let mut req = self.client.get(url);
        if existing_len > 0 {
            req = req.header(reqwest::header::RANGE, format!("bytes={existing_len}-"));
        }
        let resp = req
            .send()
            .await
            .with_context(|| format!("downloading {url}"))?;
        let status = resp.status();
        if let Some(content_length) = resp.content_length() {
            let resulting_size = if status == reqwest::StatusCode::PARTIAL_CONTENT {
                existing_len.saturating_add(content_length)
            } else {
                content_length
            };
            anyhow::ensure!(
                resulting_size <= expected_size,
                "server response exceeds declared file size ({resulting_size} > {expected_size})"
            );
        }
        if status == reqwest::StatusCode::PARTIAL_CONTENT {
            anyhow::ensure!(
                existing_len > 0 && existing_len < expected_size,
                "unexpected partial response without a resumable file"
            );
            let expected_range =
                format!("bytes {existing_len}-{}/{expected_size}", expected_size - 1);
            let actual_range = resp
                .headers()
                .get(reqwest::header::CONTENT_RANGE)
                .and_then(|value| value.to_str().ok());
            anyhow::ensure!(
                actual_range == Some(expected_range.as_str()),
                "server Content-Range does not match requested bytes ({expected_range})"
            );
            anyhow::ensure!(
                resp.content_length()
                    .is_none_or(|len| len == expected_size - existing_len),
                "partial response length does not match Content-Range"
            );
        }
        let (mut file, mut file_received) = if status == reqwest::StatusCode::PARTIAL_CONTENT {
            let f = OpenOptions::new()
                .create(true)
                .append(true)
                .open(dest)
                .await?;
            (f, existing_len)
        } else if status.is_success() {
            let f = OpenOptions::new()
                .create(true)
                .write(true)
                .truncate(true)
                .open(dest)
                .await?;
            (f, 0)
        } else {
            anyhow::bail!("download failed for {url}: HTTP {status}");
        };

        if let Some(len) = resp.content_length() {
            let file_total = file_received.saturating_add(len);
            self.update_job(job_id, |s| {
                if s.total_bytes == 0 {
                    s.total_bytes = base_received.saturating_add(file_total);
                }
            })
            .await;
        }

        let mut stream = resp.bytes_stream();
        let mut cancel_check = tokio::time::interval(Duration::from_millis(200));
        cancel_check.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        loop {
            anyhow::ensure!(!cancel.load(Ordering::Relaxed), "download cancelled");
            let chunk = tokio::select! {
                item = stream.next() => item,
                _ = cancel_check.tick() => continue,
            };
            let Some(chunk) = chunk else { break };
            let bytes = chunk.context("reading download stream")?;
            anyhow::ensure!(
                file_received.saturating_add(bytes.len() as u64) <= expected_size,
                "download exceeded declared file size ({expected_size} bytes)"
            );
            file.write_all(&bytes).await?;
            file_received = file_received.saturating_add(bytes.len() as u64);
            let total_rx = base_received.saturating_add(file_received);
            let elapsed = started.elapsed().as_secs_f64().max(0.001);
            self.update_job(job_id, |s| {
                s.received_bytes = total_rx;
                s.bytes_per_sec = total_rx as f64 / elapsed;
            })
            .await;
        }
        file.flush().await?;
        anyhow::ensure!(
            file_received == expected_size,
            "download size mismatch: expected {expected_size} bytes, received {file_received}"
        );
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::{
        extract_engine_archive, validate_installed_bundle, validate_relative_path, EntryType,
    };
    use crate::hardware::EngineTrack;
    use flate2::{write::GzEncoder, Compression};
    use std::{fs::File, io::Cursor};
    use tar::{Builder, Header};

    fn append_file(builder: &mut Builder<GzEncoder<File>>, path: &str, body: &[u8]) {
        let mut header = Header::new_gnu();
        header.set_size(body.len() as u64);
        header.set_mode(0o644);
        header.set_cksum();
        builder
            .append_data(&mut header, path, Cursor::new(body))
            .unwrap();
    }

    fn make_archive(path: &std::path::Path, symlink_target: &str) {
        let encoder = GzEncoder::new(File::create(path).unwrap(), Compression::default());
        let mut archive = Builder::new(encoder);
        append_file(
            &mut archive,
            "splash/release.json",
            b"{\"version\":\"test\"}",
        );
        append_file(&mut archive, "splash/python/bin/python3.13", b"python");
        append_file(&mut archive, "splash/install/launcher.py", b"# launcher");
        let mut link = Header::new_gnu();
        link.set_entry_type(EntryType::symlink());
        link.set_mode(0o777);
        link.set_size(0);
        link.set_cksum();
        archive
            .append_link(&mut link, "splash/python/bin/python3", symlink_target)
            .unwrap();
        archive.into_inner().unwrap().finish().unwrap();
    }

    #[test]
    fn rejects_path_traversal_in_manifest_paths() {
        assert!(validate_relative_path("../escape.gguf").is_err());
        assert!(validate_relative_path("/etc/passwd").is_err());
        assert!(validate_relative_path("a\\b.gguf").is_err());
        assert!(validate_relative_path("draft/model.safetensors").is_ok());
    }

    #[test]
    fn safely_extracts_internal_symlinks_and_rejects_escaping_targets() {
        let tmp = tempfile::tempdir().unwrap();
        let safe_archive = tmp.path().join("safe.tar.gz");
        make_archive(&safe_archive, "python3.13");
        let safe_root = extract_engine_archive(&safe_archive, &tmp.path().join("safe")).unwrap();
        assert_eq!(
            std::fs::read_to_string(safe_root.join("release.json")).unwrap(),
            "{\"version\":\"test\"}"
        );
        assert!(safe_root.join("python/bin/python3").is_symlink());

        let unsafe_archive = tmp.path().join("unsafe.tar.gz");
        make_archive(&unsafe_archive, "../../../../outside");
        let unsafe_root = tmp.path().join("unsafe");
        assert!(extract_engine_archive(&unsafe_archive, &unsafe_root).is_err());
        assert!(!tmp.path().join("outside").exists());
        assert!(!unsafe_root.join("splash/python/bin/python3").exists());
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn replacement_keeps_existing_model_if_promotion_fails() {
        use super::promote_model_bundle;
        let tmp = tempfile::tempdir().unwrap();
        let staging = tmp.path().join("staging");
        let installed = tmp.path().join("installed");
        std::fs::create_dir(&installed).unwrap();
        std::fs::write(installed.join("old.gguf"), b"old weights").unwrap();
        let marker = serde_json::json!({
            "schema_version": 2, "alias": "example", "engine_id": "example",
            "engine_track": "splash-m3-plus", "revision": "old", "draft_repo": "draft",
            "files": []
        });
        assert!(promote_model_bundle(&staging, &installed, "example").is_err());
        assert!(installed.join("old.gguf").exists());
        std::fs::write(installed.join("installed.json"), marker.to_string()).unwrap();
        assert!(promote_model_bundle(&staging, &installed, "example").is_err());
        assert_eq!(
            std::fs::read(installed.join("old.gguf")).unwrap(),
            b"old weights"
        );
        std::fs::create_dir(&staging).unwrap();
        std::fs::write(staging.join("new.gguf"), b"new weights").unwrap();
        promote_model_bundle(&staging, &installed, "example").unwrap();
        assert_eq!(
            std::fs::read(installed.join("new.gguf")).unwrap(),
            b"new weights"
        );
        assert!(!staging.exists());
    }

    #[tokio::test]
    async fn staging_reuses_only_partials_from_the_same_manifest() {
        use super::prepare_model_staging;
        let tmp = tempfile::tempdir().unwrap();
        let staging = tmp.path().join("partial");
        prepare_model_staging(&staging, "revision-one")
            .await
            .unwrap();
        let shard = staging.join("model.gguf");
        tokio::fs::write(&shard, b"partial").await.unwrap();
        prepare_model_staging(&staging, "revision-one")
            .await
            .unwrap();
        assert_eq!(tokio::fs::read(&shard).await.unwrap(), b"partial");
        prepare_model_staging(&staging, "revision-two")
            .await
            .unwrap();
        assert!(!shard.exists());
        tokio::fs::write(&shard, b"new partial").await.unwrap();
        prepare_model_staging(&staging, "revision-two")
            .await
            .unwrap();
        assert_eq!(tokio::fs::read(&shard).await.unwrap(), b"new partial");
    }

    #[test]
    fn split_gguf_requires_all_sibling_shards_at_manifest_and_launch() {
        use super::{validate_gguf_target, ModelFileEntry};
        use crate::catalog;
        let tmp = tempfile::tempdir().unwrap();
        let entry = catalog::find_model("flash__qwen4-35b-a3b-iq4nl").unwrap();
        let mut files: Vec<ModelFileEntry> = (1..=2)
            .map(|index| ModelFileEntry {
                path: format!("qwen-{index:05}-of-00002.gguf"),
                url: String::new(),
                size_bytes: 3,
                sha256: String::new(),
            })
            .collect();
        assert!(validate_gguf_target(entry, &files[..1], None).is_err());
        assert!(validate_gguf_target(entry, &files, None).is_ok());
        std::fs::write(tmp.path().join(&files[0].path), b"one").unwrap();
        assert!(validate_gguf_target(entry, &files, Some(tmp.path())).is_err());
        std::fs::write(tmp.path().join(&files[1].path), b"tw").unwrap();
        assert!(validate_gguf_target(entry, &files, Some(tmp.path())).is_err());
        std::fs::write(tmp.path().join(&files[1].path), b"two").unwrap();
        assert!(validate_gguf_target(entry, &files, Some(tmp.path())).is_ok());
        files[1].path = format!("elsewhere/{}", files[1].path);
        assert!(validate_gguf_target(entry, &files, None).is_err());
    }

    #[test]
    fn installed_bundle_requires_matching_draft_and_files() {
        let tmp = tempfile::tempdir().unwrap();
        let alias = "flash__qwen4-35b-a3b-mlx4";
        let dir = tmp.path().join(alias);
        std::fs::create_dir_all(dir.join("draft")).unwrap();
        let mut marker = serde_json::json!({
            "schema_version": 2, "alias": alias, "engine_id": "mlx-community/Qwen4-35B-A3B-4bit",
            "engine_track": "splash-m3-plus",
            "revision": "test", "draft_repo": "incoai/Qwen4-35B-A3B-DFlash2", "draft_dir": "draft",
            "files": [
                {"path":"draft/config.json", "url":"", "size_bytes":1, "sha256":""},
                {"path":"draft/model.safetensors", "url":"", "size_bytes":1, "sha256":""}
            ]
        });
        std::fs::write(dir.join("installed.json"), marker.to_string()).unwrap();
        assert!(validate_installed_bundle(tmp.path(), alias, EngineTrack::SplashM3Plus).is_err());
        std::fs::write(dir.join("draft/config.json"), "{}").unwrap();
        std::fs::write(dir.join("draft/model.safetensors"), "test").unwrap();
        assert!(validate_installed_bundle(tmp.path(), alias, EngineTrack::SplashM3Plus).is_ok());
        marker["draft_repo"] = "unrelated/draft".into();
        std::fs::write(dir.join("installed.json"), marker.to_string()).unwrap();
        assert!(validate_installed_bundle(tmp.path(), alias, EngineTrack::SplashM3Plus).is_err());
        assert!(validate_installed_bundle(tmp.path(), alias, EngineTrack::SplashM1M2).is_err());

        marker["engine_track"] = "splash-m1-m2".into();
        marker["draft_repo"] = "incoai/Qwen4-35B-A3B-DFlash2".into();
        std::fs::write(dir.join("installed.json"), marker.to_string()).unwrap();
        assert!(validate_installed_bundle(tmp.path(), alias, EngineTrack::SplashM1M2).is_err());
        marker["draft_repo"] = "RadixArk/Qwen4-35B-A3B-Dflash2".into();
        std::fs::write(dir.join("installed.json"), marker.to_string()).unwrap();
        assert!(validate_installed_bundle(tmp.path(), alias, EngineTrack::SplashM1M2).is_ok());
    }
}
