# Aether Flash

**Fast, zero-config local coding models on Apple Silicon — powered by Splash + DFlash2 speculative decoding.**

> **Latest Release:** `v0.6.32` · [Download DMG](https://flash-models.deivid.ws/app/macos/arm64/latest/Aether-Flash-latest-arm64.dmg) · [Full Changelog](CHANGELOG.md) · [Website](https://aether-flash.ufrik.com)

Aether Flash is a **native macOS desktop app** and local OpenAI/Anthropic-compatible router built for developers who want capable 35B local coding models (`Qwen4-35B-A3B` with DFlash2) running at **41–255 tok/s** on any Apple Silicon Mac (M1 or newer, 16 GB+ unified memory) — with bundled **Aether Pi** and built-in integration for **Antigravity (`agy`)**, **Codex**, **Claude Code**, **OpenCode**, **Cursor**, and **Hermes**.

<p align="center">
  <img src="assets/flash-models.jpg" alt="Aether Flash — Models" width="340" />
  &nbsp;&nbsp;
  <img src="assets/flash-usage.jpg" alt="Aether Flash — Usage & Telemetry" width="340" />
</p>

---

## What's New (Highlights through `v0.6.32`)

| Capability | What It Enables |
|---|---|
| **ZeroConf LAN Peers & Multi-Node Routing** | Auto-discovers other Aether Flash Macs on your LAN via Apple Bonjour (`_aether-flash._tcp`), pairs with an inference-scoped **Peer Key**, and routes requests `Local Only`, `Remote Only`, `Both (Balanced)`, `Both (Round Robin)`, or explicitly via `--target <node-name>` in `aether-flash-delegate`. |
| **Agent-Managed Engine Lifecycle** | Coding agents can run `start`, `stop`, `restart`, and `status` via `manage_flash.py` / `aether-flash` CLI to wake your local model on demand before delegating or stop it to free unified RAM (enabled by default, toggleable in Settings). |
| **Full Agent Console Log (`CONSOLE.out`)** | Live-streams combined Aether Pi `stdout` & `stderr` into `CONSOLE.out` inside each `~/.local/aether-flash/task-<id>/` folder for complete troubleshooting and replay (toggleable in Settings). |
| **Trace-to-Task Jump Links** | Every delegated request in **Usage → Recent Traces** displays a clickable **Task** pill that jumps straight to that task's progress, artifacts, and logs in **Agents → Tasks**. |
| **Quick-Start Cheatsheet & One-Click Terminal CLI** | Built-in `?` cheatsheet for both Standalone and Teammate modes, plus a single **Configure Terminal** button that wires `~/.zshrc` and `~/.bashrc` in one click. |
| **Granular Model & Task Cleanup** | Delete individual downloaded quantizations right inside **Models → Details** or individual finished tasks in **Agents → Tasks**, plus bulk cleanup with confirmation dialogs in Settings. |
| **First-Run Qwen4 Ora Onboarding & Antigravity (`agy`)** | Automatically recommends the best hardware-matched `Qwen4-35B-A3B` Ora model on first launch and auto-links the delegation skill for Antigravity, Codex, Claude Code, Cursor, Hermes, and OpenCode. |

*See [CHANGELOG.md](CHANGELOG.md) for the complete release history including all patches and fixes.*

---

## Two Ways to Use Aether Flash

| Mode | Best for | How it works |
|---|---|---|
| **1. Standalone Local Coding Agent** | Local coding without per-token fees (inference runs offline once model is downloaded) | Run the bundled **Aether Pi** directly inside Aether Flash's built-in terminal — or point **Codex, Claude Code, OpenCode, or Hermes** straight at Flash's shared local inference engine (`aether-flash codex`, `aether-flash claude`, etc.) at **\$0/token**. |
| **2. Background Support Teammate for Cloud Agents** | Maximizing your paid cloud plans | Keep **Antigravity (`agy`), Claude Code, Codex, Cursor, Hermes, or OpenCode** focused on architecture and hard decisions while delegating small & medium tasks (modules, unit tests, refactors, repo exploration) to local Aether Flash in the background at **\$0/token**. |

---

## Download & Install

> Requires an **Apple Silicon Mac** (M1 or newer, **16 GB+ unified memory**) running **macOS 26.4+**.

### Option 1 — One-Line Installer (Recommended)

```bash
curl -fsSL https://raw.githubusercontent.com/d-ufrik/aether-flash/main/install.sh | sh
```

Verifies your Mac, downloads the latest signed DMG, checks its integrity, installs **Aether Flash.app** into `/Applications`, and launches it automatically.

### Option 2 — Direct `.dmg` Download

- **Direct DMG (Apple Silicon):** [Aether-Flash-latest-arm64.dmg](https://flash-models.deivid.ws/app/macos/arm64/latest/Aether-Flash-latest-arm64.dmg)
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
- **Smart Dual-Listener Networking & Clear Privacy Model:** Automatically manages an internal loopback port for local tools and optionally toggles a separate authenticated LAN listener (`0.0.0.0`) with zero restart. Local inference stays on your Mac by default; network access is only used for model downloads (~24–27 GB first-time), hourly Sparkle update checks, optional LAN sharing, or cloud-agent workflows.
- **Background Agent Delegation (`aether-flash-delegate`):** Let cloud coding agents (**Antigravity (`agy`), Codex, Claude Code, Hermes, OpenCode, Cursor**) offload short, reachable coding, exploration, test generation, and refactoring tasks to local **Aether Pi** in the background at **\$0/token** — keeping your main agent unblocked and maximizing paid quotas. Auto-installed in `~/.agents/skills/aether-flash-delegate` (and symlinked into installed agents' skill folders, with an opt-out toggle in **Settings → Agent Delegation Skill**).
- **In-App Sparkle 2 Updates:** Signed Ed25519 updates checked automatically every hour from the menu bar.

---

## Background Agent Delegation (`aether-flash-delegate`)

**Maximize your Antigravity (`agy`), Claude Code, Codex, Cursor, Hermes, and OpenCode plans by delegating small and medium tasks to local agents.** Keep your paid frontier agent focused on architecture and complex decisions while offloading modules, unit tests, refactoring, and repo exploration to local **Aether Pi** in the background at **\$0/token**.

### How to make it work (3 steps)
1. **Start a model in Aether Flash** (`Models → Run Model`). On launch, Aether Flash automatically installs `aether-flash-delegate` into `~/.agents/skills/` and links it into your installed agents (`Antigravity`, `Codex`, `Claude Code`, `Hermes`, `OpenCode`, `Cursor`).
2. **Open your main coding agent** (Antigravity / `agy`, Claude Code, Codex, Cursor, Hermes, or OpenCode) in your project.
3. **Ask in plain English** to delegate a short, reachable task — your main agent automatically writes `task.md` + `dod.md` (Definition of Done), launches local Aether Pi in the background without exceeding your Mac's concurrency slots, and keeps working unblocked while you watch live progress in the menu bar (`⚡ 1`).

### Example prompts you can use right away

| What you want | Say this in your main coding agent |
|---|---|
| **Generate a module** | *"Ask Aether Flash to generate the rate-limiter module in `src/rate_limiter.rs` with unit tests."* |
| **Explore / audit a folder** | *"Tell Aether Flash to explore `src/auth/` in read-only mode and map every endpoint and middleware."* |
| **Offload unit tests** | *"Delegate writing unit tests for `parser.ts` and `validator.ts` to Aether Flash while we work on the API design."* |
| **Targeted refactor** | *"Run this on Aether Flash: refactor the retry helper in `client.py` to use exponential backoff and verify tests pass."* |
| **Check progress / results** | *"Check my Aether Flash tasks and summarize what finished."* |
| **Stop background tasks** | *"Stop all running Aether Flash tasks."* |

> **Best practice:** Delegate **short, reachable slices** (1–5 files, one module, one test suite, or one audit) rather than an entire multi-milestone project in one pass. Have your main agent verify the completed slice against `dod.md`, then delegate the next one.

### Under the hood
1. **Zero-setup installation:** Aether Flash automatically installs `skills/aether-flash-delegate/` into `~/.agents/skills/aether-flash-delegate` on launch and links it into any installed agent skill directories (`~/.gemini/antigravity/skills`, `~/.codex/skills`, `~/.claude/skills`, `~/.hermes/skills`, `~/.config/opencode/skills`, `~/.cursor/skills`). Opt out anytime in **Settings → Agent Delegation Skill**.
2. **File-first task workspaces (`task.md` + `dod.md`):** Every delegated task gets an isolated directory at `~/.local/aether-flash/task-<id>/` with `meta.json`, full specification in `task.md`, an explicit stop-criteria checklist in `dod.md`, live `progress.md`, final `result.md`, `artifacts/`, `stdout.log`, `stderr.log`, and an isolated `session/` — with a hard concurrency guard that never exceeds Aether Flash's configured `max_concurrent_requests`.
3. **Delegation-aware UI & full control:** Watch active background tasks right in the macOS menu bar (`⚡ 1` .. `⚡ 9+`), see which frontier agent delegated them when clicked, and inspect live RAM, 24h tokens, and `tok/s` — or open the dedicated **Tasks** tab / use the 9 stdlib-only scripts (`check_flash.py`, `init_task.py`, `delegate_task.py`, `list_tasks.py`, `task_status.py`, `read_task.py`, `resume_task.py`, `stop_task.py`, `clean_tasks.py`).

<p align="center">
  <img src="assets/flash-agents-tasks.jpg" alt="Aether Flash Agents → Tasks view showing completed background tasks with consecutive # task IDs, delegated by Codex and Antigravity, each badged with a live blue Node: sun remote-peer badge" width="460" />
  &nbsp;&nbsp;
  <img src="assets/flash-delegation-menu.jpg" alt="Aether Flash menu bar popover showing active delegated task from Antigravity, live RAM usage, 24h tokens, and decode speed" width="220" />
</p>

---

## Multi-Mac LAN Peer Delegation

Pair a second Mac and pool local inference across your LAN — peer traffic stays on your own local network.

<p align="center">
  <img src="assets/flash-lan-peers.jpg" alt="Aether Flash Settings → LAN Peers & Routing showing MASTER · 1 PAIRED, Apple Bonjour ZeroConf discovery, Routing mode: Remote Only, and a healthy paired peer 'sun' serving Qwen4-35B-A3B" width="460" />
</p>

- **Apple Bonjour ZeroConf discovery** — Flash advertises `_aether-flash._tcp` and auto-discovers other Flash Macs on your LAN; pair with a one-click **Copy Peer Key** scoped to `inference` only (zero secrets in mDNS broadcasts).
- **4 routing modes** — `Local Only`, `Remote Only`, `Both (Balanced)` for 1-for-each load splitting, and `Both (Round Robin)`.
- **Per-task targeting** — override routing for a single delegation with `--target <peer>` in `aether-flash-delegate`.
- **Master / Receiver role lock** — the paired peer serves inference locally, with loop protection so requests never bounce between nodes.
- **Live `Node: <peer>` badges** — tasks routed to a peer are badged in **Agents → Tasks** and **Usage → Recent Traces** (e.g. `Node: sun`), so you always know which Mac did the work.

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
