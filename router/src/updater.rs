//! Independent engine/runtime package verification, staging, atomic activation,
//! and rollback manager (Phase 3 / Phase 6).
//!
//! Never mutates an in-use runtime directory and refuses activation or rollback
//! while Splash is running.

use std::{
    fs::{self, File},
    io::Read,
    os::unix::fs::symlink,
    path::{Path, PathBuf},
    process::{Command, Stdio},
    thread,
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

use anyhow::{Context, Result};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

use crate::hardware::{parse_macos_version, EngineTrack, HostHardware};

const REQUIRED_RUNTIME_FILES: &[&str] =
    &["release.json", "python/bin/python3", "install/launcher.py"];

#[derive(Clone, Debug, Deserialize, Serialize)]
pub struct PackageManifest {
    pub schema_version: u32,
    pub engine_family: String,
    pub version: String,
    pub source_repository: String,
    pub source_commit: String,
    pub python_version: String,
    pub minimum_macos: String,
    pub arch: String,
    pub archive_sha256: String,
}

#[derive(Clone, Debug, Serialize)]
pub struct PackageInventory {
    pub root: String,
    pub track: Option<EngineTrack>,
    pub active_version: Option<String>,
    pub previous_version: Option<String>,
    pub installed_versions: Vec<String>,
    /// Version shipped with the app, independent from installed updates.
    pub bundled_version: Option<String>,
}

/// Verify that a package manifest is compatible with the detected host hardware.
pub fn verify_manifest_compatibility(
    manifest: &PackageManifest,
    host: &HostHardware,
) -> Result<()> {
    anyhow::ensure!(
        manifest.schema_version == 1,
        "unsupported engine manifest schema version {}",
        manifest.schema_version
    );
    anyhow::ensure!(
        !manifest.version.is_empty()
            && manifest
                .version
                .chars()
                .all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '-' | '_')),
        "invalid package version '{}'",
        manifest.version
    );
    anyhow::ensure!(
        manifest.arch == host.arch,
        "package arch '{}' does not match host arch '{}'",
        manifest.arch,
        host.arch
    );
    let track = host
        .track
        .ok_or_else(|| anyhow::anyhow!("host has no supported Splash engine track"))?;
    anyhow::ensure!(
        manifest.engine_family == track.as_str(),
        "package family '{}' does not match host track '{}'",
        manifest.engine_family,
        track.as_str()
    );
    let min_os = parse_macos_version(&manifest.minimum_macos)
        .ok_or_else(|| anyhow::anyhow!("invalid minimum_macos '{}'", manifest.minimum_macos))?;
    let host_os = parse_macos_version(&host.macos_version)
        .ok_or_else(|| anyhow::anyhow!("invalid host macOS version '{}'", host.macos_version))?;
    anyhow::ensure!(
        host_os >= min_os,
        "host macOS {} is below package minimum {}",
        host.macos_version,
        manifest.minimum_macos
    );
    Ok(())
}

