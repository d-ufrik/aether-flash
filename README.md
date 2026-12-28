# Aether Flash

**Fast, zero-config local coding models on Apple Silicon — powered by Splash + DFlash2 speculative decoding.**

Aether Flash is a **native macOS desktop app** and local OpenAI/Anthropic-compatible router built for developers who want frontier-class local coding models (`Qwen4-35B-A3B` with DFlash2) running at **41–255+ tok/s** on any Apple Silicon Mac (M1 or newer, 16 GB+ unified memory) — with bundled **Aether Pi** and built-in integration for **Antigravity (`agy`)**, **Codex**, **Claude Code**, **OpenCode**, **Cursor**, and **Hermes**.

<p align="center">
  <img src="assets/flash-models.jpg" alt="Aether Flash — Models" width="340" />
  &nbsp;&nbsp;
  <img src="assets/flash-usage.jpg" alt="Aether Flash — Usage & Telemetry" width="340" />
</p>

---

## Download & Install

> Requires an **Apple Silicon Mac** (M1 or newer, **16 GB+ unified memory**) running **macOS 26.4+**.

### Option 1 — One-Line Installer (Recommended)

```bash
curl -fsSL https://raw.githubusercontent.com/d-ufrik/aether-flash/main/install.sh | sh
```

Verifies your Mac, downloads the latest signed DMG, checks its integrity, installs **Aether Flash.app** into `/Applications`, and launches it automatically.

### Option 2 — Direct `.dmg` Download

