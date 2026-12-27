//! Apple Silicon chip-family and macOS floor detection for Splash track selection.
//!
//! Fails closed on unsupported CPUs or macOS versions below Splash's documented
//! floor (26.4) instead of silently falling back to the wrong engine track.

use std::process::Command;

use serde::Serialize;

/// Minimum macOS version documented by both Splash tracks (`ENGINES.md`).
pub const MINIMUM_MACOS: (u32, u32, u32) = (26, 4, 0);

/// Pinned Splash engine distribution track.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "kebab-case")]
pub enum EngineTrack {
    /// M1 / M2 unofficial port (`paperniuk/splash`).
    SplashM1M2,
    /// M3 and newer official Splash (`incoai/splash`).
    SplashM3Plus,
}

impl EngineTrack {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::SplashM1M2 => "splash-m1-m2",
            Self::SplashM3Plus => "splash-m3-plus",
        }
    }
}

/// Detected host capabilities and Splash track eligibility.
#[derive(Clone, Debug, Serialize)]
pub struct HostHardware {
    pub arch: String,
    pub chip_brand: String,
    pub chip_generation: Option<u32>,
    pub total_memory_bytes: u64,
    pub total_memory_gb: u32,
    pub macos_version: String,
    pub track: Option<EngineTrack>,
    pub supported: bool,
    pub unsupported_reason: Option<String>,
}

/// Parse a macOS version string such as `"26.4.1"` or `"27.0"` into `(major, minor, patch)`.
pub fn parse_macos_version(raw: &str) -> Option<(u32, u32, u32)> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    let mut parts = trimmed.split('.');
    let major = parts.next()?.parse::<u32>().ok()?;
    let minor = parts.next().unwrap_or("0").parse::<u32>().ok()?;
    let patch = parts.next().unwrap_or("0").parse::<u32>().ok()?;
    if parts.next().is_some() {
        return None;
    }
    Some((major, minor, patch))
}

/// Extract the Apple Silicon M-series generation number from `machdep.cpu.brand_string`.
///
/// Examples: `"Apple M1"` -> `Some(1)`, `"Apple M2 Max"` -> `Some(2)`,
/// `"Apple M3 Ultra"` -> `Some(3)`, `"Intel(R) Core(TM)..."` -> `None`.
pub fn parse_apple_silicon_generation(brand: &str) -> Option<u32> {
    let tokens: Vec<&str> = brand.split_whitespace().collect();
    for pair in tokens.windows(2) {
        if pair[0].eq_ignore_ascii_case("Apple") {
            if let Some(rest) = pair[1]
                .strip_prefix('M')
                .or_else(|| pair[1].strip_prefix('m'))
            {
                let digits: String = rest.chars().take_while(|c| c.is_ascii_digit()).collect();
                if !digits.is_empty() {
                    if let Ok(gen) = digits.parse::<u32>() {
                        if gen >= 1 {
                            return Some(gen);
                        }
                    }
                }
            }
        }
    }
    None
}

/// Classify a host from raw platform metadata without running external commands.
pub fn evaluate_host(
    arch: &str,
    chip_brand: &str,
    total_memory_bytes: u64,
    macos_version: &str,
) -> HostHardware {
    let total_memory_gb = u32::try_from(total_memory_bytes / (1024 * 1024 * 1024)).unwrap_or(0);
    let chip_generation = parse_apple_silicon_generation(chip_brand);
    let parsed_os = parse_macos_version(macos_version);

    let (track, unsupported_reason) = if arch != "aarch64" {
        (
            None,
            Some(format!(
                "Aether Flash requires Apple Silicon (aarch64); detected architecture '{arch}'"
            )),
        )
    } else {
        match chip_generation {
            None => (
                None,
                Some(format!(
                    "Unrecognized Apple Silicon chip '{chip_brand}'; refusing to guess a Splash track"
                )),
            ),
            Some(gen) => {
                let track = if gen <= 2 {
                    EngineTrack::SplashM1M2
                } else {
                    EngineTrack::SplashM3Plus
                };
                match parsed_os {
                    None => (
                        Some(track),
                        Some(format!(
                            "Could not parse macOS version '{macos_version}'; Splash requires macOS {}.{} or later",
                            MINIMUM_MACOS.0, MINIMUM_MACOS.1
                        )),
                    ),
                    Some(ver) if ver < MINIMUM_MACOS => (
                        Some(track),
                        Some(format!(
                            "macOS {macos_version} is below Splash's documented minimum of macOS {}.{}",
                            MINIMUM_MACOS.0, MINIMUM_MACOS.1
                        )),
                    ),
                    Some(_) => (Some(track), None),
                }
            }
        }
    };

    HostHardware {
        arch: arch.to_owned(),
        chip_brand: chip_brand.trim().to_owned(),
        chip_generation,
        total_memory_bytes,
        total_memory_gb,
        macos_version: macos_version.trim().to_owned(),
        track,
        supported: track.is_some() && unsupported_reason.is_none(),
        unsupported_reason,
    }
}