/// Compute lowercase hex SHA-256 of a file on disk.
pub fn sha256_file(path: &Path) -> Result<String> {
    let mut file = std::fs::File::open(path)
        .with_context(|| format!("opening artifact {}", path.display()))?;
    let mut hasher = Sha256::new();
    let mut buf = [0_u8; 64 * 1024];
    loop {
        let n = file.read(&mut buf)?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    let digest = hasher.finalize();
    Ok(digest.iter().map(|b| format!("{b:02x}")).collect())
}

/// Verify a detached Ed25519 signature where key and signature are lowercase
/// or uppercase hexadecimal. Release manifests use a canonical JSON payload
/// produced from their typed fields (the signature field is excluded).
pub fn verify_ed25519_hex(public_key_hex: &str, signature_hex: &str, message: &[u8]) -> Result<()> {
    fn decode_hex(value: &str, expected_bytes: usize, label: &str) -> Result<Vec<u8>> {
        anyhow::ensure!(
            value.len() == expected_bytes * 2,
            "{label} must contain exactly {expected_bytes} bytes in hex"
        );
        let mut output = Vec::with_capacity(expected_bytes);
        for pair in value.as_bytes().as_chunks::<2>().0 {
            let pair = std::str::from_utf8(pair).context("hexadecimal value is not UTF-8")?;
            output.push(u8::from_str_radix(pair, 16).context("invalid hexadecimal value")?);
        }
        Ok(output)
    }

    let public_key = decode_hex(public_key_hex, 32, "Ed25519 public key")?;
    let signature = decode_hex(signature_hex, 64, "Ed25519 signature")?;
    ring::signature::UnparsedPublicKey::new(&ring::signature::ED25519, public_key)
        .verify(message, &signature)
        .map_err(|_| anyhow::anyhow!("engine release manifest signature is invalid"))
}

/// Verify an already-extracted staging directory contains required runtime files.
pub fn verify_staged_runtime(dir: &Path) -> Result<()> {
    for rel in REQUIRED_RUNTIME_FILES {
        let target = dir.join(rel);
        anyhow::ensure!(
            target.is_file(),
            "staged runtime missing required file '{rel}'"
        );
    }
    Ok(())
}

/// Verify the exact extracted Splash package before it can be activated.
/// Probes run offline, with user-site packages disabled, and are time-bounded.
pub fn verify_engine_runtime_package(dir: &Path, manifest: &PackageManifest) -> Result<()> {
    verify_staged_runtime(dir)?;
    let release: serde_json::Value = serde_json::from_slice(
        &fs::read(dir.join("release.json")).context("reading staged Splash release.json")?,
    )
    .context("parsing staged Splash release.json")?;
    let release_version = release
        .get("version")
        .and_then(serde_json::Value::as_str)
        .context("staged Splash release.json has no version")?;
    let release_commit = release
        .get("commit")
        .and_then(serde_json::Value::as_str)
        .context("staged Splash release.json has no full commit")?;
    anyhow::ensure!(
        release_version == manifest.version,
        "Splash release version '{}' does not match signed manifest '{}'",
        release_version,
        manifest.version
    );
    anyhow::ensure!(
        release_commit.eq_ignore_ascii_case(&manifest.source_commit),
        "Splash release commit does not match the signed manifest"
    );
    anyhow::ensure!(
        release.get("clean").and_then(serde_json::Value::as_bool) == Some(true),
        "staged Splash release was not built from a clean source tree"
    );

    let python = dir.join("python/bin/python3");
    let smoke_dir = unique_probe_dir("engine-smoke");
    fs::create_dir(&smoke_dir)
        .with_context(|| format!("creating offline smoke directory {}", smoke_dir.display()))?;
    let result = (|| -> Result<()> {
        let python_version =
            run_offline_version_probe(&python, &["-V"], &smoke_dir, "Python version")?;
        let expected_python = format!("Python {}", manifest.python_version);
        anyhow::ensure!(
            python_version.trim() == expected_python,
            "staged runtime reports '{}', signed manifest expects '{}'",
            python_version.trim(),
            expected_python
        );
        let launcher_version = run_offline_version_probe(
            &python,
            &["-s", "-B", "install/launcher.py", "--version"],
            dir,
            "Splash version",
        )?;
        anyhow::ensure!(
            launcher_version.contains(release_version),
            "Splash launcher output does not match release version '{}': {}",
            release_version,
            launcher_version.trim()
        );
        Ok(())
    })();
    let _ = fs::remove_dir_all(&smoke_dir);
    result
}

fn run_offline_version_probe(
    executable: &Path,
    args: &[&str],
    current_dir: &Path,
    label: &str,
) -> Result<String> {
    let output_dir = unique_probe_dir(&format!("probe-{}", label.replace(' ', "-")));
    fs::create_dir(&output_dir).with_context(|| format!("creating {label} output directory"))?;
    let stdout_path = output_dir.join("stdout");
    let stderr_path = output_dir.join("stderr");
    let stdout = File::create(&stdout_path)?;
    let stderr = File::create(&stderr_path)?;
    let home = output_dir.join("home");
    fs::create_dir(&home)?;
    let mut child = Command::new(executable)
        .args(args)
        .current_dir(current_dir)
        .env_clear()
        .env("PATH", "/usr/bin:/bin")
        .env("HOME", &home)
        .env("XDG_CACHE_HOME", output_dir.join("cache"))
        .env("HF_HOME", output_dir.join("huggingface"))
        .env("SPLASH_DATA_DIR", output_dir.join("splash-data"))
        .env("HF_HUB_OFFLINE", "1")
        .env("TRANSFORMERS_OFFLINE", "1")
        .env("PYTHONNOUSERSITE", "1")
        .env("PYTHONDONTWRITEBYTECODE", "1")
        .stdout(Stdio::from(stdout))
        .stderr(Stdio::from(stderr))
        .spawn()
        .with_context(|| format!("starting staged {label} probe"))?;
    let deadline = Instant::now() + Duration::from_secs(30);
    let status = loop {
        if let Some(status) = child.try_wait()? {
            break status;
        }
        if Instant::now() >= deadline {
            let _ = child.kill();
            let _ = child.wait();
            let _ = fs::remove_dir_all(&output_dir);
            anyhow::bail!("staged {label} probe exceeded 30 seconds");
        }
        thread::sleep(Duration::from_millis(50));
    };
    let mut output = String::new();
    for path in [&stdout_path, &stderr_path] {
        let file = File::open(path)?;
        let mut remaining = String::new();
        file.take(64 * 1024).read_to_string(&mut remaining)?;
        output.push_str(&remaining);
    }
    let _ = fs::remove_dir_all(&output_dir);
    anyhow::ensure!(
        status.success(),
        "staged {label} probe failed: {}",
        output.trim()
    );
    Ok(output)
}

fn unique_probe_dir(label: &str) -> PathBuf {
    let nonce = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos();
    std::env::temp_dir().join(format!(
        "aether-flash-{label}-{}-{nonce}",
        std::process::id()
    ))
}

/// Manages `<root>/releases/<version>`, `<root>/active`, and `<root>/previous`.
#[derive(Clone)]
pub struct PackageStore {
    root: PathBuf,
}

impl PackageStore {
    pub fn new(root: PathBuf) -> Self {
        Self { root }
    }

    pub fn releases_dir(&self) -> PathBuf {
        self.root.join("releases")
    }

    pub fn active_link(&self) -> PathBuf {
        self.root.join("active")
    }

    pub fn previous_link(&self) -> PathBuf {
        self.root.join("previous")
    }

    fn read_version_link(link: &Path) -> Option<String> {
        let target = std::fs::read_link(link).ok()?;
        target.file_name()?.to_str().map(ToOwned::to_owned)
    }

    pub fn inventory(&self, track: Option<EngineTrack>) -> PackageInventory {
        let mut installed = Vec::new();
        if let Ok(entries) = std::fs::read_dir(self.releases_dir()) {
            for entry in entries.flatten() {
                if entry.path().is_dir() {
                    if let Some(name) = entry.file_name().to_str() {
                        installed.push(name.to_owned());
                    }
                }
            }
        }
        installed.sort();
        PackageInventory {
            root: self.root.display().to_string(),
            track,
            active_version: Self::read_version_link(&self.active_link()),
            previous_version: Self::read_version_link(&self.previous_link()),
            installed_versions: installed,
            bundled_version: None,
        }
    }

    /// Verify archive hash + manifest compatibility + staged directory layout,
    /// then promote atomically into `releases/<version>`.
    pub fn install_staged(
        &self,
        archive_path: &Path,
        staged_dir: &Path,
        manifest: &PackageManifest,
        host: &HostHardware,
    ) -> Result<PathBuf> {
        verify_manifest_compatibility(manifest, host)?;
        let actual_hash = sha256_file(archive_path)?;
        anyhow::ensure!(
            actual_hash.eq_ignore_ascii_case(manifest.archive_sha256.trim()),
            "archive SHA-256 mismatch: expected {}, got {actual_hash}",
            manifest.archive_sha256
        );
        verify_staged_runtime(staged_dir)?;
        let releases = self.releases_dir();
        std::fs::create_dir_all(&releases)?;
        let dest = releases.join(&manifest.version);
        anyhow::ensure!(
            !dest.exists(),
            "immutable engine release '{}' already exists",
            manifest.version
        );
        std::fs::rename(staged_dir, &dest)
            .with_context(|| format!("promoting staged runtime to {}", dest.display()))?;
        Ok(dest)
    }

    fn swap_symlink(link: &Path, target: &Path) -> Result<()> {
        let tmp = link.with_extension("next");
        if tmp.exists() || tmp.symlink_metadata().is_ok() {
            let _ = std::fs::remove_file(&tmp);
        }
        symlink(target, &tmp)?;
        std::fs::rename(&tmp, link)?;
        Ok(())
    }

    /// Atomically activate an installed release when the engine is stopped.
    pub fn activate(&self, version: &str, engine_running: bool) -> Result<()> {
        anyhow::ensure!(
            !engine_running,
            "stop the active Splash engine before switching engine versions"
        );
        let target = self.releases_dir().join(version);
        verify_staged_runtime(&target)?;
        if let Ok(current) = std::fs::read_link(self.active_link()) {
            if current != target {
                Self::swap_symlink(&self.previous_link(), &current)?;
            }
        }
        Self::swap_symlink(&self.active_link(), &target)?;
        Ok(())
    }

    /// Atomically roll back to the previous working release when the engine is stopped.
    pub fn rollback(&self, engine_running: bool) -> Result<String> {
        anyhow::ensure!(
            !engine_running,
            "stop the active Splash engine before rolling back"
        );
        let prev = std::fs::read_link(self.previous_link())
            .context("no previous engine version available for rollback")?;
        verify_staged_runtime(&prev)?;
        let current = std::fs::read_link(self.active_link()).ok();
        Self::swap_symlink(&self.active_link(), &prev)?;
        if let Some(cur) = current {
            if cur != prev {
                Self::swap_symlink(&self.previous_link(), &cur)?;
            }
        }
        prev.file_name()
            .and_then(|s| s.to_str())
            .map(ToOwned::to_owned)
            .context("invalid rollback target")
    }
}

#[cfg(test)]
mod tests {
    use super::{sha256_file, verify_ed25519_hex, PackageManifest, PackageStore};
    use crate::hardware::evaluate_host;
    use std::path::Path;

    fn make_staged(dir: &Path, version: &str) {
        std::fs::create_dir_all(dir.join("python/bin")).unwrap();
        std::fs::create_dir_all(dir.join("install")).unwrap();
        std::fs::write(
            dir.join("release.json"),
            format!(r#"{{"version":"{version}"}}"#),
        )
        .unwrap();
        std::fs::write(dir.join("python/bin/python3"), "#!/bin/sh\n").unwrap();
        std::fs::write(dir.join("install/launcher.py"), "# fake\n").unwrap();
    }

    #[test]
    fn verifies_only_valid_ed25519_release_signatures() {
        use ring::signature::{Ed25519KeyPair, KeyPair};

        let seed = [0x5a; 32];
        let pair = Ed25519KeyPair::from_seed_unchecked(&seed).unwrap();
        let message = br#"{"schema_version":1,"version":"1.2.3"}"#;
        let signature = pair.sign(message);
        let to_hex = |bytes: &[u8]| bytes.iter().map(|b| format!("{b:02x}")).collect::<String>();
        let public_key = to_hex(pair.public_key().as_ref());
        let signature_hex = to_hex(signature.as_ref());

        verify_ed25519_hex(&public_key, &signature_hex, message).unwrap();
        assert!(verify_ed25519_hex(&public_key, &signature_hex, b"tampered").is_err());
        assert!(verify_ed25519_hex(&public_key, "00", message).is_err());
    }

    #[test]
    fn verifies_hash_stages_activates_and_rolls_back_safely() {
        let tmp = tempfile::tempdir().unwrap();
        let store = PackageStore::new(tmp.path().join("engines"));
        let host = evaluate_host(
            "aarch64",
            "Apple M3 Ultra",
            96 * 1024 * 1024 * 1024,
            "26.4.1",
        );

        let archive1 = tmp.path().join("splash-1.9.0.tar.gz");
        std::fs::write(&archive1, b"archive-v1").unwrap();
        let hash1 = sha256_file(&archive1).unwrap();
        let staged1 = tmp.path().join("stage1");
        make_staged(&staged1, "1.9.0");

        let mut m1 = PackageManifest {
            schema_version: 1,
            engine_family: "splash-m3-plus".into(),
            version: "1.9.0".into(),
            source_repository: "https://github.com/incoai/splash".into(),
            source_commit: "f3e5792cbc15d0faeea8236c0e62cb3caba0f9d4".into(),
            python_version: "3.13.15".into(),
            minimum_macos: "26.4".into(),
            arch: "aarch64".into(),
            archive_sha256: "0000".into(),
        };
        // Bad hash rejected without creating release.
        assert!(store
            .install_staged(&archive1, &staged1, &m1, &host)
            .is_err());

        // Good hash installs and activates.
        m1.archive_sha256 = hash1;
        store
            .install_staged(&archive1, &staged1, &m1, &host)
            .unwrap();
        store.activate("1.9.0", false).unwrap();
        assert_eq!(
            store.inventory(host.track).active_version.as_deref(),
            Some("1.9.0")
        );

        // Install v2, refuse activation while running, activate when stopped, then roll back.
        let archive2 = tmp.path().join("splash-1.9.1.tar.gz");
        std::fs::write(&archive2, b"archive-v2").unwrap();
        let staged2 = tmp.path().join("stage2");
        make_staged(&staged2, "1.9.1");
        let m2 = PackageManifest {
            version: "1.9.1".into(),
            archive_sha256: sha256_file(&archive2).unwrap(),
            ..m1
        };
        store
            .install_staged(&archive2, &staged2, &m2, &host)
            .unwrap();
        assert!(store.activate("1.9.1", true).is_err());
        store.activate("1.9.1", false).unwrap();
        assert_eq!(
            store.inventory(host.track).active_version.as_deref(),
            Some("1.9.1")
        );
        assert_eq!(
            store.inventory(host.track).previous_version.as_deref(),
            Some("1.9.0")
        );

        assert!(store.rollback(true).is_err());
        let restored = store.rollback(false).unwrap();
        assert_eq!(restored, "1.9.0");
        assert_eq!(
            store.inventory(host.track).active_version.as_deref(),
            Some("1.9.0")
        );
    }
}
