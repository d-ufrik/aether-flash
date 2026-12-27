#!/usr/bin/env bash
# Upload the staged Aether Flash models and shared DFlash2 drafts from
# aether-flash/models/ into the dedicated Cloudflare R2 bucket (ufrik-aether-flash)
# using S3 multipart upload via `aws s3 cp` + cloudflare-expert credentials.
#
# Idempotent: checks existing object ContentLength via head-object and skips
# any object already uploaded with the exact same byte size.
#
# Usage:
#   aether-flash/scripts/upload-flash-models-r2.sh [bucket]

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FLASH_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
MODELS_DIR="$FLASH_ROOT/models"
BUCKET="${1:-ufrik-aether-flash}"

# Guard: never touch Aether Desktop's bucket.
if [[ "$BUCKET" == "ufrik-aether-models" ]]; then
  echo "ERROR: Refusing to upload Flash models into Desktop's bucket ($BUCKET)." >&2
  exit 1
fi

# Require CF_R2_ENDPOINT, AWS_ACCESS_KEY_ID (or CF_ACCESS_KEY_ID), AWS_SECRET_ACCESS_KEY (or CF_SECRET_ACCESS_KEY)
export AWS_ACCESS_KEY_ID="${AWS_ACCESS_KEY_ID:-${CF_ACCESS_KEY_ID:?Set AWS_ACCESS_KEY_ID or CF_ACCESS_KEY_ID}}"
export AWS_SECRET_ACCESS_KEY="${AWS_SECRET_ACCESS_KEY:-${CF_SECRET_ACCESS_KEY:?Set AWS_SECRET_ACCESS_KEY or CF_SECRET_ACCESS_KEY}}"
: "${CF_R2_ENDPOINT:?Set CF_R2_ENDPOINT to your R2 S3 endpoint URL}"
export AWS_DEFAULT_REGION="auto"
export AWS_EC2_METADATA_DISABLED="true"

# Configure 64 MiB multipart chunksize so 21+ GiB GGUF files upload cleanly (~340 parts).
AWS_CFG="$(mktemp /tmp/flash-r2-aws.XXXXXX)"
trap 'rm -f "$AWS_CFG"' EXIT
cat > "$AWS_CFG" <<'EOF'
[default]
s3 =
    multipart_threshold = 64MB
    multipart_chunksize = 64MB
    max_concurrent_requests = 4
EOF
export AWS_CONFIG_FILE="$AWS_CFG"

upload_file() {
  local src="$1"
  local key="$2"
  [[ -f "$src" ]] || { echo "ERROR: missing local file: $src" >&2; exit 1; }
  local local_size
  local_size="$(stat -f%z "$src")"

  local remote_size=""
  remote_size="$(aws s3api head-object --bucket "$BUCKET" --key "$key" --endpoint-url "$CF_R2_ENDPOINT" --query ContentLength --output text 2>/dev/null || true)"
  if [[ "$remote_size" == "$local_size" ]]; then
    echo "[SKIP] $key ($local_size bytes already uploaded)"
    return 0
  fi

  echo "[PUT ] $key ($(du -h "$src" | awk '{print $1}'), $local_size bytes)"
  aws s3 cp "$src" "s3://$BUCKET/$key" \
    --endpoint-url "$CF_R2_ENDPOINT" \
    --expected-size "$local_size" \
    --no-progress
  echo "[DONE] $key"
}

upload_draft_dir() {
  local dir="$1"
  local prefix="$2"
  [[ -d "$dir" ]] || { echo "ERROR: missing draft dir: $dir" >&2; exit 1; }
  while IFS= read -r -d '' file; do
    local base
    base="$(basename "$file")"
    case "$base" in
      .gitattributes|.DS_Store) continue ;;
    esac
    upload_file "$file" "$prefix/$base"
  done < <(find "$dir" -maxdepth 1 -type f -print0 | sort -z)
}

echo "======================================================================"
echo "Aether Flash — R2 Model & DFlash2 Draft Uploader"
echo "Started:  $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
echo "Bucket:   $BUCKET"
echo "Endpoint: $CF_R2_ENDPOINT"
echo "======================================================================"

