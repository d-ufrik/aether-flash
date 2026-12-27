#!/usr/bin/env bash
# Publish one Aether Flash model + shared DFlash2 draft bundle to the dedicated
# Flash Cloudflare R2 bucket (r2:ufrik-aether-flash / https://flash-models.ufrik.com).
#
# Adapted from Aether Desktop's packaging/macos/publish-engine-packages.sh:
#   - Never overwrites immutable objects (uploads via rclone copyto only on HTTP 404).
#   - Shares exact BF16 DFlash2 drafts under drafts/<draft-slug>/<revision>/ across
#     related model quantizations.
#   - Verifies public-URL SHA-256 before uploading manifest.json.
#   - Never touches Aether Desktop's r2:ufrik-aether-models bucket.
#
# Usage:
#   publish-flash-model.sh \
#     --alias flash__qwen4-35b-a3b-iq4nl \
#     --engine-id unsloth/Qwen4-35B-A3B-GGUF:UD-IQ4_NL \
#     --track splash-m3-plus \
#     --revision 2026-12-24 \
#     --draft-repo incoai/Qwen4-35B-A3B-DFlash2 \
#     --weights-dir /path/to/local/weights \
#     --draft-dir /path/to/local/draft \
#     [--dry-run]

set -euo pipefail

REMOTE="${AETHER_FLASH_R2_REMOTE:-r2:ufrik-aether-flash}"
PUBLIC_BASE="${AETHER_FLASH_PUBLIC_BASE_URL:-https://flash-models.ufrik.com}"
DRY_RUN=0
ALIAS="" ENGINE_ID="" TRACK="" REVISION="" DRAFT_REPO="" WEIGHTS_DIR="" DRAFT_DIR=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --alias) ALIAS="$2"; shift 2 ;;
    --engine-id) ENGINE_ID="$2"; shift 2 ;;
    --track) TRACK="$2"; shift 2 ;;
    --revision) REVISION="$2"; shift 2 ;;
    --draft-repo) DRAFT_REPO="$2"; shift 2 ;;
    --weights-dir) WEIGHTS_DIR="$2"; shift 2 ;;
    --draft-dir) DRAFT_DIR="$2"; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
done

for v in ALIAS ENGINE_ID TRACK REVISION DRAFT_REPO WEIGHTS_DIR DRAFT_DIR; do
  [[ -n "${!v}" ]] || { echo "Missing required argument for $v" >&2; exit 2; }
done
[[ "$TRACK" == "splash-m1-m2" || "$TRACK" == "splash-m3-plus" ]] || {
  echo "Invalid --track '$TRACK' (expected splash-m1-m2 or splash-m3-plus)" >&2; exit 2
}
[[ -d "$WEIGHTS_DIR" && -d "$DRAFT_DIR" ]] || {
  echo "--weights-dir and --draft-dir must be existing directories" >&2; exit 2
}
[[ "$REMOTE" != *"ufrik-aether-models"* ]] || {
  echo "Refusing to write to Aether Desktop's bucket ($REMOTE)" >&2; exit 1
}

command -v python3 >/dev/null
command -v shasum >/dev/null
if [[ "$DRY_RUN" -eq 0 ]]; then
  command -v rclone >/dev/null
  command -v curl >/dev/null
fi

DRAFT_SLUG="${DRAFT_REPO//\//__}"
WORK="$(mktemp -d /private/tmp/aether-flash-publish.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT

MANIFEST="$WORK/manifest.json"
PLAN="$WORK/plan.tsv"

python3 - "$ALIAS" "$ENGINE_ID" "$TRACK" "$REVISION" "$DRAFT_REPO" "$DRAFT_SLUG" "$WEIGHTS_DIR" "$DRAFT_DIR" "$MANIFEST" "$PLAN" <<'PY'
import hashlib, json, os, pathlib, sys

alias, engine_id, track, revision, draft_repo, draft_slug, weights_dir, draft_dir, manifest_out, plan_out = sys.argv[1:]

def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()

files = []
plan = []

def collect(root, local_prefix, remote_prefix):
    root_path = pathlib.Path(root)
    for p in sorted(root_path.rglob("*")):
        if not p.is_file() or p.name.startswith("."):
            continue
        rel = p.relative_to(root_path).as_posix()
        manifest_path = f"{local_prefix}{rel}"
        remote_key = f"{remote_prefix}/{rel}"
        size = p.stat().st_size
        digest = sha256_file(p)
        files.append({"path": manifest_path, "url": remote_key, "size_bytes": size, "sha256": digest})
        plan.append((str(p), remote_key, digest, str(size)))

collect(weights_dir, "", f"models/{track}/{alias}/{revision}")
collect(draft_dir, "draft/", f"drafts/{draft_slug}/{revision}")

assert any(f["path"] == "draft/config.json" for f in files), "draft directory missing config.json"
assert any(f["path"].startswith("draft/") and f["path"].endswith(".safetensors") for f in files), "draft directory missing .safetensors weights"

manifest = {
    "schema_version": 2,
    "alias": alias,
    "engine_id": engine_id,
    "engine_track": track,
    "revision": revision,
    "draft_repo": draft_repo,
    "files": files,
    "draft_dir": "draft",
}
pathlib.Path(manifest_out).write_text(json.dumps(manifest, indent=2) + "\n")
with open(plan_out, "w") as out:
    for row in plan:
        out.write("\t".join(row) + "\n")
print(f"Prepared schema-2 manifest with {len(files)} file(s) ({sum(f['size_bytes'] for f in files):,} bytes).")
PY

if [[ "$DRY_RUN" -eq 1 ]]; then
  echo "--- DRY RUN MANIFEST ---"
  cat "$MANIFEST"
  exit 0
fi

remote_status() {
  curl -L -sS --max-time 30 -o /dev/null -w '%{http_code}' --head "$1"
}

verify_url() {
  local url="$1" expected="$2"
  local got
  got="$(curl -fsSL --retry 2 --max-time 3600 "$url" | shasum -a 256 | awk '{print $1}')"
  [[ "$got" == "$expected" ]] || { echo "SHA-256 mismatch at $url (expected $expected, got $got)" >&2; exit 1; }
}

while IFS=$'\t' read -r local_path remote_key expected_sha size_bytes; do
  url="${PUBLIC_BASE%/}/${remote_key}"
  code="$(remote_status "$url")"
  case "$code" in
    200)
      echo "Exists (verifying SHA-256): $remote_key"
      verify_url "$url" "$expected_sha"
      ;;
    404)
      echo "Uploading ($size_bytes bytes): $remote_key"
      rclone copyto "$local_path" "${REMOTE%/}/${remote_key}"
      verify_url "$url" "$expected_sha"
      ;;
    *)
      echo "Unexpected HTTP status $code for $url" >&2
      exit 1
      ;;
  esac
done < "$PLAN"

MANIFEST_KEY="models/${TRACK}/${ALIAS}/manifest.json"
MANIFEST_SHA="$(shasum -a 256 "$MANIFEST" | awk '{print $1}')"
rclone copyto "$MANIFEST" "${REMOTE%/}/${MANIFEST_KEY}"
verify_url "${PUBLIC_BASE%/}/${MANIFEST_KEY}" "$MANIFEST_SHA"
echo "Published and verified: ${PUBLIC_BASE%/}/${MANIFEST_KEY} (SHA-256 $MANIFEST_SHA)"
