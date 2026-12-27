//! Offline release-key and engine-manifest helper.
//!
//! This tool never publishes artifacts and never embeds private key material
//! in the app. `keygen` writes a new PKCS#8 Ed25519 private key with mode 0600;
//! `sign` hashes an already-tested archive and signs the router's typed JSON
//! payload before writing a public manifest.

use std::{
    env,
    fs::{self, File, OpenOptions},
    io::{Read, Write},
    os::unix::fs::{OpenOptionsExt, PermissionsExt},
    path::Path,
};

use anyhow::{ensure, Context, Result};
use ring::{
    digest::{Context as DigestContext, SHA256},
    rand::SystemRandom,
    signature::{Ed25519KeyPair, KeyPair},
};
use serde::{Deserialize, Serialize};

#[derive(Clone, Debug, Deserialize, Serialize)]
struct PackageManifest {
    schema_version: u32,
    engine_family: String,
    version: String,
    source_repository: String,
    source_commit: String,
    python_version: String,
    minimum_macos: String,
    arch: String,
    archive_sha256: String,
}

/// Field order and signature omission match `downloader::RemoteEngineManifest`.
#[derive(Clone, Debug, Deserialize, Serialize)]
struct ManifestPayload {
    #[serde(flatten)]
    package: PackageManifest,
    archive_url: String,
    #[serde(default)]
    archive_size_bytes: Option<u64>,
    #[serde(skip_serializing)]
    #[serde(default)]
    signature_ed25519: String,
}

#[derive(Serialize)]
struct SignedManifest<'a> {
    #[serde(flatten)]
    package: &'a PackageManifest,
    archive_url: &'a str,
    archive_size_bytes: u64,
    signature_ed25519: String,
}

fn usage() -> ! {
    eprintln!(
        "Usage:\n  flash-engine-release keygen <private-key.pk8>\n  flash-engine-release sign <private-key.pk8> <unsigned-manifest.json> <archive.tar.gz> <signed-manifest.json>"
    );
    std::process::exit(2)
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|byte| format!("{byte:02x}")).collect()
}

fn write_new_private_key(path: &Path) -> Result<()> {
    let rng = SystemRandom::new();
    let pkcs8 = Ed25519KeyPair::generate_pkcs8(&rng)
        .map_err(|_| anyhow::anyhow!("generating Ed25519 key failed"))?;
    let mut file = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(path)
        .with_context(|| format!("creating private key {} without overwrite", path.display()))?;
    file.write_all(pkcs8.as_ref())?;
    file.sync_all()?;
    fs::set_permissions(path, fs::Permissions::from_mode(0o600))?;
    let key = Ed25519KeyPair::from_pkcs8(pkcs8.as_ref())
        .map_err(|_| anyhow::anyhow!("generated Ed25519 key could not be parsed"))?;
    println!("public_key_hex={}", hex(key.public_key().as_ref()));
    println!("private_key_path={}", path.display());
    Ok(())
}

fn read_private_key(path: &Path) -> Result<Vec<u8>> {
    let metadata = fs::symlink_metadata(path)
        .with_context(|| format!("reading private-key metadata {}", path.display()))?;
    ensure!(
        metadata.file_type().is_file(),
        "private key must be a regular file"
    );
    ensure!(
        metadata.permissions().mode() & 0o077 == 0,
        "private key permissions must not grant group or other access (run chmod 600)"
    );
    fs::read(path).with_context(|| format!("reading private key {}", path.display()))
}

fn hash_archive(path: &Path) -> Result<(String, u64)> {
    let mut file =
        File::open(path).with_context(|| format!("opening archive {}", path.display()))?;
    let mut context = DigestContext::new(&SHA256);
    let mut buffer = [0_u8; 64 * 1024];
    let mut size = 0_u64;
    loop {
        let count = file.read(&mut buffer)?;
        if count == 0 {
            break;
        }
        context.update(&buffer[..count]);
        size = size
            .checked_add(count as u64)
            .context("archive size overflow")?;
    }
    ensure!(size > 0, "engine archive must not be empty");
    Ok((hex(context.finish().as_ref()), size))
}

