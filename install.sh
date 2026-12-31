#!/bin/sh
# Aether Flash one-line macOS installer (Apple Silicon)
# Usage:
#   curl -fsSL https://raw.githubusercontent.com/d-ufrik/aether-flash/main/install.sh | sh
set -eu

R2_URL="https://flash-models.deivid.ws/app/macos/arm64/latest/Aether-Flash-latest-arm64.dmg"
GH_API_LATEST="https://api.github.com/repos/d-ufrik/aether-flash/releases/latest"
INSTALL_DIR="${AETHER_FLASH_INSTALL_DIR:-/Applications}"
APP_NAME="Aether Flash.app"
DEST_APP="${INSTALL_DIR}/${APP_NAME}"

say()  { printf "\033[1;33m⚡\033[0m %s\n" "$1"; }
ok()   { printf "\033[1;32m✓\033[0m %s\n" "$1"; }
fail() { printf "\033[1;31m✗\033[0m %s\n" "$1" >&2; exit 1; }

# 1. Platform check
OS="$(uname -s)"
ARCH="$(uname -m)"
[ "$OS" = "Darwin" ] || fail "Aether Flash requires macOS (detected: $OS)."
[ "$ARCH" = "arm64" ] || fail "Aether Flash requires an Apple Silicon Mac (M1 or newer; detected: $ARCH)."

TMP_DIR="$(mktemp -d /tmp/aether-flash-install.XXXXXX)"
DMG_PATH="${TMP_DIR}/Aether-Flash-latest-arm64.dmg"
MOUNT_DIR="${TMP_DIR}/mnt"

cleanup() {
  if [ -d "$MOUNT_DIR" ]; then
    hdiutil detach "$MOUNT_DIR" -quiet 2>/dev/null || hdiutil detach "$MOUNT_DIR" -force -quiet 2>/dev/null || true
  fi
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT INT TERM

# 2. Download latest DMG (R2 CDN primary, dynamic GitHub Releases fallback)
say "Downloading Aether Flash for Apple Silicon..."
if ! curl -fL --progress-bar "$R2_URL" -o "$DMG_PATH" 2>/dev/null; then
  say "Primary mirror unavailable, resolving latest release on GitHub..."
  GH_URL="$(curl -fsSL "$GH_API_LATEST" | grep -oE 'https://github\.com/d-ufrik/aether-flash/releases/download/[^"]+Aether-Flash-[0-9]+\.[0-9]+\.[0-9]+-arm64\.dmg' | head -n 1 || true)"
  [ -n "$GH_URL" ] || fail "Could not resolve latest Aether Flash DMG URL on GitHub."
  curl -fL --progress-bar "$GH_URL" -o "$DMG_PATH" || fail "Failed to download Aether Flash DMG."
fi

# 3. Verify & mount DMG
say "Verifying disk image..."
hdiutil verify "$DMG_PATH" >/dev/null || fail "DMG checksum verification failed."
mkdir -p "$MOUNT_DIR"
hdiutil attach "$DMG_PATH" -nobrowse -readonly -mountpoint "$MOUNT_DIR" >/dev/null || fail "Failed to mount DMG."
[ -d "${MOUNT_DIR}/${APP_NAME}" ] || fail "Mounted DMG does not contain ${APP_NAME}."

# 4. Stop any running instance and install cleanly
if pgrep -f "${APP_NAME}/Contents/MacOS/AetherFlashApp" >/dev/null 2>&1; then
  say "Stopping running Aether Flash instance..."
  pkill -f "${APP_NAME}/Contents/MacOS/AetherFlashApp" 2>/dev/null || true
  sleep 1
fi

say "Installing to ${DEST_APP}..."
rm -rf "$DEST_APP"
cp -R "${MOUNT_DIR}/${APP_NAME}" "$DEST_APP"
xattr -dr com.apple.quarantine "$DEST_APP" 2>/dev/null || true

VERSION="$(defaults read "${DEST_APP}/Contents/Info" CFBundleShortVersionString 2>/dev/null || echo "latest")"
ok "Installed Aether Flash v${VERSION} to ${DEST_APP}"

# 5. Launch
say "Launching Aether Flash..."
open -a "$DEST_APP"

printf "\n"
ok "Done! Look for the ⚡ icon in your macOS menu bar."
printf "   Tip: Enable the \033[1maether-flash\033[0m shell command in Settings -> Terminal CLI\n"
printf "   to run: aether-flash codex | claude | opencode | hermes | aether-pi\n"
