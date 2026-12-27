#!/usr/bin/env bash
# Publish a macOS Aether Flash DMG and Sparkle 2 appcast to Cloudflare R2.
#
# Usage:
#   aether-flash/scripts/publish-flash-update.sh                  # publishes current VERSION
#   AETHER_FLASH_DRY_RUN=1 aether-flash/scripts/publish-flash-update.sh
#
# Optional env:
#   AETHER_FLASH_VERSION=0.6.0
#   AETHER_FLASH_ARCH=arm64
#   AETHER_FLASH_DMG=aether-flash/packaging/macos/build/Aether-Flash-0.6.0-arm64.dmg
#   AETHER_FLASH_APP="aether-flash/packaging/macos/build/Aether Flash.app"
#   AETHER_FLASH_R2_BUCKET=ufrik-aether-flash
#   AETHER_FLASH_UPDATE_PREFIX=app/macos
#   AETHER_FLASH_PUBLIC_BASE_URL=https://flash-models.deivid.ws
#   AETHER_FLASH_SIGN_UPDATE=1
#   SPARKLE_FLASH_ED_KEY_FILE=~/.sparkle_flash_ed25519_private_key
#
# Uploads via rclone (if `r2:` remote is configured) or AWS S3 CLI / R2 credentials.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_DIR="${AETHER_FLASH_BUILD_DIR:-${ROOT_DIR}/packaging/macos/build}"

VERSION="${AETHER_FLASH_VERSION:-$("${ROOT_DIR}/scripts/version.sh" get)}"
ARCH="${AETHER_FLASH_ARCH:-arm64}"
DMG="${AETHER_FLASH_DMG:-${BUILD_DIR}/Aether-Flash-${VERSION}-${ARCH}.dmg}"
APP="${AETHER_FLASH_APP:-${BUILD_DIR}/Aether Flash.app}"
INFO_PLIST="${APP}/Contents/Info.plist"
BUCKET="${AETHER_FLASH_R2_BUCKET:-ufrik-aether-flash}"
R2_REMOTE="${AETHER_FLASH_R2_REMOTE:-r2:${BUCKET}}"
PREFIX="${AETHER_FLASH_UPDATE_PREFIX:-app/macos}"
PUBLIC_BASE="${AETHER_FLASH_PUBLIC_BASE_URL:-https://flash-models.deivid.ws}"
DRY_RUN="${AETHER_FLASH_DRY_RUN:-0}"
SIGN_UPDATE="${AETHER_FLASH_SIGN_UPDATE:-1}"
MIN_SYSTEM_VERSION="${AETHER_FLASH_MIN_SYSTEM_VERSION:-26.4}"

SIGN_TOOL="${SPARKLE_SIGN_UPDATE:-${ROOT_DIR}/desktop/.build/artifacts/sparkle/Sparkle/bin/sign_update}"
if [[ -z "${SPARKLE_FLASH_ED_KEY_FILE:-}" && -f "${HOME}/.sparkle_flash_ed25519_private_key" ]]; then
  SPARKLE_FLASH_ED_KEY_FILE="${HOME}/.sparkle_flash_ed25519_private_key"
fi

APPCAST_DIR="${BUILD_DIR}/update-feed"
APPCAST="${APPCAST_DIR}/appcast.xml"

[[ -f "${DMG}" ]] || { echo "DMG not found: ${DMG}" >&2; exit 1; }
[[ -f "${INFO_PLIST}" ]] || { echo "Built app Info.plist not found: ${INFO_PLIST}" >&2; exit 1; }

APP_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "${INFO_PLIST}")"
APP_BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "${INFO_PLIST}")"
APP_PUBLIC_KEY="$(/usr/libexec/PlistBuddy -c 'Print :SUPublicEDKey' "${INFO_PLIST}" 2>/dev/null || true)"

if [[ "${APP_VERSION}" != "${VERSION}" ]]; then
  echo "Version mismatch: VERSION=${VERSION} but Info.plist CFBundleShortVersionString=${APP_VERSION}" >&2
  exit 1
fi

mkdir -p "${APPCAST_DIR}"

LENGTH="$(stat -f%z "${DMG}")"
SHA256="$(shasum -a 256 "${DMG}" | awk '{print $1}')"
PUB_DATE="$(date -u '+%a, %d %b %Y %H:%M:%S +0000')"

