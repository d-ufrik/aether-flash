//! Per-track candidate model allowlist and conservative context/memory planner.
//!
//! Entries transcribe `docs/MODEL_ALLOWLIST.md`. `validated` remains `false`
//! until real-device model load and inference checks pass on each track.

use serde::{Deserialize, Serialize};

use crate::hardware::{EngineTrack, HostHardware};

const GIB: u64 = 1024 * 1024 * 1024;
const MIB: u64 = 1024 * 1024;

/// Supported checkpoint format family in Flash's allowlist.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum ModelFormat {
    Gguf,
    Mlx,
}

/// One allowlisted candidate model entry.
#[derive(Clone, Copy, Debug, Serialize)]
pub struct CatalogEntry {
    pub alias: &'static str,
    pub engine_id: &'static str,
    pub family: &'static str,
    pub format: ModelFormat,
    pub supports_m1_m2: bool,
    pub supports_m3_plus: bool,
    pub minimum_memory_gb: u32,
    pub recommended_memory_gb: u32,
    pub estimated_weights_gb: u32,
    pub max_native_context: u32,
    pub max_extended_context: Option<u32>,
    pub supports_vision: bool,
    pub draft_repo: &'static str,
    #[serde(skip)]
    pub m1_m2_draft_repo: Option<&'static str>,
    pub validated: bool,
    pub short_description: &'static str,
    pub perks: &'static [&'static str],
    pub model_card_url: &'static str,
    pub notes: &'static str,
}

impl CatalogEntry {
    /// Return the draft repository named by the exact packaged Splash track.
    /// M1/M2's Qwen4 fork retains RadixArk's draft; official M3+ uses Inco's
    /// accepted fine-tune. Other catalog families use the same draft on both.
    pub fn draft_repo_for_track(&self, track: EngineTrack) -> &'static str {
        if track == EngineTrack::SplashM1M2 {
            self.m1_m2_draft_repo.unwrap_or(self.draft_repo)
        } else {
            self.draft_repo
        }
    }

    pub fn supports_track(&self, track: EngineTrack) -> bool {
        match track {
            EngineTrack::SplashM1M2 => self.supports_m1_m2,
            EngineTrack::SplashM3Plus => self.supports_m3_plus,
        }
    }

    pub fn hard_max_context(&self) -> u32 {
        self.max_extended_context.unwrap_or(self.max_native_context)
    }

    /// Track-specific minimum unified memory floors.
    ///
    /// - `flash__qwen4-35b-a3b-ora-26bpw` stays 16 GB on both tracks.
    /// - `flash__qwen4-35b-a3b-ora-35bpw` stays 24 GB on both tracks.
    /// - `flash__inkling-2-mini-iq2xxs` and `flash__qwen3.6-35b-a3b-q2kxl` stay
    ///   16 GB on both tracks.
    /// - `Muse-Glimmer-1.5-30B` is 32 GB on M1/M2 and 36 GB on M3+.
    /// - Legacy larger Qwen4 variants remain 36 GB on M1/M2 (32 GB for IQ4_XS).
    pub fn minimum_for_track(&self, track: EngineTrack) -> u32 {
        match (track, self.family, self.alias) {
            (EngineTrack::SplashM1M2, "Muse-Glimmer-1.5-30B", _) => 32,
            (
                EngineTrack::SplashM1M2,
                "Qwen4-35B-A3B",
                "flash__qwen4-35b-a3b-ora-26bpw"
                | "flash__qwen4-35b-a3b-ora-35bpw"
                | "flash__qwen4-35b-a3b-iq4xs",
            ) => self.minimum_memory_gb,
            (EngineTrack::SplashM1M2, "Qwen4-35B-A3B", _) => self.minimum_memory_gb.max(36),
            _ => self.minimum_memory_gb,
        }
    }
}

