#!/usr/bin/env bash
# Canonical 0.X.Y version manager and CI/CD verifier for Aether Flash.
# Single source of truth: aether-flash/VERSION
#
# Usage:
#   aether-flash/scripts/version.sh get
#   aether-flash/scripts/version.sh check [--app <Aether Flash.app>] [--dmg <path.dmg>] [--tag <git-tag>]
#   aether-flash/scripts/version.sh bump <patch|minor>
#   aether-flash/scripts/version.sh set <0.X.Y>
#   aether-flash/scripts/version.sh ci-env

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FLASH_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
VERSION_FILE="$FLASH_ROOT/VERSION"
CARGO_TOML="$FLASH_ROOT/router/Cargo.toml"
SEMVER_RE='^0\.[0-9]+\.[0-9]+$'

validate_semver() {
  local v="$1"
  if [[ ! "$v" =~ $SEMVER_RE ]]; then
    echo "ERROR: Invalid Aether Flash version '$v' (must match 0.X.Y, e.g. 0.1.1)." >&2
    exit 1
  fi
}

read_version() {
  [[ -f "$VERSION_FILE" ]] || { echo "ERROR: Missing $VERSION_FILE" >&2; exit 1; }
  local v
  v="$(tr -d '[:space:]' < "$VERSION_FILE")"
  validate_semver "$v"
  printf '%s\n' "$v"
}

read_cargo_version() {
  [[ -f "$CARGO_TOML" ]] || { echo "ERROR: Missing $CARGO_TOML" >&2; exit 1; }
  python3 - "$CARGO_TOML" <<'PY'
import pathlib, re, sys
text = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
m = re.search(r'(?ms)^\[package\].*?^version\s*=\s*"([^"]+)"', text)
if not m:
    raise SystemExit(1)
print(m.group(1))
PY
}

write_version() {
  local next="$1"
  validate_semver "$next"
  printf '%s\n' "$next" > "$VERSION_FILE"
  python3 - "$CARGO_TOML" "$next" <<'PY'
import pathlib, re, sys
cargo = pathlib.Path(sys.argv[1])
ver = sys.argv[2]
text = cargo.read_text(encoding="utf-8")
updated, n = re.subn(
    r'(?ms)(^\[package\].*?^version\s*=\s*")[^"]+(")',
    rf'\g<1>{ver}\2',
    text,
    count=1,
)
if n != 1:
    raise SystemExit(f"ERROR: Could not update [package].version in {cargo}")
cargo.write_text(updated, encoding="utf-8")
PY
  echo "$next"
}

cmd="${1:-}"
shift || true

case "$cmd" in
  get)
    read_version
    ;;

  ci-env)
    v="$(read_version)"
    echo "FLASH_VERSION=$v"
    echo "FLASH_TAG=flash-v$v"
    echo "FLASH_DMG=Aether-Flash-$v-arm64.dmg"
    ;;

  set)
    [[ $# -eq 1 ]] || { echo "Usage: $0 set <0.X.Y>" >&2; exit 1; }
    write_version "$1"
    ;;

  bump)
    kind="${1:-}"
    v="$(read_version)"
    IFS='.' read -r major minor patch <<< "$v"
    case "$kind" in
      patch) next="${major}.${minor}.$((patch + 1))" ;;
      minor) next="${major}.$((minor + 1)).0" ;;
      *) echo "Usage: $0 bump <patch|minor>" >&2; exit 1 ;;
    esac
    write_version "$next"
    ;;

  check)
    v="$(read_version)"
    cargo_v="$(read_cargo_version)"
    if [[ "$cargo_v" != "$v" ]]; then
      echo "ERROR: Version mismatch: aether-flash/VERSION=$v vs router/Cargo.toml=$cargo_v" >&2
      echo "Run: aether-flash/scripts/version.sh set $v" >&2
      exit 1
    fi

    while [[ $# -gt 0 ]]; do
      case "$1" in
        --app)
          app_path="${2:-}"
          shift 2
          plist="$app_path/Contents/Info.plist"
          [[ -f "$plist" ]] || { echo "ERROR: Missing Info.plist at $plist" >&2; exit 1; }
          short_v="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist")"
          bundle_v="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$plist")"
          if [[ "$short_v" != "$v" || "$bundle_v" != "$v" ]]; then
            echo "ERROR: App Info.plist version ($short_v / $bundle_v) != VERSION ($v)" >&2
            exit 1
          fi
          ;;
        --dmg)
          dmg_path="${2:-}"
          shift 2
          expected="Aether-Flash-${v}-arm64.dmg"
          actual="$(basename "$dmg_path")"
          if [[ "$actual" != "$expected" ]]; then
            echo "ERROR: DMG filename '$actual' != expected '$expected'" >&2
            exit 1
          fi
          ;;
        --tag)
          tag="${2:-}"
          shift 2
          expected_tag="flash-v${v}"
          if [[ "$tag" != "$expected_tag" ]]; then
            echo "ERROR: Git tag '$tag' != expected '$expected_tag'" >&2
            exit 1
          fi
          ;;
        *)
          echo "Unknown check option: $1" >&2
          exit 1
          ;;
      esac
    done
    echo "OK: Aether Flash version $v verified across VERSION and router/Cargo.toml."
    ;;

  *)
    echo "Usage: $0 <get|check|bump patch|bump minor|set 0.X.Y|ci-env>" >&2
    exit 1
    ;;
esac