VERSIONED_NAME="Aether-Flash-${VERSION}-${ARCH}.dmg"
LATEST_NAME="Aether-Flash-latest-${ARCH}.dmg"
VERSIONED_PATH="${PREFIX}/${ARCH}/${VERSION}/${VERSIONED_NAME}"
LATEST_PATH="${PREFIX}/${ARCH}/latest/${LATEST_NAME}"
VERSIONED_URL="${PUBLIC_BASE}/${VERSIONED_PATH}"
FEED_URL="${PUBLIC_BASE}/${PREFIX}/appcast.xml"

SIGNATURE_ATTRS=""
LENGTH_ATTR="length=\"${LENGTH}\""
if [[ "${SIGN_UPDATE}" == "1" ]]; then
  if [[ -z "${APP_PUBLIC_KEY}" || "${APP_PUBLIC_KEY}" == "@SPARKLE_PUBLIC_ED_KEY@" ]]; then
    echo "Built app has no SUPublicEDKey in Info.plist; generate ~/.sparkle_flash_ed25519_public_key and rebuild first." >&2
    exit 1
  fi
  if [[ ! -x "${SIGN_TOOL}" ]]; then
    echo "Sparkle sign_update not found or not executable: ${SIGN_TOOL}" >&2
    exit 1
  fi
  if [[ -n "${SPARKLE_FLASH_ED_KEY_FILE:-}" && -f "${SPARKLE_FLASH_ED_KEY_FILE}" ]]; then
    SIGNATURE_ATTRS="$("${SIGN_TOOL}" --ed-key-file "${SPARKLE_FLASH_ED_KEY_FILE}" "${DMG}")"
  else
    SIGNATURE_ATTRS="$("${SIGN_TOOL}" "${DMG}")"
  fi
  LENGTH_ATTR=""
fi

cat > "${APPCAST}" <<EOF
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" xmlns:dc="http://purl.org/dc/elements/1.1/">
  <channel>
    <title>Aether Flash Updates</title>
    <link>${FEED_URL}</link>
    <description>Signed macOS updates for Aether Flash</description>
    <language>en</language>
    <item>
      <title>Aether Flash ${VERSION}</title>
      <pubDate>${PUB_DATE}</pubDate>
      <sparkle:version>${APP_BUILD}</sparkle:version>
      <sparkle:shortVersionString>${VERSION}</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>${MIN_SYSTEM_VERSION}</sparkle:minimumSystemVersion>
      <enclosure
        url="${VERSIONED_URL}"
        type="application/octet-stream"
        ${LENGTH_ATTR}
        ${SIGNATURE_ATTRS}
      />
    </item>
  </channel>
</rss>
EOF

echo "Generated appcast: ${APPCAST}"
echo "  version: ${VERSION} (build ${APP_BUILD})"
echo "  dmg:     ${VERSIONED_NAME} (${LENGTH} bytes, sha256=${SHA256})"
echo "  feed:    ${FEED_URL}"

if [[ "${DRY_RUN}" == "1" ]]; then
  echo "DRY RUN: skipping R2 upload."
  exit 0
fi

R2_SCRIPT="${AETHER_FLASH_R2_SCRIPT:-${HOME}/.agents/skills/cloudflare-expert/scripts/r2.sh}"
if [[ -x "${R2_SCRIPT}" ]]; then
  "${R2_SCRIPT}" put "${BUCKET}" "${VERSIONED_PATH}" "${DMG}"
  "${R2_SCRIPT}" put "${BUCKET}" "${LATEST_PATH}" "${DMG}"
  "${R2_SCRIPT}" put "${BUCKET}" "${PREFIX}/appcast.xml" "${APPCAST}"
elif command -v rclone >/dev/null 2>&1; then
  rclone copyto --progress "${DMG}" "${R2_REMOTE}/${VERSIONED_PATH}"
  rclone copyto --progress "${DMG}" "${R2_REMOTE}/${LATEST_PATH}"
  rclone copyto --header-upload "Cache-Control: no-cache, max-age=60" "${APPCAST}" "${R2_REMOTE}/${PREFIX}/appcast.xml"
else
  echo "Neither cloudflare-expert/scripts/r2.sh nor rclone found to upload ${APPCAST} and ${DMG}." >&2
  exit 1
fi

echo "Published Aether Flash ${VERSION} to ${FEED_URL}"
