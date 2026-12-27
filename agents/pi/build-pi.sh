#!/usr/bin/env bash
# Build the pinned, Flash-trimmed Pi runtime into an isolated Flash artifact.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FLASH_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
VERSION="1.10.0"
SOURCE_COMMIT="23b38e60d3506a7fefc2b31db65e680f4d7a8350"
NODE_VERSION="22.23.3"
NODE_ARCHIVE="node-v${NODE_VERSION}-darwin-arm64.tar.gz"
NODE_SHA256="23b25245dcfb9af7262f8ff142e9e2e0af025368117329e7a7458a51e5922f53"
NODE_URL="https://nodejs.org/dist/v${NODE_VERSION}/${NODE_ARCHIVE}"
PATCH_FILE="${SCRIPT_DIR}/flash-trim-v1.10.0.patch"
OUTPUT_DIR="${AETHER_FLASH_PI_OUTPUT_DIR:-${SCRIPT_DIR}/build/package}"

command -v git >/dev/null || { echo "git is required to build bundled Pi" >&2; exit 1; }
command -v npm >/dev/null || { echo "npm is required to build bundled Pi" >&2; exit 1; }
command -v node >/dev/null || { echo "Node.js 22.19 or later is required to build bundled Pi" >&2; exit 1; }
command -v curl >/dev/null || { echo "curl is required to fetch pinned Pi/Node build inputs" >&2; exit 1; }
command -v strip >/dev/null || { echo "Xcode command-line tools are required to trim bundled Node" >&2; exit 1; }
command -v codesign >/dev/null || { echo "codesign is required to sign bundled Node" >&2; exit 1; }
[[ -s "${PATCH_FILE}" ]] || { echo "Missing Flash Pi source patch: ${PATCH_FILE}" >&2; exit 1; }
node -e 'const [major, minor] = process.versions.node.split(".").map(Number); if (major < 22 || (major === 22 && minor < 19)) process.exit(1)' || {
  echo "Node.js 22.19 or later is required to build bundled Pi" >&2
  exit 1
}

BUILD_TMP="$(mktemp -d "${AETHER_FLASH_PI_TMP_ROOT:-/private/tmp}/aether-flash-pi.XXXXXX")"
trap 'rm -rf "${BUILD_TMP}"' EXIT
SOURCE_DIR="${BUILD_TMP}/source"
NODE_TAR="${BUILD_TMP}/${NODE_ARCHIVE}"
STAGE_DIR="${BUILD_TMP}/package"