/// Candidate allowlist matching `docs/MODEL_ALLOWLIST.md`.
pub const CATALOG: &[CatalogEntry] = &[
    CatalogEntry {
        alias: "flash__qwen4-35b-a3b-ora-35bpw",
        engine_id: "oracomputing/Qwen4-35B-A3B-Ora-GGUF:3.5bpw",
        family: "Qwen4-35B-A3B",
        format: ModelFormat::Gguf,
        supports_m1_m2: true,
        supports_m3_plus: true,
        minimum_memory_gb: 24,
        recommended_memory_gb: 24,
        estimated_weights_gb: 16,
        max_native_context: 262_144,
        max_extended_context: Some(1_048_576),
        supports_vision: false,
        draft_repo: "incoai/Qwen4-35B-A3B-DFlash2",
        m1_m2_draft_repo: Some("RadixArk/Qwen4-35B-A3B-Dflash2"),
        validated: false,
        short_description: "Default Qwen4 35B MoE quantized with Ora 3.5bpw for 24 GB+ Macs.",
        perks: &[
            "99.7% BF16 coding & reasoning accuracy",
            "15.5 GB active RAM (fits 24 GB+ Macs)",
            "DFlash2 speculative decoding",
        ],
        model_card_url: "https://huggingface.co/oracomputing/Qwen4-35B-A3B-Ora-GGUF",
        notes: "Ora 3.5bpw GGUF (15.49 GB active weights + 11.52 GB SSD-resident n-gram table; 27.0 GB disk). Default Qwen4 for 24 GB+ Macs.",
    },
    CatalogEntry {
        alias: "flash__qwen4-35b-a3b-ora-26bpw",
        engine_id: "oracomputing/Qwen4-35B-A3B-Ora-GGUF:2.6bpw",
        family: "Qwen4-35B-A3B",
        format: ModelFormat::Gguf,
        supports_m1_m2: true,
        supports_m3_plus: true,
        minimum_memory_gb: 16,
        recommended_memory_gb: 16,
        estimated_weights_gb: 12,
        max_native_context: 262_144,
        max_extended_context: Some(1_048_576),
        supports_vision: false,
        draft_repo: "incoai/Qwen4-35B-A3B-DFlash2",
        m1_m2_draft_repo: Some("RadixArk/Qwen4-35B-A3B-Dflash2"),
        validated: false,
        short_description: "Default Qwen4 35B MoE quantized with Ora 2.6bpw for 16 GB Macs.",
        perks: &[
            "97.9% BF16 accuracy",
            "11.9 GB active RAM (fits 16 GB Macs)",
            "DFlash2 speculative decoding",
        ],
        model_card_url: "https://huggingface.co/oracomputing/Qwen4-35B-A3B-Ora-GGUF",
        notes: "Ora 2.6bpw GGUF (11.87 GB active weights + 11.52 GB SSD-resident n-gram table; 23.4 GB disk). Proven 53-59 tok/s on M4 16 GB and 25-35 tok/s on M1 16 GB at 80K context.",
    },
    CatalogEntry {
        alias: "flash__qwen4-35b-a3b-iq4nl",
        engine_id: "unsloth/Qwen4-35B-A3B-GGUF:UD-IQ4_NL",
        family: "Qwen4-35B-A3B",
        format: ModelFormat::Gguf,
        supports_m1_m2: true,
        supports_m3_plus: true,
        minimum_memory_gb: 36,
        recommended_memory_gb: 36,
        estimated_weights_gb: 32,
        max_native_context: 262_144,
        max_extended_context: Some(1_048_576),
        supports_vision: false,
        draft_repo: "incoai/Qwen4-35B-A3B-DFlash2",
        m1_m2_draft_repo: Some("RadixArk/Qwen4-35B-A3B-Dflash2"),
        validated: false,
        short_description: "Unsloth 4-bit Qwen4 35B MoE alternative for 36 GB+ Macs.",
        perks: &[
            "Full 4-bit coding & reasoning fidelity",
            "256K native context (1M extended)",
            "DFlash2 speculative decoding",
        ],
        model_card_url: "https://huggingface.co/unsloth/Qwen4-35B-A3B-GGUF",
        notes: "Sharded GGUF. Text inference tested on 64 GB M2 Max; vision and other hardware remain unvalidated.",
    },
    CatalogEntry {
        alias: "flash__qwen4-35b-a3b-q4km",
        engine_id: "unsloth/Qwen4-35B-A3B-GGUF:UD-Q4_K_M",
        family: "Qwen4-35B-A3B",
        format: ModelFormat::Gguf,
        supports_m1_m2: true,
        supports_m3_plus: true,
        minimum_memory_gb: 24,
        recommended_memory_gb: 36,
        estimated_weights_gb: 22,
        max_native_context: 262_144,
        max_extended_context: Some(1_048_576),
        supports_vision: true,
        draft_repo: "incoai/Qwen4-35B-A3B-DFlash2",
        m1_m2_draft_repo: Some("RadixArk/Qwen4-35B-A3B-Dflash2"),
        validated: false,
        short_description: "Legacy 4-bit Qwen4 35B MoE GGUF with vision support.",
        perks: &[
            "4-bit GGUF with vision",
            "256K native context",
            "DFlash2 speculative decoding",
        ],
        model_card_url: "https://huggingface.co/unsloth/Qwen4-35B-A3B-GGUF",
        notes: "MoE with vision; M1/M2 fork uses SSD-resident embeddings to lower resident RAM.",
    },
    CatalogEntry {
        alias: "flash__qwen4-35b-a3b-mlx4",
        engine_id: "mlx-community/Qwen4-35B-A3B-4bit",
        family: "Qwen4-35B-A3B",
        format: ModelFormat::Mlx,
        supports_m1_m2: true,
        supports_m3_plus: true,
        minimum_memory_gb: 24,
        recommended_memory_gb: 36,
        estimated_weights_gb: 21,
        max_native_context: 262_144,
        max_extended_context: Some(1_048_576),
        supports_vision: true,
        draft_repo: "incoai/Qwen4-35B-A3B-DFlash2",
        m1_m2_draft_repo: Some("RadixArk/Qwen4-35B-A3B-Dflash2"),
        validated: false,
        short_description: "Legacy MLX 4-bit Qwen4 35B MoE checkpoint with vision.",
        perks: &[
            "Native MLX 4-bit weights",
            "256K native context",
            "DFlash2 speculative decoding",
        ],
        model_card_url: "https://huggingface.co/mlx-community/Qwen4-35B-A3B-4bit",
        notes: "MoE MLX 4-bit checkpoint with vision.",
    },
    CatalogEntry {
        alias: "flash__qwen4-35b-a3b-iq4xs",
        engine_id: "unsloth/Qwen4-35B-A3B-GGUF:UD-IQ4_XS",
        family: "Qwen4-35B-A3B",
        format: ModelFormat::Gguf,
        supports_m1_m2: true,
        supports_m3_plus: false,
        minimum_memory_gb: 32,
        recommended_memory_gb: 36,
        estimated_weights_gb: 22,
        max_native_context: 262_144,
        max_extended_context: Some(1_048_576),
        supports_vision: true,
        draft_repo: "incoai/Qwen4-35B-A3B-DFlash2",
        m1_m2_draft_repo: Some("RadixArk/Qwen4-35B-A3B-Dflash2"),
        validated: false,
        short_description: "Legacy IQ4_XS Qwen4 35B MoE GGUF for 32 GB M1/M2 Macs.",
        perks: &[
            "32 GB M1/M2 footprint",
            "256K native context",
            "DFlash2 speculative decoding",
        ],
        model_card_url: "https://huggingface.co/unsloth/Qwen4-35B-A3B-GGUF",
        notes: "Fork reports IQ4_XS on a 32 GB M1 Pro with a raised GPU wired limit; Flash validation is pending.",
    },
    CatalogEntry {
        alias: "flash__qwen4-35b-a3b-q2kxl",
        engine_id: "unsloth/Qwen4-35B-A3B-GGUF:UD-Q2_K_XL",
        family: "Qwen4-35B-A3B",
        format: ModelFormat::Gguf,
        supports_m1_m2: false,
        supports_m3_plus: true,
        minimum_memory_gb: 16,
        recommended_memory_gb: 16,
        estimated_weights_gb: 12,
        max_native_context: 262_144,
        max_extended_context: Some(1_048_576),
        supports_vision: true,
        draft_repo: "incoai/Qwen4-35B-A3B-DFlash2",
        m1_m2_draft_repo: None,
        validated: false,
        short_description: "Unsloth UD-Q2_K_XL Qwen4 35B MoE with vision for 16 GB+ M3+ Macs.",
        perks: &[
            "Vision-capable 16 GB option",
            "SSD expert streaming",
            "DFlash2 speculative decoding",
        ],
        model_card_url: "https://huggingface.co/unsloth/Qwen4-35B-A3B-GGUF",
        notes:
            "M3+ 16 GB candidate; expert and embedding streaming use SSD. Not yet Flash-validated.",
    },
    CatalogEntry {
        alias: "flash__muse-glimmer-1.5-30b-q4k",
        engine_id: "meta-models/Muse-Glimmer-1.5-30B-GGUF:INT4-Q4_K",
        family: "Muse-Glimmer-1.5-30B",
        format: ModelFormat::Gguf,
        supports_m1_m2: true,
        supports_m3_plus: true,
        minimum_memory_gb: 36,
        recommended_memory_gb: 36,
        estimated_weights_gb: 19,
        max_native_context: 262_144,
        max_extended_context: Some(1_048_576),
        supports_vision: false,
        draft_repo: "meta-models/Muse-Glimmer-1.5-30B-assistant",
        m1_m2_draft_repo: Some("meta-models/Muse-Glimmer-1.5-30B-assistant"),
        validated: false,
        short_description: "Reasoning-focused 30B model with 1M extended context for 32-36 GB+ Macs.",
        perks: &[
            "Strong multi-step reasoning",
            "256K native / 1M extended context",
            "DFlash2 assistant draft",
        ],
        model_card_url: "https://huggingface.co/meta-models/Muse-Glimmer-1.5-30B-GGUF",
        notes: "Splash 1.9.1-m1 adds this GGUF family and DFlash2 draft; 32 GB M1/M2 candidate, not Flash-validated.",
    },
    CatalogEntry {
        alias: "flash__muse-glimmer-1.5-30b-mlx4",
        engine_id: "mlx-community/Muse-Glimmer-1.5-30B-MLX-4bit",
        family: "Muse-Glimmer-1.5-30B",
        format: ModelFormat::Mlx,
        supports_m1_m2: false,
        supports_m3_plus: true,
        minimum_memory_gb: 36,
        recommended_memory_gb: 36,
        estimated_weights_gb: 18,
        max_native_context: 262_144,
        max_extended_context: Some(1_048_576),
        supports_vision: false,
        draft_repo: "meta-models/Muse-Glimmer-1.5-30B-assistant",
        m1_m2_draft_repo: None,
        validated: false,
        short_description: "Legacy MLX 4-bit Muse Glimmer 1.5 30B for M3+ Macs.",
        perks: &[
            "Native MLX 4-bit weights",
            "256K native context",
            "DFlash2 assistant draft",
        ],
        model_card_url: "https://huggingface.co/mlx-community/Muse-Glimmer-1.5-30B-MLX-4bit",
        notes: "M3+ only; not listed in M1/M2 fork README.",
    },
    CatalogEntry {
        alias: "flash__inkling-2-mini-q4km",
        engine_id: "unsloth/Inkling-2-Mini-GGUF:UD-Q4_K_M",
        family: "Inkling-2-Mini",
        format: ModelFormat::Gguf,
        supports_m1_m2: true,
        supports_m3_plus: true,
        minimum_memory_gb: 36,
        recommended_memory_gb: 36,
        estimated_weights_gb: 20,
        max_native_context: 131_072,
        max_extended_context: None,
        supports_vision: true,
        draft_repo: "incoai/Inkling-2-Mini-DFlash2",
        m1_m2_draft_repo: None,
        validated: false,
        short_description: "Legacy 4-bit Inkling-2-Mini GGUF with image understanding.",
        perks: &[
            "Multimodal vision input",
            "128K native context",
            "DFlash2 speculative decoding",
        ],
        model_card_url: "https://huggingface.co/unsloth/Inkling-2-Mini-GGUF",
        notes: "Reads images; may emit brief reasoning even when reasoning is off.",
    },
    CatalogEntry {
        alias: "flash__inkling-2-mini-mlx4",
        engine_id: "mlx-community/Inkling-2-Mini-4bit",
        family: "Inkling-2-Mini",
        format: ModelFormat::Mlx,
        supports_m1_m2: true,
        supports_m3_plus: true,
        minimum_memory_gb: 36,
        recommended_memory_gb: 36,
        estimated_weights_gb: 19,
        max_native_context: 131_072,
        max_extended_context: None,
        supports_vision: true,
        draft_repo: "incoai/Inkling-2-Mini-DFlash2",
        m1_m2_draft_repo: None,
        validated: false,
        short_description: "Legacy MLX 4-bit Inkling-2-Mini with vision.",
        perks: &[
            "Native MLX 4-bit weights",
            "Multimodal vision input",
            "DFlash2 speculative decoding",
        ],
        model_card_url: "https://huggingface.co/mlx-community/Inkling-2-Mini-4bit",
        notes: "MLX 4-bit checkpoint; listed for M3+.",
    },
    CatalogEntry {
        alias: "flash__inkling-2-mini-iq2xxs",
        engine_id: "unsloth/Inkling-2-Mini-GGUF:UD-IQ2_XXS",
        family: "Inkling-2-Mini",
        format: ModelFormat::Gguf,
        supports_m1_m2: true,
        supports_m3_plus: true,
        minimum_memory_gb: 16,
        recommended_memory_gb: 16,
        estimated_weights_gb: 8,
        max_native_context: 131_072,
        max_extended_context: None,
        supports_vision: true,
        draft_repo: "incoai/Inkling-2-Mini-DFlash2",
        m1_m2_draft_repo: None,
        validated: false,
        short_description: "Ultra-lightweight multimodal MoE (~8 GB) with vision for 16 GB Macs.",
        perks: &[
            "Smallest ~8 GB footprint",
            "Vision + 128K context",
            "DFlash2 speculative decoding",
        ],
        model_card_url: "https://huggingface.co/unsloth/Inkling-2-Mini-GGUF",
        notes: "16 GB candidate on both M1/M2 and M3+. Exact quantization and DFlash2 pairing need Flash validation.",
    },
    CatalogEntry {
        alias: "flash__inkling-2-mini-q2kxl",
        engine_id: "unsloth/Inkling-2-Mini-GGUF:UD-Q2_K_XL",
        family: "Inkling-2-Mini",
        format: ModelFormat::Gguf,
        supports_m1_m2: false,
        supports_m3_plus: true,
        minimum_memory_gb: 16,
        recommended_memory_gb: 16,
        estimated_weights_gb: 8,
        max_native_context: 131_072,
        max_extended_context: None,
        supports_vision: true,
        draft_repo: "incoai/Inkling-2-Mini-DFlash2",
        m1_m2_draft_repo: None,
        validated: false,
        short_description: "Legacy UD-Q2_K_XL Inkling-2-Mini for 16 GB M3+ Macs.",
        perks: &[
            "Compact ~8 GB footprint",
            "Multimodal vision input",
            "DFlash2 speculative decoding",
        ],
        model_card_url: "https://huggingface.co/unsloth/Inkling-2-Mini-GGUF",
        notes: "M3+ 16 GB candidate from bundled Splash suggestions; Flash validation pending.",
    },
    CatalogEntry {
        alias: "flash__qwen3.6-35b-a3b-q2kxl",
        engine_id: "unsloth/Qwen3.6-35B-A3B-GGUF:UD-Q2_K_XL",
        family: "Qwen3.6-35B-A3B",
        format: ModelFormat::Gguf,
        supports_m1_m2: true,
        supports_m3_plus: true,
        minimum_memory_gb: 16,
        recommended_memory_gb: 24,
        estimated_weights_gb: 14,
        max_native_context: 131_072,
        max_extended_context: None,
        supports_vision: false,
        draft_repo: "incoai/Qwen3.6-35B-A3B-DFlash2",
        m1_m2_draft_repo: None,
        validated: false,
        short_description: "High-throughput Qwen3.6 35B MoE tuned for fast decode on 16-24 GB Macs.",
        perks: &[
            "Fast decode on 16-24 GB Macs",
            "128K native context",
            "DFlash2 speculative decoding",
        ],
        model_card_url: "https://huggingface.co/unsloth/Qwen3.6-35B-A3B-GGUF",
        notes: "16 GB candidate on both M1/M2 and M3+; Flash validation pending.",
    },
    CatalogEntry {
        alias: "flash__ternary-bonsai-2.5-27b-pq2",
        engine_id: "prism-ml/Ternary-Bonsai-2.5-27B-GGUF:PQ2_0",
        family: "Ternary Bonsai 2.5",
        format: ModelFormat::Gguf,
        supports_m1_m2: true,
        supports_m3_plus: true,
        minimum_memory_gb: 24,
        recommended_memory_gb: 24,
        estimated_weights_gb: 7,
        max_native_context: 65_536,
        max_extended_context: None,
        supports_vision: true,
        draft_repo: "incoai/Qwen3.8-27B-DFlash2",
        m1_m2_draft_repo: None,
        validated: false,
        short_description: "Ultra-compact ternary 27B model (~7 GB) with vision for 24 GB+ Macs.",
        perks: &[
            "Tiny ~7 GB ternary weights",
            "Vision + 64K context",
            "Qwen3.8-27B DFlash2 draft",
        ],
        model_card_url: "https://huggingface.co/prism-ml/Ternary-Bonsai-2.5-27B-GGUF",
        notes: "Uses Qwen3.8-27B DFlash2 draft; 16 GB operation is not validated.",
    },
];

