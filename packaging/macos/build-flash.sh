#!/usr/bin/env bash
# Isolated, local-only Aether Flash macOS app & styled DMG builder.
# Produces:
#   aether-flash/packaging/macos/build/Aether Flash.app (ai.aether.flash)
#   aether-flash/packaging/macos/build/Aether-Flash-<version>-arm64.dmg (with --dmg)
# Never publishes, never modifies Aether.app, and never touches Aether X or Desktop.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
"${ROOT_DIR}/scripts/version.sh" check
VERSION="${AETHER_FLASH_VERSION:-$("${ROOT_DIR}/scripts/version.sh" get)}"
[[ "${VERSION}" =~ ^0\.[0-9]+\.[0-9]+$ ]] || {
  echo "Invalid Aether Flash version '${VERSION}' (expected 0.X.Y; see docs/VERSIONING.md)" >&2
  exit 1
}
BUILD_DMG=0
for arg in "$@"; do
  case "$arg" in
    --dmg) BUILD_DMG=1 ;;
    *) echo "Unknown option: $arg" >&2; exit 1 ;;
  esac
done

OUT_DIR="${AETHER_FLASH_BUILD_DIR:-${ROOT_DIR}/packaging/macos/build}"
APP_BUNDLE="${OUT_DIR}/Aether Flash.app"
BG_PNG="${OUT_DIR}/dmg-background.png"
ICNS="${ROOT_DIR}/packaging/macos/assets/AppIcon.icns"
M1_ARCHIVE="${AETHER_FLASH_SPLASH_M1_ARCHIVE:-${ROOT_DIR}/engines/artifacts/splash-m1-m2-1.9.1-m1.tar.gz}"
M3_ARCHIVE="${AETHER_FLASH_SPLASH_M3_ARCHIVE:-${ROOT_DIR}/engines/artifacts/splash-m3-plus-1.9.1.tar.gz}"
PI_PACKAGE="${AETHER_FLASH_PI_PACKAGE_DIR:-${ROOT_DIR}/agents/pi/build/package}"

verify_runtime_archive() {
  local archive="$1" expected="$2" actual
  [[ -f "$archive" ]] || { echo "Missing bundled Splash runtime: $archive" >&2; exit 1; }
  actual="$(shasum -a 256 "$archive" | awk '{print $1}')"
  [[ "$actual" == "$expected" ]] || { echo "Splash runtime checksum mismatch: $archive" >&2; exit 1; }
}

verify_runtime_archive "$M1_ARCHIVE" '9d12028bcb455cd5c3fda364be2c904c10576499db23e9bd368026b5da3b1289'
verify_runtime_archive "$M3_ARCHIVE" '67166819ab453bf2ffa222d77ff50bfbe1e08e7b7c54a100a3606fe1c158df94'

if [[ ! -x "${PI_PACKAGE}/node/bin/node" || ! -f "${PI_PACKAGE}/dist/bundle/cli.js" ]]; then
  echo "Bundled Pi runtime is missing; building it from the pinned Flash Pi recipe..."
  "${ROOT_DIR}/agents/pi/build-pi.sh"
  PI_PACKAGE="${ROOT_DIR}/agents/pi/build/package"
fi
[[ -x "${PI_PACKAGE}/node/bin/node" && -f "${PI_PACKAGE}/dist/bundle/cli.js" ]] || {
  echo "Incomplete bundled Pi runtime: ${PI_PACKAGE}" >&2; exit 1;
}

mkdir -p "${OUT_DIR}"

echo "[1/4] Preparing the Flash icon and generating the DMG background..."
CLANG_MODULE_CACHE_PATH=/tmp/flash-clang-cache \
SWIFT_MODULECACHE_PATH=/tmp/flash-swift-cache \
swift "${ROOT_DIR}/packaging/macos/make-assets.swift" "${BG_PNG}"
[[ -s "${ICNS}" ]] || { echo "Missing Flash ICNS asset: ${ICNS}" >&2; exit 1; }