/// Probe the local macOS host using `sysctl` and `sw_vers`.
pub fn detect_host() -> HostHardware {
    let arch = std::env::consts::ARCH;
    let chip_brand = run_stdout("sysctl", &["-n", "machdep.cpu.brand_string"])
        .unwrap_or_else(|| "unknown".into());
    let total_memory_bytes = run_stdout("sysctl", &["-n", "hw.memsize"])
        .and_then(|raw| raw.trim().parse::<u64>().ok())
        .unwrap_or(0);
    let macos_version =
        run_stdout("sw_vers", &["-productVersion"]).unwrap_or_else(|| "unknown".into());
    evaluate_host(arch, &chip_brand, total_memory_bytes, &macos_version)
}

fn run_stdout(program: &str, args: &[&str]) -> Option<String> {
    let output = Command::new(program).args(args).output().ok()?;
    if !output.status.success() {
        return None;
    }
    String::from_utf8(output.stdout)
        .ok()
        .map(|s| s.trim().to_owned())
}

#[cfg(test)]
mod tests {
    use super::{evaluate_host, parse_apple_silicon_generation, parse_macos_version, EngineTrack};

    #[test]
    fn classifies_m1_m2_and_m3_plus_tracks() {
        assert_eq!(parse_apple_silicon_generation("Apple M1"), Some(1));
        assert_eq!(parse_apple_silicon_generation("Apple M2 Max"), Some(2));
        assert_eq!(parse_apple_silicon_generation("Apple M3 Ultra"), Some(3));
        assert_eq!(parse_apple_silicon_generation("Apple M4 Pro"), Some(4));
        assert_eq!(parse_apple_silicon_generation("Intel(R) Core(TM) i9"), None);

        let m1 = evaluate_host("aarch64", "Apple M1", 16 * 1024 * 1024 * 1024, "27.0.1");
        assert!(m1.supported);
        assert_eq!(m1.track, Some(EngineTrack::SplashM1M2));
        assert_eq!(m1.total_memory_gb, 16);

        let m3 = evaluate_host(
            "aarch64",
            "Apple M3 Ultra",
            96 * 1024 * 1024 * 1024,
            "26.4.1",
        );
        assert!(m3.supported);
        assert_eq!(m3.track, Some(EngineTrack::SplashM3Plus));
        assert_eq!(m3.total_memory_gb, 96);
    }

    #[test]
    fn fails_closed_on_old_macos_or_non_apple_silicon() {
        assert_eq!(parse_macos_version("26.4.1"), Some((26, 4, 1)));
        assert_eq!(parse_macos_version("26.4"), Some((26, 4, 0)));
        assert_eq!(parse_macos_version("invalid"), None);

        let old_os = evaluate_host("aarch64", "Apple M3", 32 * 1024 * 1024 * 1024, "15.3.1");
        assert!(!old_os.supported);
        assert_eq!(old_os.track, Some(EngineTrack::SplashM3Plus));
        assert!(old_os
            .unsupported_reason
            .as_deref()
            .unwrap()
            .contains("26.4"));

        let intel = evaluate_host("x86_64", "Intel Core i9", 32 * 1024 * 1024 * 1024, "26.4.1");
        assert!(!intel.supported);
        assert_eq!(intel.track, None);
    }
}