/// Look up a model by either its stable Flash alias or exact Splash engine ID.
pub fn find_model(identifier: &str) -> Option<&'static CatalogEntry> {
    CATALOG
        .iter()
        .find(|entry| entry.alias == identifier || entry.engine_id == identifier)
}

/// Variants offered for new installations under the current model policy.
pub fn is_offered(entry: &CatalogEntry) -> bool {
    matches!(
        entry.alias,
        "flash__qwen4-35b-a3b-iq4nl"
            | "flash__qwen4-35b-a3b-ora-35bpw"
            | "flash__qwen4-35b-a3b-ora-26bpw"
            | "flash__qwen4-35b-a3b-q2kxl"
            | "flash__muse-glimmer-1.5-30b-q4k"
            | "flash__inkling-2-mini-iq2xxs"
            | "flash__qwen3.6-35b-a3b-q2kxl"
            | "flash__ternary-bonsai-2.5-27b-pq2"
    )
}

/// Default concurrent request lanes tuned to unified memory tier.
pub fn default_concurrency_for_host(host: &HostHardware) -> u32 {
    if host.total_memory_gb <= 16 {
        1
    } else if host.total_memory_gb <= 36 {
        2
    } else {
        4
    }
}

/// Request parameters for the conservative context/memory launch planner.
#[derive(Clone, Debug, Default, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PlanRequest {
    pub model: String,
    #[serde(default)]
    pub max_context: Option<u32>,
    #[serde(default)]
    pub max_concurrent_requests: Option<u32>,
    #[serde(default)]
    pub max_memory_gb: Option<u32>,
    #[serde(default)]
    pub allow_low_memory_override: bool,
    #[serde(default)]
    pub allow_unvalidated_candidate: bool,
}

