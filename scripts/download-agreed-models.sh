#!/usr/bin/env bash
# Download the agreed Aether Flash models and their matching DFlash2 drafts
# into aether-flash/models/{author}/{model} using `hf download`.
#
# Source of truth: aether-flash/docs/MODEL_ALLOWLIST.md
# Note: LFM3-1.7B is retained in MODEL_ALLOWLIST.md as a planned bundled
# instant-start model on a dedicated small engine (TBD); add its exact HF
# repo + draft here once that engine and artifact are finalized.
#
# Usage:
#   aether-flash/scripts/download-agreed-models.sh [--dry-run]

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FLASH_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
MODELS_DIR="${AETHER_FLASH_DOWNLOAD_DIR:-$FLASH_ROOT/models}"
HF_BIN="${HF_BIN:-$(command -v hf || echo "$HOME/.local/bin/hf")}"

DRY_RUN=()
if [[ "${1:-}" == "--dry-run" ]]; then
  DRY_RUN=(--dry-run)
fi

if [[ ! -x "$HF_BIN" ]]; then
  echo "ERROR: 'hf' CLI not found (checked PATH and $HOME/.local/bin/hf)." >&2
  exit 1
fi

mkdir -p "$MODELS_DIR"

echo "======================================================================"
echo "Aether Flash — Agreed Models & DFlash2 Drafts Downloader"
echo "Started: $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
echo "Target:  $MODELS_DIR"
echo "HF CLI:  $HF_BIN"
if (( ${#DRY_RUN[@]} > 0 )); then
  echo "Mode:    DRY RUN"
fi
echo "======================================================================"

# Format: author|repo|local_model_dir|comma_separated_include_globs
MODELS=(
  "unsloth|Qwen4-35B-A3B-GGUF|Qwen4-35B-A3B-UD-IQ4_NL|UD-IQ4_NL/*"
  "unsloth|Qwen4-35B-A3B-GGUF|Qwen4-35B-A3B-UD-Q2_K_XL|UD-Q2_K_XL/*"
  "meta-models|Muse-Glimmer-1.5-30B-GGUF|Muse-Glimmer-1.5-30B-INT4-Q4_K|Muse-Glimmer-1.5-30B-INT4-Q4_K.gguf,mmproj-Muse-Glimmer-1.5-INT4.gguf"
  "unsloth|Inkling-2-Mini-GGUF|Inkling-2-Mini-UD-IQ2_XXS|Inkling-2-Mini-UD-IQ2_XXS.gguf"
  "unsloth|Qwen3.6-35B-A3B-GGUF|Qwen3.6-35B-A3B-UD-Q2_K_XL|Qwen3.6-35B-A3B-UD-Q2_K_XL.gguf"
)

# Matching DFlash2 draft repositories (deduplicated across shared quantizations)
# Format: author|draft_repo
DRAFTS=(
  "incoai|Qwen4-35B-A3B-DFlash2"
  "RadixArk|Qwen4-35B-A3B-Dflash2"
  "meta-models|Muse-Glimmer-1.5-30B-assistant"
  "incoai|Inkling-2-Mini-DFlash2"
  "incoai|Qwen3.6-35B-A3B-DFlash2"
)

download_model() {
  local author="$1"
  local repo="$2"
  local model_dir="$3"
  local includes_csv="$4"

  local dest="$MODELS_DIR/$author/$model_dir"
  mkdir -p "$dest"

  local include_args=()
  IFS=',' read -r -a patterns <<< "$includes_csv"
  for pat in "${patterns[@]}"; do
    include_args+=(--include "$pat")
  done

  echo ""
  echo ">>> [MODEL] $author/$repo -> $dest"
  echo "    include: $includes_csv"
  "$HF_BIN" download "$author/$repo" "${include_args[@]}" --local-dir "$dest" ${DRY_RUN[@]+"${DRY_RUN[@]}"}
  echo "<<< [DONE]  $author/$model_dir"
}

download_draft() {
  local author="$1"
  local draft_repo="$2"

  local dest="$MODELS_DIR/$author/$draft_repo"
  mkdir -p "$dest"

  echo ""
  echo ">>> [DRAFT] $author/$draft_repo -> $dest"
  "$HF_BIN" download "$author/$draft_repo" --local-dir "$dest" ${DRY_RUN[@]+"${DRY_RUN[@]}"}
  echo "<<< [DONE]  $author/$draft_repo"
}

for entry in "${MODELS[@]}"; do
  IFS='|' read -r author repo model_dir includes_csv <<< "$entry"
  download_model "$author" "$repo" "$model_dir" "$includes_csv"
done

for entry in "${DRAFTS[@]}"; do
  IFS='|' read -r draft_author draft_repo <<< "$entry"
  download_draft "$draft_author" "$draft_repo"
done

echo ""
echo "======================================================================"
echo "All agreed models and DFlash2 drafts completed at $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
echo "======================================================================"