echo "[2/4] Building Rust router and CLI (offline release)..."
(cd "${ROOT_DIR}/router" && cargo build --offline --release)

echo "[3/4] Building native macOS menu bar app (release)..."
(
  cd "${ROOT_DIR}/desktop"
  CLANG_MODULE_CACHE_PATH=/tmp/flash-clang-cache \
  SWIFT_MODULECACHE_PATH=/tmp/flash-swift-cache \
  swift build --disable-sandbox --cache-path /tmp/flash-spm-cache -c release
)

echo "[4/4] Staging Aether Flash.app (ai.aether.flash, version ${VERSION})..."
rm -rf "${APP_BUNDLE}"
mkdir -p "${APP_BUNDLE}/Contents/MacOS" "${APP_BUNDLE}/Contents/Resources" "${APP_BUNDLE}/Contents/Frameworks"

cp "${ROOT_DIR}/desktop/.build/release/AetherFlashApp" "${APP_BUNDLE}/Contents/MacOS/AetherFlashApp"
install_name_tool -add_rpath "@executable_path/../Frameworks" "${APP_BUNDLE}/Contents/MacOS/AetherFlashApp" 2>/dev/null || true

SPARKLE_SRC="${ROOT_DIR}/desktop/.build/release/Sparkle.framework"
if [[ ! -d "${SPARKLE_SRC}" ]]; then
  SPARKLE_SRC="${ROOT_DIR}/desktop/.build/arm64-apple-macosx/release/Sparkle.framework"
fi
if [[ -d "${SPARKLE_SRC}" ]]; then
  rm -rf "${APP_BUNDLE}/Contents/Frameworks/Sparkle.framework"
  ditto "${SPARKLE_SRC}" "${APP_BUNDLE}/Contents/Frameworks/Sparkle.framework"
else
  echo "WARNING: Sparkle.framework not found under ${ROOT_DIR}/desktop/.build/ — auto-update will be unavailable" >&2
fi

cp "${ROOT_DIR}/router/target/release/aether-flash-router" "${APP_BUNDLE}/Contents/MacOS/aether-flash-router"
cp "${ROOT_DIR}/router/target/release/aether-flash" "${APP_BUNDLE}/Contents/MacOS/aether-flash"
cp "${ICNS}" "${APP_BUNDLE}/Contents/Resources/AppIcon.icns"
mkdir -p "${APP_BUNDLE}/Contents/Resources/engines/splash-m1-m2" "${APP_BUNDLE}/Contents/Resources/engines/splash-m3-plus"
tar -xzf "$M1_ARCHIVE" --strip-components 1 -C "${APP_BUNDLE}/Contents/Resources/engines/splash-m1-m2"
tar -xzf "$M3_ARCHIVE" --strip-components 1 -C "${APP_BUNDLE}/Contents/Resources/engines/splash-m3-plus"
for task_track in splash-m1-m2 splash-m3-plus; do
  task_runtime="${APP_BUNDLE}/Contents/Resources/engines/${task_track}"
  [[ -f "${task_runtime}/release.json" && -x "${task_runtime}/python/bin/python3" && -f "${task_runtime}/install/launcher.py" ]] || {
    echo "Incomplete bundled Splash runtime: ${task_track}" >&2; exit 1;
  }
done
echo "Sharing identical pinned Splash Python dependencies when compatible..."
python3 "${ROOT_DIR}/packaging/macos/share-python-packages.py" "${APP_BUNDLE}/Contents/Resources"
cp -R "${PI_PACKAGE}" "${APP_BUNDLE}/Contents/Resources/pi"
if [[ -d "${ROOT_DIR}/skills/aether-flash" ]]; then
  mkdir -p "${APP_BUNDLE}/Contents/Resources/pi/skills"
  cp -R "${ROOT_DIR}/skills/aether-flash" "${APP_BUNDLE}/Contents/Resources/pi/skills/aether-flash"
  chmod +x "${APP_BUNDLE}/Contents/Resources/pi/skills/aether-flash/scripts/flash_ctl.py"