/// Apply saved defaults only when a caller did not specify a value. This runs
/// when planning or launching, never in the inference request path.
pub async fn apply_saved_defaults(
    pool: &sqlx::SqlitePool,
    request: &mut PlanRequest,
) -> anyhow::Result<()> {
    let settings = crate::storage::get_all_settings(pool).await?;
    let read = |key: &str| -> anyhow::Result<Option<u32>> {
        settings
            .get(key)
            .map(|value| {
                let n = value
                    .as_u64()
                    .ok_or_else(|| anyhow::anyhow!("invalid saved {key}"))?;
                u32::try_from(n).map_err(|_| anyhow::anyhow!("invalid saved {key}"))
            })
            .transpose()
    };
    if request.max_context.is_none() {
        request.max_context = read("default_max_context")?;
    }
    if request.max_concurrent_requests.is_none() {
        request.max_concurrent_requests = read("default_max_concurrent_requests")?;
    }
    Ok(())
}

/// Planned launch limits before Splash's own memory planner runs as final gate.
#[derive(Clone, Debug, Serialize)]
pub struct LaunchPlan {
    pub alias: &'static str,
    pub engine_id: &'static str,
    pub track: EngineTrack,
    pub safe_max_context: u32,
    pub effective_max_context: u32,
    pub clamped: bool,
    pub max_concurrent_requests: u32,
    pub max_memory_bytes: u64,
    pub reserved_system_bytes: u64,
    pub warnings: Vec<String>,
    pub planner_note: &'static str,
}

