# Security Policy

## Security Model

Aether Flash is designed for safe, local-first execution on macOS:

- **Loopback by default:** The local router and Splash engine bind exclusively to `127.0.0.1` on an internally managed port recorded in `~/Library/Application Support/Aether Flash/runtime.json` (`0600`).
- **Opt-in LAN inference only:** Enabling **Allow LAN connections** starts a separate `0.0.0.0` listener that exposes **only** authenticated `/v1/*` inference and `/health`. All management, settings, key, and model-download routes (`/api/*`) remain strictly loopback-only.
- **Scoped `0600` keys:** Admin and per-agent inference keys (`sk-flash-...`) are stored with owner-only `0600` permissions in `~/Library/Application Support/Aether Flash/` and are never written to shell profiles (`.zshrc`/`.bashrc`) or shell history.
- **Isolated Aether Pi home:** Bundled Aether Pi runs inside `~/Library/Application Support/Aether Flash/aether-pi/` with cloud API keys stripped and `--no-skills --skill <bundled-skill>` so it does not scan or modify your personal `~/.pi` or `~/.agents` directories.
- **Signed updates:** macOS app updates use **Sparkle 2** with Ed25519 signature verification (`SUPublicEDKey`).
- **No prompt/response retention:** SQLite usage telemetry records metadata (tokens, latency, TTFT, `tok/s`, client, model) and never stores prompt or response bodies.

## Reporting a Vulnerability

Please report security issues privately via GitHub Security Advisories on this repository rather than opening a public issue. Include reproduction steps, affected version (`VERSION`), and macOS / chip details.
