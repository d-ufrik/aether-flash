# Contributing to Aether Flash

Thank you for your interest in contributing to **Aether Flash**.

## Repository Layout

- `router/` — Rust local OpenAI/Anthropic-compatible router, Splash process supervisor, SQLite usage/trace store, model downloader, and the `aether-flash` CLI launcher.
- `desktop/` — Native macOS SwiftUI + AppKit app (`Aether Flash.app`), menu bar telemetry popover, embedded `wterm` terminal, shell profile integration, and Sparkle 2 updater.
- `agents/pi/` — Pinned build recipe and customization patches for bundled **Aether Pi** (`build-pi.sh`, `patches/`).
- `engines/` — Pinned fetcher/builder (`build-splash.sh`) and update manifest schema for Splash M1/M2 and M3+ runtimes.
- `packaging/macos/` — App bundle and styled DMG builder (`build-flash.sh`).
- `skills/aether-flash/` — Portable Agent Skill (`SKILL.md` + `scripts/flash_ctl.py`) bundled in Aether Pi and copyable into any coding agent.
- `scripts/` — Version management (`version.sh`) and release/appcast helpers.

## Prerequisites (macOS Apple Silicon)

- macOS 26.4+ on Apple Silicon (M1 / M2 / M3 / M4, 16 GB+ unified memory)
- Rust toolchain (`cargo`, `clippy`)
- Xcode Command Line Tools (`swift`, `codesign`, `hdiutil`)
- Node.js 22.19+ (only needed when rebuilding bundled Aether Pi)
- Python 3.11+

## Development & Testing

```bash
# 1. Verify version alignment
./scripts/version.sh check

# 2. Run Rust router unit tests and clippy
cd router && cargo test && cargo clippy --all-targets -- -D warnings

# 3. Build the native macOS SwiftUI app
cd ../desktop && swift build -c release

# 4. (Optional) Rebuild bundled Aether Pi from pinned upstream + patches
./agents/pi/build-pi.sh

# 5. (Optional) Fetch or build pinned Splash runtimes
./engines/build-splash.sh --from-source

# 6. Package Aether Flash.app and styled DMG
./packaging/macos/build-flash.sh --dmg
```

## Guidelines

- **Zero hot-path cost:** Keep the inference relay path free of blocking DB queries or synchronous I/O.
- **No vendored upstream trees or model weights:** Pin upstream commits and verify SHA-256 hashes in build scripts rather than committing large binaries.
- **Clean tests:** Run `cargo test`, `cargo clippy --all-targets -- -D warnings`, and `swift build -c release` before opening a pull request.