# 1. Shared DFlash2 drafts (small — upload first so they're ready immediately)
upload_draft_dir "$MODELS_DIR/incoai/Qwen4-35B-A3B-DFlash2"               "drafts/incoai-qwen4-35b-a3b-dflash2"
upload_draft_dir "$MODELS_DIR/RadixArk/Qwen4-35B-A3B-Dflash2"             "drafts/radixark-qwen4-35b-a3b-dflash2"
upload_draft_dir "$MODELS_DIR/meta-models/Muse-Glimmer-1.5-30B-assistant" "drafts/meta-models-muse-glimmer-1.5-30b-assistant"
upload_draft_dir "$MODELS_DIR/incoai/Inkling-2-Mini-DFlash2"              "drafts/incoai-inkling-2-mini-dflash2"
upload_draft_dir "$MODELS_DIR/incoai/Qwen3.6-35B-A3B-DFlash2"             "drafts/incoai-qwen3.6-35b-a3b-dflash2"

# 2. Agreed model weights (GGUF)
# Default Qwen4 Ora-GGUF quants (shard 2 n-gram table is byte-identical to
# flash__qwen4-35b-a3b-q2kxl/Qwen4-35B-A3B-UD-Q2_K_XL-00002-of-00002.gguf,
# so manifests deduplicate shard 2 against that existing R2 object).
upload_file "$MODELS_DIR/oracomputing/Qwen4-35B-A3B-Ora-2.6bpw/Qwen4-35B-A3B-Ora-2.6bpw-00001-of-00002.gguf" \
  "models/flash__qwen4-35b-a3b-ora-26bpw/Qwen4-35B-A3B-Ora-2.6bpw-00001-of-00002.gguf"

upload_file "$MODELS_DIR/oracomputing/Qwen4-35B-A3B-Ora-3.5bpw/Qwen4-35B-A3B-Ora-3.5bpw-00001-of-00002.gguf" \
  "models/flash__qwen4-35b-a3b-ora-35bpw/Qwen4-35B-A3B-Ora-3.5bpw-00001-of-00002.gguf"

upload_file "$MODELS_DIR/unsloth/Qwen4-35B-A3B-UD-IQ4_NL/UD-IQ4_NL/Qwen4-35B-A3B-UD-IQ4_NL-00001-of-00002.gguf" \
  "models/flash__qwen4-35b-a3b-iq4nl/Qwen4-35B-A3B-UD-IQ4_NL-00001-of-00002.gguf"
upload_file "$MODELS_DIR/unsloth/Qwen4-35B-A3B-UD-IQ4_NL/UD-IQ4_NL/Qwen4-35B-A3B-UD-IQ4_NL-00002-of-00002.gguf" \
  "models/flash__qwen4-35b-a3b-iq4nl/Qwen4-35B-A3B-UD-IQ4_NL-00002-of-00002.gguf"

upload_file "$MODELS_DIR/unsloth/Qwen4-35B-A3B-UD-Q2_K_XL/UD-Q2_K_XL/Qwen4-35B-A3B-UD-Q2_K_XL-00001-of-00002.gguf" \
  "models/flash__qwen4-35b-a3b-q2kxl/Qwen4-35B-A3B-UD-Q2_K_XL-00001-of-00002.gguf"
upload_file "$MODELS_DIR/unsloth/Qwen4-35B-A3B-UD-Q2_K_XL/UD-Q2_K_XL/Qwen4-35B-A3B-UD-Q2_K_XL-00002-of-00002.gguf" \
  "models/flash__qwen4-35b-a3b-q2kxl/Qwen4-35B-A3B-UD-Q2_K_XL-00002-of-00002.gguf"

upload_file "$MODELS_DIR/meta-models/Muse-Glimmer-1.5-30B-INT4-Q4_K/Muse-Glimmer-1.5-30B-INT4-Q4_K.gguf" \
  "models/flash__muse-glimmer-1.5-30b-q4k/Muse-Glimmer-1.5-30B-INT4-Q4_K.gguf"

upload_file "$MODELS_DIR/unsloth/Inkling-2-Mini-UD-IQ2_XXS/Inkling-2-Mini-UD-IQ2_XXS.gguf" \
  "models/flash__inkling-2-mini-iq2xxs/Inkling-2-Mini-UD-IQ2_XXS.gguf"

upload_file "$MODELS_DIR/unsloth/Qwen3.6-35B-A3B-UD-Q2_K_XL/Qwen3.6-35B-A3B-UD-Q2_K_XL.gguf" \
  "models/flash__qwen3.6-35b-a3b-q2kxl/Qwen3.6-35B-A3B-UD-Q2_K_XL.gguf"

echo "======================================================================"
echo "All Flash models and shared DFlash2 drafts uploaded at $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
echo "======================================================================"