echo "[1/5] Fetching pinned Pi source..."
git clone --quiet --depth 1 --branch "v${VERSION}" https://github.com/earendil-works/pi.git "${SOURCE_DIR}"
actual_commit="$(git -C "${SOURCE_DIR}" rev-parse HEAD)"
[[ "${actual_commit}" == "${SOURCE_COMMIT}" ]] || {
  echo "Pi source pin mismatch: expected ${SOURCE_COMMIT}, got ${actual_commit}" >&2
  exit 1
}
git -C "${SOURCE_DIR}" apply --check "${PATCH_FILE}"
git -C "${SOURCE_DIR}" apply "${PATCH_FILE}"
if [[ -d "${SCRIPT_DIR}/patches" ]]; then
  for extra_patch in "${SCRIPT_DIR}/patches"/*.patch; do
    [[ -f "${extra_patch}" ]] || continue
    echo "  Applying customization patch: $(basename "${extra_patch}")"
    git -C "${SOURCE_DIR}" apply --check "${extra_patch}"
    git -C "${SOURCE_DIR}" apply "${extra_patch}"
  done
fi

echo "[2/5] Installing locked build dependencies without lifecycle scripts..."
(cd "${SOURCE_DIR}" && npm ci --ignore-scripts)
echo "[3/5] Hydrating compile-only Pi model inputs and building the trimmed bundle..."
(cd "${SOURCE_DIR}" && npm --prefix packages/ai run hydrate-model-data)
(cd "${SOURCE_DIR}" && npm run build:offline)

echo "[4/5] Fetching and verifying the pinned official Node runtime..."
curl --fail --location --silent --show-error "${NODE_URL}" --output "${NODE_TAR}"
printf '%s  %s\n' "${NODE_SHA256}" "${NODE_TAR}" | shasum -a 256 --check --status || {
  echo "Node.js runtime checksum mismatch" >&2
  exit 1
}
mkdir -p "${BUILD_TMP}/node"
tar -xzf "${NODE_TAR}" --strip-components 1 -C "${BUILD_TMP}/node"

echo "[5/5] Staging Pi, assets, notices, and Node into ${OUTPUT_DIR}..."
rm -rf "${STAGE_DIR}"
mkdir -p "${STAGE_DIR}/dist/modes/interactive" "${STAGE_DIR}/dist/core" "${STAGE_DIR}/node/bin"
cp -R "${SOURCE_DIR}/packages/coding-agent/dist/bundle" "${STAGE_DIR}/dist/bundle"
cp -R "${SOURCE_DIR}/packages/coding-agent/dist/modes/interactive/theme" "${STAGE_DIR}/dist/modes/interactive/theme"
cp -R "${SOURCE_DIR}/packages/coding-agent/dist/modes/interactive/assets" "${STAGE_DIR}/dist/modes/interactive/assets"
cp -R "${SOURCE_DIR}/packages/coding-agent/dist/core/export-html" "${STAGE_DIR}/dist/core/export-html"
cp "${BUILD_TMP}/node/bin/node" "${STAGE_DIR}/node/bin/node"
strip -S -x "${STAGE_DIR}/node/bin/node"
codesign --force --sign - --identifier "ai.aether.flash.pi.node" "${STAGE_DIR}/node/bin/node"
FD_BIN="${AETHER_FLASH_FD_BIN:-$(command -v fd 2>/dev/null || echo /opt/homebrew/bin/fd)}"
if [[ -x "${FD_BIN}" ]]; then
  cp -L "${FD_BIN}" "${STAGE_DIR}/node/bin/fd"
  chmod +x "${STAGE_DIR}/node/bin/fd"
  codesign --force --sign - --identifier "ai.aether.flash.pi.fd" "${STAGE_DIR}/node/bin/fd"
fi
cp "${SOURCE_DIR}/LICENSE" "${STAGE_DIR}/LICENSE.pi"
cp "${BUILD_TMP}/node/LICENSE" "${STAGE_DIR}/LICENSE.node"
cat > "${STAGE_DIR}/package.json" <<EOF
{
  "name": "aether-pi",
  "version": "${VERSION}",
  "type": "module",
  "piConfig": { "name": "Aether Pi", "configDir": ".aether-pi" }
}
EOF
"${STAGE_DIR}/node/bin/node" --version | grep -Fx "v${NODE_VERSION}" >/dev/null
codesign --verify --strict "${STAGE_DIR}/node/bin/node"
# Verify Aether Pi branding and /cd command were compiled into the bundle and upstream onboarding copy is replaced.
grep -rq "Aether Pi runs locally through Aether Flash. Use /cd <path>" "${STAGE_DIR}/dist/bundle" || {
  echo "ERROR: Aether Pi header branding / /cd announcement missing from compiled bundle" >&2
  exit 1
}
grep -rq "Changed directory to" "${STAGE_DIR}/dist/bundle" || {
  echo "ERROR: Aether Pi /cd command handler missing from compiled bundle" >&2
  exit 1
}
if grep -rq "Ask it how to use or extend Pi" "${STAGE_DIR}/dist/bundle"; then
  echo "ERROR: Uncustomized upstream Pi onboarding text still present in bundle" >&2
  exit 1
fi
SMOKE_DIR="${BUILD_TMP}/aether-pi-smoke"
mkdir -p "${SMOKE_DIR}"
python3 - "${STAGE_DIR}" "${SMOKE_DIR}" <<'PY'
import os, subprocess, sys
stage, smoke = sys.argv[1], sys.argv[2]
env = os.environ.copy()
env["PATH"] = f"{stage}/node/bin:" + env.get("PATH", "")
env["AETHER PI_CODING_AGENT_DIR"] = smoke
env["PI_CODING_AGENT_DIR"] = smoke
env["PI_OFFLINE"] = "1"
r = subprocess.run(
    [f"{stage}/node/bin/node", f"{stage}/dist/bundle/cli.js", "--no-skills", "--no-extensions", "--no-mcp", "--help"],
    env=env, capture_output=True, text=True, check=True,
)
assert "Aether Pi -" in r.stdout, f"Expected Aether Pi in --help, got: {r.stdout[:200]}"
assert "Skill warnings" not in r.stderr and "fd not found" not in r.stderr, f"Unexpected warnings: {r.stderr}"
print("Aether Pi branding & zero-warning smoke check PASSED.")
PY
mkdir -p "$(dirname "${OUTPUT_DIR}")"
rm -rf "${OUTPUT_DIR}"
mv "${STAGE_DIR}" "${OUTPUT_DIR}"
du -sh "${OUTPUT_DIR}"
echo "Pi runtime ready: ${OUTPUT_DIR}"