/// Evaluate whether a model is eligible on this host and compute conservative limits.
///
/// This reduces OOM risk before launching Splash, but Splash's own memory planner
/// remains the final gate because live OS memory pressure varies at runtime.
pub fn plan_launch(host: &HostHardware, req: &PlanRequest) -> anyhow::Result<LaunchPlan> {
    if !host.supported {
        let reason = host
            .unsupported_reason
            .as_deref()
            .unwrap_or("Host hardware or macOS version is unsupported");
        anyhow::bail!("{reason}");
    }
    let track = host
        .track
        .ok_or_else(|| anyhow::anyhow!("No Splash engine track matched this host"))?;
    let entry = find_model(&req.model)
        .ok_or_else(|| anyhow::anyhow!("model '{}' is not in Flash's allowlist", req.model))?;
    anyhow::ensure!(
        is_offered(entry),
        "model '{}' is retired from Flash's supported lineup",
        entry.engine_id
    );
    if !entry.supports_track(track) {
        anyhow::bail!(
            "model '{}' is not allowlisted for track '{}'",
            entry.engine_id,
            track.as_str()
        );
    }

    let mut warnings = Vec::new();
    if !entry.validated && !req.allow_unvalidated_candidate {
        anyhow::bail!(
            "model '{}' is an unvalidated candidate (validated=false); pass allow_unvalidated_candidate: true for development QA only",
            entry.engine_id
        );
    }

    let minimum_memory_gb = entry.minimum_for_track(track);
    if host.total_memory_gb < minimum_memory_gb {
        if !req.allow_low_memory_override {
            anyhow::bail!(
                "model '{}' requires at least {} GB unified memory ({} GB recommended); host has {} GB",
                entry.engine_id,
                minimum_memory_gb,
                entry.recommended_memory_gb,
                host.total_memory_gb
            );
        }
        warnings.push(format!(
            "Low-memory override enabled: host has {} GB unified memory, below the {} GB minimum for '{}'.",
            host.total_memory_gb, minimum_memory_gb, entry.engine_id
        ));
    } else if host.total_memory_gb < entry.recommended_memory_gb {
        warnings.push(format!(
            "Host has {} GB unified memory ({} GB recommended); context is conservatively bounded.",
            host.total_memory_gb, entry.recommended_memory_gb
        ));
    }

    // Reserve at least 6 GiB on 16 GB Macs (so macOS GUI + WindowServer stay
    // below Splash's memory-pressure guard during warmup), and 20% or 4 GiB on
    // 24 GB+ Macs.
    let reserved_system_bytes = if host.total_memory_gb <= 16 {
        6 * GIB
    } else {
        (host.total_memory_bytes / 5).max(4 * GIB)
    };
    let host_budget_bytes = host
        .total_memory_bytes
        .saturating_sub(reserved_system_bytes);

    let max_memory_bytes = match req.max_memory_gb {
        Some(gb) if gb > 0 => {
            let requested = u64::from(gb) * GIB;
            if requested > host_budget_bytes && host_budget_bytes > 0 {
                warnings.push(format!(
                    "Requested max_memory_gb ({gb} GB) exceeds conservative host budget; clamped to {} GB.",
                    host_budget_bytes / GIB
                ));
                host_budget_bytes
            } else {
                requested
            }
        }
        Some(_) => anyhow::bail!("max_memory_gb must be positive when specified"),
        None => host_budget_bytes,
    };

    // Match Splash's documented concurrency guard: 32/64 lanes only past 36 GB.
    let max_lanes_for_host = if host.total_memory_gb > 36 { 64 } else { 16 };
    let requested_lanes = req
        .max_concurrent_requests
        .unwrap_or_else(|| default_concurrency_for_host(host));
    anyhow::ensure!(
        (1..=64).contains(&requested_lanes),
        "max_concurrent_requests must be between 1 and 64"
    );
    let max_concurrent_requests = if requested_lanes > max_lanes_for_host {
        warnings.push(format!(
            "Clamped max_concurrent_requests from {requested_lanes} to {max_lanes_for_host} for {} GB unified memory.",
            host.total_memory_gb
        ));
        max_lanes_for_host
    } else {
        requested_lanes
    };

    // Estimate headroom after weights and conservative per-lane state/arena (~200 MiB/lane).
    let weights_bytes = u64::from(entry.estimated_weights_gb) * GIB;
    let lane_overhead_bytes = u64::from(max_concurrent_requests) * 200 * MIB;
    let kv_headroom_bytes = max_memory_bytes
        .saturating_sub(weights_bytes)
        .saturating_sub(lane_overhead_bytes);

    // Realistic shared-pool KV estimate for modern GQA/hybrid MoE models in Splash
    // (~64 KiB/token base, +25% headroom factor per extra lane beyond 1, capped at 4).
    // On a 64 GB Mac with a 32 GB model (~18 GiB KV headroom), this yields ~192K-256K
    // tokens instead of starving coding-agent system prompts at 16K.
    let extra_lanes = u64::from(max_concurrent_requests.min(4).saturating_sub(1));
    let bytes_per_token = (64 * 1024_u64) + (16 * 1024_u64) * extra_lanes;
    let estimated_tokens = u32::try_from(kv_headroom_bytes / bytes_per_token).unwrap_or(u32::MAX);
    let aligned_tokens = (estimated_tokens / 4096) * 4096;
    // Splash mmaps/streams MoE weights under `--max-memory`, so even on 16 GB Macs
    // where `estimated_weights_gb` (~12 GiB) exceeds the 10 GiB resident budget,
    // coding agents still get at least 80K context (empirically verified on M1/M2/M4 16 GB).
    let min_coding_context = 81_920_u32.min(entry.hard_max_context());
    let safe_max_context = aligned_tokens.clamp(min_coding_context, entry.hard_max_context());

    let (effective_max_context, clamped) = match req.max_context {
        None => (safe_max_context.min(entry.max_native_context), false),
        Some(requested) => {
            anyhow::ensure!(
                requested >= 1024,
                "max_context must be at least 1024 tokens"
            );
            if requested > safe_max_context {
                warnings.push(format!(
                    "Requested max_context ({requested}) exceeds the conservative ceiling ({safe_max_context}) for {} GB memory and {} concurrent lane(s); clamped. Splash's memory planner remains the final gate.",
                    host.total_memory_gb, max_concurrent_requests
                ));
                (safe_max_context, true)
            } else {
                (requested, false)
            }
        }
    };

    Ok(LaunchPlan {
        alias: entry.alias,
        engine_id: entry.engine_id,
        track,
        safe_max_context,
        effective_max_context,
        clamped,
        max_concurrent_requests,
        max_memory_bytes,
        reserved_system_bytes,
        warnings,
        planner_note: "Conservative pre-launch estimate; Splash's own memory planner is the final gate and available memory fluctuates at runtime.",
    })
}