fi
if [[ -d "${ROOT_DIR}/skills/aether-flash-delegate" ]]; then
  mkdir -p "${APP_BUNDLE}/Contents/Resources/skills"
  cp -R "${ROOT_DIR}/skills/aether-flash-delegate" "${APP_BUNDLE}/Contents/Resources/skills/aether-flash-delegate"
  chmod +x "${APP_BUNDLE}/Contents/Resources/skills/aether-flash-delegate/scripts/"*.py
fi
# Brand the bundled Pi runtime deeply as "Aether Pi" with isolated .aether-pi config dir.
cat > "${APP_BUNDLE}/Contents/Resources/pi/package.json" <<'PIEOF'
{
  "name": "aether-pi",
  "version": "1.10.0",
  "type": "module",
  "piConfig": { "name": "Aether Pi", "configDir": ".aether-pi" }
}
PIEOF
# Bundle arm64 fd binary if not already staged by build-pi.sh.
if [[ ! -x "${APP_BUNDLE}/Contents/Resources/pi/node/bin/fd" ]]; then
  FD_BIN="${AETHER_FLASH_FD_BIN:-$(command -v fd 2>/dev/null || echo /opt/homebrew/bin/fd)}"
  if [[ -x "${FD_BIN}" ]]; then
    cp -L "${FD_BIN}" "${APP_BUNDLE}/Contents/Resources/pi/node/bin/fd"
    chmod 755 "${APP_BUNDLE}/Contents/Resources/pi/node/bin/fd"
  fi
fi
"${APP_BUNDLE}/Contents/Resources/pi/node/bin/node" --version | grep -Fx 'v22.23.3' >/dev/null
codesign --verify --strict "${APP_BUNDLE}/Contents/Resources/pi/node/bin/node"
chmod +x "${APP_BUNDLE}/Contents/MacOS/"*

UPDATE_FEED_URL="${AETHER_FLASH_UPDATE_FEED_URL:-https://flash-models.deivid.ws/app/macos/appcast.xml}"
SPARKLE_PUBLIC_KEY="${AETHER_FLASH_SPARKLE_PUBLIC_ED_KEY:-}"
SPARKLE_PUBLIC_KEY_FILE="${AETHER_FLASH_SPARKLE_PUBLIC_ED_KEY_FILE:-${HOME}/.sparkle_flash_ed25519_public_key}"
if [[ -z "${SPARKLE_PUBLIC_KEY}" && -f "${SPARKLE_PUBLIC_KEY_FILE}" ]]; then
  SPARKLE_PUBLIC_KEY="$(tr -d '[:space:]' < "${SPARKLE_PUBLIC_KEY_FILE}")"
fi

cat > "${APP_BUNDLE}/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleExecutable</key>
  <string>AetherFlashApp</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundleIdentifier</key>
  <string>ai.aether.flash</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>Aether Flash</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>${VERSION}</string>
  <key>CFBundleVersion</key>
  <string>${VERSION}</string>
  <key>LSMinimumSystemVersion</key>
  <string>26.4</string>
  <key>NSLocalNetworkUsageDescription</key>
  <string>Aether Flash uses the local network to discover and pair with other Aether Flash Macs on your LAN.</string>
  <key>NSBonjourServices</key>
  <array>
    <string>_aether-flash._tcp</string>
  </array>
  <key>SUFeedURL</key>
  <string>${UPDATE_FEED_URL}</string>
  <key>SUPublicEDKey</key>
  <string>${SPARKLE_PUBLIC_KEY}</string>
  <key>SUEnableAutomaticChecks</key>
  <true/>
  <key>SUScheduledCheckInterval</key>
  <integer>3600</integer>