- **Direct DMG (Apple Silicon):** [Aether-Flash-latest-arm64.dmg](https://github.com/d-ufrik/aether-flash/releases/latest/download/Aether-Flash-latest-arm64.dmg)
- **All Releases & Checksums:** [GitHub Releases](https://github.com/d-ufrik/aether-flash/releases/latest)

1. Open `Aether-Flash-latest-arm64.dmg`.
2. Drag **Aether Flash** into **Applications**.
3. Open **Aether Flash** from Applications — pick your recommended model and click **Run Model**.

---

## Real-Time Speed Demos (1:1 Unedited)

Same 512-token Python CLI prompt (`todo.py` with `add`, `list`, `done`) recorded in **1:1 real time** against live Aether Flash instances:

### Apple M3 Ultra · 96 GB — `Qwen4-35B-A3B` (`Ora-3.5bpw + DFlash2`) — **255.2 tok/s** (`104 ms` TTFT)
![Aether Flash on Apple M3 Ultra 96 GB](assets/demos/flash-m3-ultra-96gb.gif)

### Apple M2 Max · 64 GB — `Qwen4-35B-A3B` (`Ora-3.5bpw + DFlash2`) — **92.7 tok/s** (`128 ms` TTFT)
![Aether Flash on Apple M2 Max 64 GB](assets/demos/flash-m2-max-64gb.gif)

### Apple M4 · 16 GB — `Qwen4-35B-A3B` (`Ora-2.6bpw + DFlash2`) — **80.0 tok/s** (`835 ms` TTFT)
![Aether Flash on Apple M4 16 GB](assets/demos/flash-m4-16gb.gif)

### Apple M2 · 16 GB — `Qwen4-35B-A3B` (`Ora-2.6bpw + DFlash2`) — **40.8 tok/s** (`1783 ms` TTFT)
![Aether Flash on Apple M2 16 GB](assets/demos/flash-m2-16gb.gif)

### Apple M1 · 16 GB — `Qwen4-35B-A3B` (`Ora-2.6bpw + DFlash2`) — **43.8 tok/s** (`1347 ms` TTFT)
![Aether Flash on Apple M1 16 GB](assets/demos/flash-m1-16gb.gif)

---

## Measured Hardware Benchmarks (Splash + DFlash2)

| Apple Silicon Mac | Unified RAM | Default Model + DFlash2 Draft | Context | Coding 384 tok | Structured Tool Call |
|---|---:|---|---:|---:|---|
| **Apple M3 Ultra** | 96 GB | `Qwen4-35B-A3B` (`Ora-3.5bpw`) | 256K | **160.9 tok/s** (`60 ms` TTFT) | **PASS** (`266.2 tok/s`) |
| **Apple M2 Max** | 64 GB | `Qwen4-35B-A3B` (`Ora-3.5bpw`) | 131K | **100.1 tok/s** (`111 ms` TTFT) | **PASS** (`167.9 tok/s`) |
| **Apple M4** | 16 GB | `Qwen4-35B-A3B` (`Ora-2.6bpw`) | 80K | **53.3 tok/s** (`568 ms` TTFT) | **PASS** (`46.3 tok/s`) |
| **Apple M2** | 16 GB | `Qwen4-35B-A3B` (`Ora-2.6bpw`) | 80K | **46.4 tok/s** (`1.8 s` TTFT) | **PASS** (`22.3 tok/s`) |
| **Apple M1** | 16 GB | `Qwen4-35B-A3B` (`Ora-2.6bpw`) | 80K | **25.7 tok/s** (`956 ms` TTFT) | **PASS** (`24.0 tok/s`) |

---

## Key Features

- **Native macOS Desktop App (`Aether Flash.app`):** Full Dock icon + `⌘Tab` window switching, compact SwiftUI console, and a live menu bar popover with RAM usage bar, 24h token count, measured decode `tok/s`, and `Start / Stop / Restart` controls.
- **Curated DFlash2 Model Catalog:** Automatic hardware-tier recommendations (`Ora-2.6bpw` on 16–23 GB Macs, `Ora-3.5bpw` on 24 GB+ Macs) with fast, account-free CDN downloads and automatic startup warmup.
- **Bundled Aether Pi:** Pre-configured, strictly isolated local coding agent inside Flash's built-in terminal with `/cd <path>` project switching and zero startup warnings.
- **One-Command External Agents:** Install the resilient `aether-flash` shell CLI in `~/.zshrc` / `~/.bashrc` from **Settings → Terminal CLI**, then run:
  ```bash
  aether-flash codex
  aether-flash claude
  aether-flash opencode
  aether-flash hermes
  aether-flash aether-pi
  ```
- **Smart Dual-Listener Networking:** Automatically manages an internal loopback port for local tools and optionally toggles a separate authenticated LAN listener (`0.0.0.0`) with zero restart.
- **Background Agent Delegation (`aether-flash-delegate`):** Let frontier coding agents (**Antigravity (`agy`), Codex, Claude Code, Hermes, OpenCode, Cursor**) offload short, reachable coding, exploration, test generation, and refactoring tasks to local **Aether Pi** in the background at **\$0/token** — keeping your main agent unblocked and saving cloud quotas. Auto-installed in `~/.agents/skills/aether-flash-delegate` (and symlinked into installed agents' skill folders, with an opt-out toggle in **Settings → Agent Delegation Skill**).
- **In-App Sparkle 2 Updates:** Signed Ed25519 updates checked automatically every hour from the menu bar.

---

## Background Agent Delegation (`aether-flash-delegate`)

**Maximize your Antigravity (`agy`), Claude Code, Codex, Cursor, Hermes, and OpenCode plans by delegating small and medium tasks to local agents.** Keep your paid frontier agent focused on architecture and complex decisions while offloading modules, unit tests, refactoring, and repo exploration to local **Aether Pi** in the background at **\$0/token**:

- *"Ask Aether to generate the rate-limiter module and unit tests."*
- *"Delegate these refactoring tasks to Aether Flash."*
- *"Tell Aether Flash to explore `src/auth/` in read-only mode and map every endpoint."*

### How it works
1. **Zero-setup installation:** Aether Flash automatically installs `skills/aether-flash-delegate/` into `~/.agents/skills/aether-flash-delegate` on launch and links it into any installed agent skill directories (`~/.codex/skills`, `~/.claude/skills`, `~/.hermes/skills`, `~/.config/opencode/skills`, `~/.cursor/skills`). Opt out anytime in **Settings → Agent Delegation Skill**.
2. **Structured task workspaces:** Every delegated task gets an isolated directory at `~/.local/aether-flash/task-<id>/` containing `meta.json`, `prompt.md`, live `progress.md`, final `result.md`, `artifacts/`, `stdout.log`, `stderr.log`, and an isolated `session/` (helper-mode documentation rules apply **only** to delegated runs, never to interactive Aether Pi sessions).
3. **Live visibility & full control:** Watch active background tasks right in the macOS menu bar (`⚡ 1` .. `⚡ 9+`, showing calling agent names when clicked) and in the dedicated **Tasks** tab — or manage them programmatically via 8 stdlib-only scripts (`check_flash.py`, `delegate_task.py`, `list_tasks.py`, `task_status.py`, `read_task.py`, `resume_task.py`, `stop_task.py`, `clean_tasks.py`).

---

## Requirements

- **Apple Silicon Mac** (M1 or newer, **16 GB+ unified memory**)
- **macOS 26.4+**
- **To build from source:** Rust toolchain (`cargo`), Xcode Command Line Tools (`swift`), Node.js 22.19+, and Python 3.11+

---

## Building From Source

```bash
# 1. Build the bundled Aether Pi runtime (clones pinned upstream Pi + applies patches)
./agents/pi/build-pi.sh

# 2. Fetch or build the pinned Splash runtimes (see engines/README.md)
#    Places splash-m1-m2 and splash-m3-plus tarballs under engines/artifacts/

# 3. Build Aether Flash.app and styled DMG
./packaging/macos/build-flash.sh --dmg
```

## Built With & Credits

Aether Flash stands on the shoulders of great open-source projects:
- **[Splash](https://github.com/incoai/splash)** (M3+) & **[paperniuk/splash](https://github.com/paperniuk/splash)** (M1/M2) — Apple Silicon inference engine with DFlash2 speculative decoding
- **[Pi Coding Agent](https://github.com/earendil-works/pi)** — upstream coding agent customized and bundled as **Aether Pi**
- **[wterm](https://github.com/vercel-labs/wterm)** (`vercel-labs/wterm`) — fast WebAssembly terminal emulator powering the built-in Terminal inside `Aether Flash.app`
- **[Qwen4-35B-A3B Ora-GGUF](https://huggingface.co/oracomputing/Qwen4-35B-A3B-Ora-GGUF)** — default high-efficiency 2.6bpw & 3.5bpw quantizations
- **[Sparkle 2](https://github.com/sparkle-project/Sparkle)** — signed Ed25519 macOS auto-updates

## License

MIT License — see [LICENSE](LICENSE) and [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) for full attribution.