fn sign_manifest(
    key_path: &Path,
    input_path: &Path,
    archive_path: &Path,
    output_path: &Path,
) -> Result<()> {
    let mut manifest: ManifestPayload = serde_json::from_slice(
        &fs::read(input_path).with_context(|| format!("reading {}", input_path.display()))?,
    )
    .context("parsing unsigned engine manifest")?;
    ensure!(
        manifest.signature_ed25519.is_empty(),
        "input manifest must not already be signed"
    );
    ensure!(
        manifest.package.schema_version == 1,
        "unsupported engine manifest schema"
    );
    ensure!(
        matches!(
            manifest.package.engine_family.as_str(),
            "splash-m1-m2" | "splash-m3-plus"
        ),
        "unsupported engine family '{}'",
        manifest.package.engine_family
    );
    ensure!(
        manifest.package.arch == "aarch64",
        "Flash engine release must target aarch64"
    );
    ensure!(
        manifest
            .package
            .version
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '-' | '_'))
            && !manifest.package.version.is_empty(),
        "invalid engine release version"
    );
    ensure!(
        manifest.package.source_commit.len() == 40
            && manifest
                .package
                .source_commit
                .bytes()
                .all(|b| b.is_ascii_hexdigit()),
        "source_commit must be a full 40-character hexadecimal Git commit"
    );
    ensure!(
        !manifest.archive_url.trim().is_empty(),
        "archive_url is required"
    );

    let (archive_sha256, archive_size_bytes) = hash_archive(archive_path)?;
    manifest.package.archive_sha256 = archive_sha256;
    manifest.archive_size_bytes = Some(archive_size_bytes);

    let key_bytes = read_private_key(key_path)?;
    let key = Ed25519KeyPair::from_pkcs8(&key_bytes)
        .map_err(|_| anyhow::anyhow!("parsing Ed25519 PKCS#8 key failed"))?;
    let payload =
        serde_json::to_vec(&manifest).context("serializing canonical manifest payload")?;
    let signature = hex(key.sign(&payload).as_ref());
    let output = SignedManifest {
        package: &manifest.package,
        archive_url: &manifest.archive_url,
        archive_size_bytes,
        signature_ed25519: signature,
    };
    let bytes = serde_json::to_vec_pretty(&output)?;
    let mut file = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o644)
        .open(output_path)
        .with_context(|| {
            format!(
                "creating signed manifest {} without overwrite",
                output_path.display()
            )
        })?;
    file.write_all(&bytes)?;
    file.write_all(b"\n")?;
    file.sync_all()?;

    // Parse the emitted form and validate the exact bytes the router will use.
    let emitted: serde_json::Value = serde_json::from_slice(&bytes)?;
    let signature = emitted
        .get("signature_ed25519")
        .and_then(serde_json::Value::as_str)
        .context("signed output is missing its signature")?;
    ring::signature::UnparsedPublicKey::new(&ring::signature::ED25519, key.public_key().as_ref())
        .verify(&payload, &decode_hex(signature)?)
        .map_err(|_| anyhow::anyhow!("self-verification of emitted manifest failed"))?;

    println!("archive_sha256={}", manifest.package.archive_sha256);
    println!("archive_size_bytes={archive_size_bytes}");
    println!("signed_manifest_path={}", output_path.display());
    Ok(())
}

fn decode_hex(value: &str) -> Result<Vec<u8>> {
    ensure!(value.len() == 128, "signature must contain 64 bytes in hex");
    value
        .as_bytes()
        .as_chunks::<2>()
        .0
        .iter()
        .map(|pair| {
            let text = std::str::from_utf8(pair)?;
            u8::from_str_radix(text, 16).context("invalid signature hexadecimal")
        })
        .collect()
}

fn run() -> Result<()> {
    let mut args = env::args_os().skip(1);
    let command = args.next().unwrap_or_default();
    if command == "keygen" {
        let path = args.next().unwrap_or_else(|| usage());
        if args.next().is_some() {
            usage();
        }
        return write_new_private_key(Path::new(&path));
    }
    if command == "sign" {
        let key = args.next().unwrap_or_else(|| usage());
        let input = args.next().unwrap_or_else(|| usage());
        let archive = args.next().unwrap_or_else(|| usage());
        let output = args.next().unwrap_or_else(|| usage());
        if args.next().is_some() {
            usage();
        }
        return sign_manifest(
            Path::new(&key),
            Path::new(&input),
            Path::new(&archive),
            Path::new(&output),
        );
    }
    usage()
}

fn main() {
    if let Err(error) = run() {
        eprintln!("flash-engine-release: {error:#}");
        std::process::exit(1);
    }
}

#[cfg(test)]
mod tests {
    use super::{sign_manifest, write_new_private_key, ManifestPayload};
    use ring::signature::{Ed25519KeyPair, KeyPair, UnparsedPublicKey, ED25519};
    use std::{fs, os::unix::fs::PermissionsExt};

    #[test]
    fn creates_restricted_key_and_signs_archive_facts_the_router_can_verify() {
        let temp = tempfile::tempdir().unwrap();
        let key_path = temp.path().join("release.pk8");
        let input_path = temp.path().join("unsigned.json");
        let archive_path = temp.path().join("engine.tar.gz");
        let output_path = temp.path().join("manifest.json");

        write_new_private_key(&key_path).unwrap();
        assert_eq!(
            fs::metadata(&key_path).unwrap().permissions().mode() & 0o777,
            0o600
        );
        fs::write(&archive_path, b"tested fake engine archive").unwrap();
        fs::write(
            &input_path,
            serde_json::json!({
                "schema_version": 1,
                "engine_family": "splash-m3-plus",
                "version": "1.9.1-flash.1",
                "source_repository": "https://github.com/incoai/splash",
                "source_commit": "4250b8664936b2cfb21d556bea517c9dfe1961a8",
                "python_version": "3.13.15",
                "minimum_macos": "26.4",
                "arch": "aarch64",
                "archive_sha256": "",
                "archive_url": "engines/splash-m3-plus-1.9.1-flash.1.tar.gz"
            })
            .to_string(),
        )
        .unwrap();

        sign_manifest(&key_path, &input_path, &archive_path, &output_path).unwrap();
        let output: serde_json::Value =
            serde_json::from_slice(&fs::read(&output_path).unwrap()).unwrap();
        let signature = output["signature_ed25519"].as_str().unwrap();
        let manifest: ManifestPayload = serde_json::from_value(output.clone()).unwrap();
        assert_eq!(
            manifest.archive_size_bytes,
            Some(b"tested fake engine archive".len() as u64)
        );
        assert_eq!(manifest.package.archive_sha256.len(), 64);
        let payload = serde_json::to_vec(&manifest).unwrap();
        let key = Ed25519KeyPair::from_pkcs8(&fs::read(&key_path).unwrap()).unwrap();
        let signature = signature
            .as_bytes()
            .as_chunks::<2>()
            .0
            .iter()
            .map(|pair| u8::from_str_radix(std::str::from_utf8(pair).unwrap(), 16).unwrap())
            .collect::<Vec<_>>();
        UnparsedPublicKey::new(&ED25519, key.public_key().as_ref())
            .verify(&payload, &signature)
            .unwrap();
        assert!(sign_manifest(&key_path, &input_path, &archive_path, &output_path).is_err());
    }
}