</dict>
</plist>
EOF

# Ad-hoc codesign nested binaries and bundle with stable Flash identifier.
codesign --force --sign - --identifier "ai.aether.flash.router" "${APP_BUNDLE}/Contents/MacOS/aether-flash-router"
codesign --force --sign - --identifier "ai.aether.flash.cli" "${APP_BUNDLE}/Contents/MacOS/aether-flash"
codesign --force --sign - --identifier "ai.aether.flash.pi.node" "${APP_BUNDLE}/Contents/Resources/pi/node/bin/node"
if [[ -x "${APP_BUNDLE}/Contents/Resources/pi/node/bin/fd" ]]; then
  codesign --force --sign - --identifier "ai.aether.flash.pi.fd" "${APP_BUNDLE}/Contents/Resources/pi/node/bin/fd"
fi
codesign --force --sign - --identifier "ai.aether.flash" "${APP_BUNDLE}"

echo "App bundle ready: ${APP_BUNDLE}"

if [[ "${BUILD_DMG}" -eq 1 ]]; then
  VOL_NAME="Aether Flash"
  RW_DMG="${OUT_DIR}/Aether-Flash-${VERSION}-arm64-rw.dmg"
  FINAL_DMG="${OUT_DIR}/Aether-Flash-${VERSION}-arm64.dmg"
  STAGE_DIR="$(mktemp -d /tmp/aether-flash-dmg-stage.XXXXXX)"
  MOUNT_DIR="/Volumes/${VOL_NAME}"

  trap 'rm -rf "${STAGE_DIR}" "${RW_DMG}"' EXIT

  cp -R "${APP_BUNDLE}" "${STAGE_DIR}/Aether Flash.app"
  ln -s /Applications "${STAGE_DIR}/Applications"
  mkdir -p "${STAGE_DIR}/.background"
  cp "${BG_PNG}" "${STAGE_DIR}/.background/background.png"

  rm -f "${RW_DMG}" "${FINAL_DMG}"
  hdiutil create -volname "${VOL_NAME}" -srcfolder "${STAGE_DIR}" -ov -format UDRW -fs HFS+ "${RW_DMG}"

  ATTACH_DEV="$(hdiutil attach "${RW_DMG}" -readwrite -noverify -noautoopen -mountpoint "${MOUNT_DIR}" | awk 'NR==1 {print $1}')"
  [[ -n "${ATTACH_DEV}" ]] || { echo "Failed to attach ${RW_DMG}" >&2; exit 1; }

  # Style Finder window (540x380, centered icons, no sidebar/toolbar).
  if osascript <<APPLESCRIPT
with timeout of 15 seconds
delay 2
tell application "Finder"
  tell disk "${VOL_NAME}"
    open
    set current view of container window to icon view
    set toolbar visible of container window to false
    set statusbar visible of container window to false
    set the bounds of container window to {200, 140, 740, 520}
    set viewOptions to the icon view options of container window
    set arrangement of viewOptions to not arranged
    set icon size of viewOptions to 96
    set background picture of viewOptions to file ".background:background.png"
    set position of item "Aether Flash.app" of container window to {150, 200}
    set position of item "Applications" of container window to {390, 200}
    close
    open
    update without registering applications
    delay 2
    close
  end tell
end tell
end timeout
APPLESCRIPT
  then
    echo "Finder DMG styling applied."
  else
    echo "WARNING: Finder AppleScript styling failed (headless session?)." >&2
  fi

  sync
  sleep 1
  hdiutil detach "${ATTACH_DEV}" -quiet || { sleep 2; hdiutil detach "${ATTACH_DEV}" -force; }
  hdiutil convert "${RW_DMG}" -format UDZO -imagekey zlib-level=9 -o "${FINAL_DMG}"
  hdiutil verify "${FINAL_DMG}"
  echo "DMG ready: ${FINAL_DMG}"
fi