/// Catalog listing response for `GET /api/catalog`.
#[derive(Serialize)]
pub struct CatalogResponse {
    pub host: HostHardware,
    pub models: Vec<CatalogModelStatus>,
}

#[derive(Serialize)]
pub struct CatalogModelStatus {
    #[serde(flatten)]
    pub entry: CatalogEntry,
    pub eligible_on_host: bool,
    pub ineligible_reason: Option<String>,
    pub default_safe_context: Option<u32>,
    pub installed: bool,
    pub minimum_memory_for_host_gb: u32,
}

pub fn list_for_host(host: &HostHardware) -> CatalogResponse {
    list_for_host_with_dir(host, None)
}

pub fn list_for_host_with_dir(
    host: &HostHardware,
    models_dir: Option<&std::path::Path>,
) -> CatalogResponse {
    let models = CATALOG
        .iter()
        .filter(|entry| {
            is_offered(entry)
                && host.supported
                && host.track.is_some_and(|track| {
                    entry.supports_track(track)
                        && host.total_memory_gb >= entry.minimum_for_track(track)
                })
        })
        .map(|entry| {
            let track = host.track.expect("eligible catalog entries have a track");
            let mut host_entry = *entry;
            host_entry.draft_repo = entry.draft_repo_for_track(track);
            let minimum_memory_for_host_gb = host.track.map_or(entry.minimum_memory_gb, |track| {
                entry.minimum_for_track(track)
            });
            let installed = models_dir
                .is_some_and(|dir| crate::downloader::is_model_installed(dir, entry.alias, track));
            let req = PlanRequest {
                model: entry.engine_id.to_owned(),
                ..Default::default()
            };
            match plan_launch(host, &req) {
                Ok(plan) => CatalogModelStatus {
                    entry: host_entry,
                    eligible_on_host: true,
                    ineligible_reason: None,
                    default_safe_context: Some(plan.effective_max_context),
                    installed,
                    minimum_memory_for_host_gb,
                },
                Err(error) => CatalogModelStatus {
                    entry: host_entry,
                    eligible_on_host: false,
                    ineligible_reason: Some(error.to_string()),
                    default_safe_context: None,
                    installed,
                    minimum_memory_for_host_gb,
                },
            }
        })
        .collect();
    CatalogResponse {
        host: host.clone(),
        models,
    }
}

/// Deterministic hardware-suitability recommendation response for
/// `GET /api/catalog/recommend`.
#[derive(Serialize)]
pub struct HostRecommendation {
    pub host: HostHardware,
    pub primary: Option<CatalogModelStatus>,
    pub alternatives: Vec<CatalogModelStatus>,
    pub recommended_concurrency: u32,
    pub rationale: String,
}

/// Compute the deterministic Qwen4-first, mandatory-DFlash2 recommendation for
/// this Mac without scanning a models directory.
pub fn recommend_for_host(host: &HostHardware) -> HostRecommendation {
    recommend_for_host_with_dir(host, None)
}

/// Compute the deterministic Qwen4-first, mandatory-DFlash2 recommendation for
/// this Mac, populating `installed` status when `models_dir` is provided.
pub fn recommend_for_host_with_dir(
    host: &HostHardware,
    models_dir: Option<&std::path::Path>,
) -> HostRecommendation {
    let recommended_concurrency = default_concurrency_for_host(host);
    let catalog = list_for_host_with_dir(host, models_dir);
    let mut candidates: Vec<CatalogModelStatus> = catalog
        .models
        .into_iter()
        .filter(|m| !m.entry.draft_repo.is_empty())
        .collect();

    if !host.supported || candidates.is_empty() {
        let rationale = host
            .unsupported_reason
            .clone()
            .unwrap_or_else(|| {
                format!(
                    "No DFlash2 model currently fits {} ({} GB unified memory).",
                    host.chip_brand, host.total_memory_gb
                )
            });
        return HostRecommendation {
            host: host.clone(),
            primary: None,
            alternatives: Vec::new(),
            recommended_concurrency,
            rationale,
        };
    }

    let preferred_alias = if host.total_memory_gb >= 24 {
        "flash__qwen4-35b-a3b-ora-35bpw"
    } else {
        "flash__qwen4-35b-a3b-ora-26bpw"
    };

    let primary_idx = candidates
        .iter()
        .position(|m| m.entry.alias == preferred_alias)
        .or_else(|| {
            candidates
                .iter()
                .position(|m| m.entry.family == "Qwen4-35B-A3B")
        })
        .unwrap_or(0);
    let primary = candidates.remove(primary_idx);
    let track_label = host
        .track
        .map(EngineTrack::as_str)
        .unwrap_or("unsupported");
    let rationale = format!(
        "Selected {} ({}) with DFlash2 draft {} as the #1 recommendation for {} ({} GB, track {}, default concurrency {}).",
        primary.entry.family,
        primary.entry.engine_id,
        primary.entry.draft_repo,
        host.chip_brand,
        host.total_memory_gb,
        track_label,
        recommended_concurrency
    );

    HostRecommendation {
        host: host.clone(),
        primary: Some(primary),
        alternatives: candidates,
        recommended_concurrency,
        rationale,
    }
}

