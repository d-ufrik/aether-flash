#!/usr/bin/env bash
# Fetch or build pinned Splash runtimes (splash-m1-m2 and splash-m3-plus)
# into engines/artifacts/ for Aether Flash packaging.
#
# Modes:
#   1. Prebuilt download (default if AETHER_FLASH_SPLASH_BASE_URL is set):
#      Downloads the pinned tarballs and verifies exact SHA-256 checksums.
#   2. Source checkout (--from-source):
#      Clones the pinned upstream Splash commits (paperniuk/splash for M1/M2
#      and incoai/splash for M3+) so contributors and CI can build runtimes
#      reproducibly without vendoring Splash into this repository.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT_DIR="${AETHER_FLASH_SPLASH_OUT_DIR:-${SCRIPT_DIR}/artifacts}"

M1_REPO="https://github.com/paperniuk/splash.git"
M1_COMMIT="4d7c15be9d0fbc944912f175c8495c55a001997d"
M1_ARCHIVE="splash-m1-m2-1.9.1-m1.tar.gz"
M1_SHA256="9d12028bcb455cd5c3fda364be2c904c10576499db23e9bd368026b5da3b1289"

M3_REPO="https://github.com/incoai/splash.git"
M3_COMMIT="4250b8664936b2cfb21d556bea517c9dfe1961a8"
M3_ARCHIVE="splash-m3-plus-1.9.1.tar.gz"
M3_SHA256="67166819ab453bf2ffa222d77ff50bfbe1e08e7b7c54a100a3606fe1c158df94"

MODE="fetch"
if [[ "${1:-}" == "--from-source" ]]; then
  MODE="source"
fi

mkdir -p "${OUT_DIR}"

verify_sha256() {
  local file="$1" expected="$2" actual
  actual="$(shasum -a 256 "${file}" | awk '{print $1}')"
  if [[ "${actual}" != "${expected}" ]]; then
    echo "ERROR: SHA-256 mismatch for ${file}: expected ${expected}, got ${actual}" >&2
    rm -f "${file}"
    exit 1
  fi
}

fetch_archive() {
  local name="$1" sha="$2"
  local dest="${OUT_DIR}/${name}"
  if [[ -f "${dest}" ]]; then
    verify_sha256 "${dest}" "${sha}"
    echo "OK: ${name} already present and verified."
    return 0
  fi
  local base_url="${AETHER_FLASH_SPLASH_BASE_URL:-}"
  if [[ -z "${base_url}" ]]; then
    echo "Missing ${dest}." >&2
    echo "Set AETHER_FLASH_SPLASH_BASE_URL to download verified archives, or pass --from-source to build from pinned upstream Splash commits." >&2
    exit 1
  fi
  echo "Downloading ${name} from ${base_url}/${name}..."
  curl --fail --location --silent --show-error "${base_url}/${name}" --output "${dest}.part"
  verify_sha256 "${dest}.part" "${sha}"
  mv "${dest}.part" "${dest}"
  echo "Verified ${dest}"
}

build_from_source() {
  local track="$1" repo="$2" commit="$3" archive="$4"
  local tmp
  tmp="$(mktemp -d /tmp/aether-flash-splash.XXXXXX)"
  trap 'rm -rf "${tmp}"' RETURN
  echo "[${track}] Cloning pinned Splash (${commit})..."
  git clone --quiet "${repo}" "${tmp}/src"
  git -C "${tmp}/src" checkout --quiet "${commit}"
  echo "[${track}] Building Splash runtime via upstream Makefile..."
  (cd "${tmp}/src" && make)
  if [[ -d "${tmp}/src/dist" ]]; then
    tar -czf "${OUT_DIR}/${archive}" -C "${tmp}/src/dist" .
    echo "[${track}] Packaged ${OUT_DIR}/${archive}"
  else
    echo "[${track}] Build completed in ${tmp}/src; inspect upstream dist output to package ${archive}." >&2
    exit 1
  fi
}

if [[ "${MODE}" == "source" ]]; then
  build_from_source "splash-m1-m2" "${M1_REPO}" "${M1_COMMIT}" "${M1_ARCHIVE}"
  build_from_source "splash-m3-plus" "${M3_REPO}" "${M3_COMMIT}" "${M3_ARCHIVE}"
else
  fetch_archive "${M1_ARCHIVE}" "${M1_SHA256}"
  fetch_archive "${M3_ARCHIVE}" "${M3_SHA256}"
fi