#[cfg(test)]
mod tests {
    use super::{
        find_model, list_for_host, plan_launch, recommend_for_host, PlanRequest, CATALOG, GIB,
    };
    use crate::hardware::evaluate_host;

    #[test]
    fn enforces_track_specific_allowlist_and_memory_floor() {
        let m1_8gb = evaluate_host("aarch64", "Apple M1", 8 * 1024 * 1024 * 1024, "27.0.1");
        let m1_64gb = evaluate_host("aarch64", "Apple M1 Max", 64 * 1024 * 1024 * 1024, "26.5.1");
        let m3_96gb = evaluate_host(
            "aarch64",
            "Apple M3 Ultra",
            96 * 1024 * 1024 * 1024,
            "26.4.1",
        );

        // Unvalidated candidates are refused without explicit opt-in.
        let muse_default = PlanRequest {
            model: "flash__muse-glimmer-1.5-30b-mlx4".into(),
            ..Default::default()
        };
        assert!(plan_launch(&m3_96gb, &muse_default).is_err());

        let muse = PlanRequest {
            allow_unvalidated_candidate: true,
            ..muse_default
        };
        assert!(plan_launch(&m1_64gb, &muse).is_err());
        assert!(plan_launch(&m3_96gb, &muse).is_err());

        // Splash 1.9.1-m1 adds the GGUF Glimmer family and its assistant draft.
        // It is a 32 GB candidate only and remains blocked from launch by default.
        let m1_32gb = evaluate_host("aarch64", "Apple M1 Pro", 32 * 1024 * 1024 * 1024, "26.5.1");
        let muse_m1 = PlanRequest {
            model: "flash__muse-glimmer-1.5-30b-q4k".into(),
            allow_unvalidated_candidate: true,
            ..Default::default()
        };
        let plan = plan_launch(&m1_32gb, &muse_m1).unwrap();
        assert_eq!(plan.track, crate::hardware::EngineTrack::SplashM1M2);
        assert_eq!(
            find_model(plan.alias)
                .unwrap()
                .draft_repo_for_track(plan.track),
            "meta-models/Muse-Glimmer-1.5-30B-assistant"
        );
        assert!(plan_launch(
            &m1_32gb,
            &PlanRequest {
                model: "flash__muse-glimmer-1.5-30b-q4k".into(),
                ..Default::default()
            }
        )
        .is_err());

        // Bonsai 2.5 is a secondary DFlash2 candidate on both tracks.
        let bonsai = PlanRequest {
            model: "prism-ml/Ternary-Bonsai-2.5-27B-GGUF:PQ2_0".into(),
            allow_unvalidated_candidate: true,
            ..Default::default()
        };
        assert!(plan_launch(&m3_96gb, &bonsai).is_ok());
        assert!(plan_launch(&m1_64gb, &bonsai).is_ok());

        // 8 GB M1 rejects Qwen4 without override.
        let qwen27 = PlanRequest {
            model: "unsloth/Qwen4-35B-A3B-GGUF:UD-IQ4_NL".into(),
            allow_unvalidated_candidate: true,
            ..Default::default()
        };
        assert!(plan_launch(&m1_8gb, &qwen27).is_err());

        // Override allows planning with an explicit warning.
        let override_req = PlanRequest {
            allow_low_memory_override: true,
            ..qwen27
        };
        let plan = plan_launch(&m1_8gb, &override_req).unwrap();
        assert!(plan.warnings.iter().any(|w| w.contains("override")));
    }

    #[test]
    fn clamps_excessive_context_and_concurrency() {
        let m2_36gb = evaluate_host("aarch64", "Apple M2 Max", 36 * 1024 * 1024 * 1024, "26.5.1");
        let req = PlanRequest {
            model: "flash__qwen4-35b-a3b-iq4nl".into(),
            max_context: Some(2_000_000),
            max_concurrent_requests: Some(32),
            max_memory_gb: None,
            allow_low_memory_override: false,
            allow_unvalidated_candidate: true,
        };
        let plan = plan_launch(&m2_36gb, &req).unwrap();
        assert!(plan.clamped);
        assert_eq!(plan.effective_max_context, plan.safe_max_context);
        assert_eq!(plan.max_concurrent_requests, 16);
        assert!(find_model(plan.alias).is_some());

        // Default context follows the same estimated limit as explicit requests.
        let m2_64gb = evaluate_host("aarch64", "Apple M2 Max", 64 * 1024 * 1024 * 1024, "26.5.1");
        let default_64 = plan_launch(
            &m2_64gb,
            &PlanRequest {
                model: "flash__qwen4-35b-a3b-iq4nl".into(),
                allow_unvalidated_candidate: true,
                ..Default::default()
            },
        )
        .unwrap();
        assert!(default_64.effective_max_context <= default_64.safe_max_context);

        let override_req = plan_launch(
            &m2_36gb,
            &PlanRequest {
                model: "flash__qwen4-35b-a3b-iq4nl".into(),
                max_context: Some(131_072),
                allow_unvalidated_candidate: true,
                ..Default::default()
            },
        )
        .unwrap();
        assert_eq!(
            override_req.effective_max_context,
            override_req.safe_max_context
        );
        assert!(override_req.clamped);

        let catalog = list_for_host(&m2_36gb);
        assert!(!catalog.models.is_empty());
    }

    #[test]
    fn catalog_filters_track_memory_and_priority() {
        let host =
            |chip: &str, gb: u64| evaluate_host("aarch64", chip, gb * 1024 * 1024 * 1024, "26.5.1");
        let m1_16 = list_for_host(&host("Apple M1", 16));
        assert_eq!(
            m1_16
                .models
                .iter()
                .map(|m| m.entry.alias)
                .collect::<Vec<_>>(),
            vec![
                "flash__qwen4-35b-a3b-ora-26bpw",
                "flash__inkling-2-mini-iq2xxs",
                "flash__qwen3.6-35b-a3b-q2kxl",
            ]
        );
        let m1_32 = list_for_host(&host("Apple M1 Pro", 32));
        assert_eq!(
            m1_32.models.first().unwrap().entry.alias,
            "flash__qwen4-35b-a3b-ora-35bpw"
        );
        assert!(!m1_32
            .models
            .iter()
            .any(|m| m.entry.alias == "flash__qwen4-35b-a3b-q4km"));
        assert!(m1_32
            .models
            .iter()
            .all(|m| m.entry.supports_m1_m2 && m.minimum_memory_for_host_gb <= 32));
        assert_eq!(
            m1_32
                .models
                .iter()
                .filter(|m| m.entry.family.starts_with("Muse"))
                .map(|m| m.entry.alias)
                .collect::<Vec<_>>(),
            vec!["flash__muse-glimmer-1.5-30b-q4k"]
        );
        assert!(m1_32
            .models
            .iter()
            .all(|m| m.minimum_memory_for_host_gb <= 32));
        assert!(!m1_32.models.iter().any(|m| m.entry.alias.ends_with("mlx4")));
        let m3_16 = list_for_host(&host("Apple M3", 16));
        assert_eq!(
            m3_16
                .models
                .iter()
                .map(|m| m.entry.alias)
                .collect::<Vec<_>>(),
            vec![
                "flash__qwen4-35b-a3b-ora-26bpw",
                "flash__qwen4-35b-a3b-q2kxl",
                "flash__inkling-2-mini-iq2xxs",
                "flash__qwen3.6-35b-a3b-q2kxl",
            ]
        );
        assert!(find_model("flash__inkling-2-mini-iq3xxs").is_none());
        assert_eq!(
            list_for_host(&host("Apple M3", 36)).models[0].entry.alias,
            "flash__qwen4-35b-a3b-ora-35bpw"
        );
        assert!(m3_16.models.iter().all(|m| !m.entry.validated));
        let m3_32 = list_for_host(&host("Apple M3", 32));
        assert!(m3_32
            .models
            .iter()
            .all(|m| m.minimum_memory_for_host_gb <= 32));
        assert!(!m3_32
            .models
            .iter()
            .any(|m| m.entry.family.starts_with("Muse")));
        assert!(find_model("mlx-community/Qwen3.8-27B-4bit").is_none());
    }

    #[test]
    fn recommend_for_host_enforces_qwen4_first_and_dflash2_across_tiers() {
        let host = |chip: &str, gb: u64| evaluate_host("aarch64", chip, gb * GIB, "26.5.1");

        // Every catalog entry must carry a concise description, perks, and valid HF model card URL.
        for entry in CATALOG {
            assert!(!entry.short_description.trim().is_empty());
            assert!(!entry.perks.is_empty());
            assert!(
                entry.model_card_url.starts_with("https://huggingface.co/"),
                "invalid model_card_url for {}: {}",
                entry.alias,
                entry.model_card_url
            );
        }

        let cases = [
            (
                "Apple M1",
                16_u64,
                "flash__qwen4-35b-a3b-ora-26bpw",
                "RadixArk/Qwen4-35B-A3B-Dflash2",
                1_u32,
            ),
            (
                "Apple M4",
                16_u64,
                "flash__qwen4-35b-a3b-ora-26bpw",
                "incoai/Qwen4-35B-A3B-DFlash2",
                1_u32,
            ),
            (
                "Apple M3",
                24_u64,
                "flash__qwen4-35b-a3b-ora-35bpw",
                "incoai/Qwen4-35B-A3B-DFlash2",
                2_u32,
            ),
            (
                "Apple M4 Pro",
                36_u64,
                "flash__qwen4-35b-a3b-ora-35bpw",
                "incoai/Qwen4-35B-A3B-DFlash2",
                2_u32,
            ),
            (
                "Apple M2 Max",
                64_u64,
                "flash__qwen4-35b-a3b-ora-35bpw",
                "RadixArk/Qwen4-35B-A3B-Dflash2",
                4_u32,
            ),
        ];

        for (chip, ram_gb, expected_alias, expected_draft, expected_conc) in cases {
            let rec = recommend_for_host(&host(chip, ram_gb));
            let primary = rec
                .primary
                .as_ref()
                .unwrap_or_else(|| panic!("expected primary for {chip} {ram_gb} GB"));
            assert_eq!(primary.entry.family, "Qwen4-35B-A3B");
            assert_eq!(primary.entry.alias, expected_alias);
            assert_eq!(primary.entry.draft_repo, expected_draft);
            assert!(!primary.entry.draft_repo.is_empty());
            assert!(primary
                .entry
                .model_card_url
                .starts_with("https://huggingface.co/"));
            assert_eq!(rec.recommended_concurrency, expected_conc);
            assert!(!rec.rationale.is_empty());
            assert!(rec
                .alternatives
                .iter()
                .all(|m| !m.entry.draft_repo.is_empty()
                    && m.entry.model_card_url.starts_with("https://huggingface.co/")));
        }

        // 36 GB+ includes UD-IQ4_NL and Ora-2.6bpw as same-family alternatives.
        let m4_36 = recommend_for_host(&host("Apple M4 Pro", 36));
        assert!(m4_36
            .alternatives
            .iter()
            .any(|m| m.entry.alias == "flash__qwen4-35b-a3b-iq4nl"));
        assert!(m4_36
            .alternatives
            .iter()
            .any(|m| m.entry.alias == "flash__qwen4-35b-a3b-ora-26bpw"));
    }

    #[test]
    fn qwen4_dflash2_repo_matches_each_bundled_engine_track() {
        let model = find_model("flash__qwen4-35b-a3b-iq4nl").unwrap();
        assert_eq!(
            model.draft_repo_for_track(crate::hardware::EngineTrack::SplashM1M2),
            "RadixArk/Qwen4-35B-A3B-Dflash2"
        );
        assert_eq!(
            model.draft_repo_for_track(crate::hardware::EngineTrack::SplashM3Plus),
            "incoai/Qwen4-35B-A3B-DFlash2"
        );

        let m1 = evaluate_host("aarch64", "Apple M1 Pro", 36 * GIB, "26.4.1");
        let m3 = evaluate_host("aarch64", "Apple M3", 16 * GIB, "26.4.1");
        assert_eq!(
            list_for_host(&m1).models[0].entry.draft_repo,
            "RadixArk/Qwen4-35B-A3B-Dflash2"
        );
        assert_eq!(
            list_for_host(&m3).models[0].entry.draft_repo,
            "incoai/Qwen4-35B-A3B-DFlash2"
        );
    }
}
