# Changelog

All notable changes to **Aether Flash** are documented in this file.

## [0.6.32] — 2026-12-31

- **Clean single-row Models action bar:** Replaced the cramped, misaligned `Running` button + unlabeled mini switch stack with a clean single-row layout: inline `Auto-start` label + hover/click `(i)` popover + switch, compact `Details` button, and a crisp green `● Running` pill matching the `Run Model` height.
- **Remote-peer preflight & strict `Remote peer only` enforcement:** `Remote peer only` routing mode now strictly routes all `/v1/*` inference and `/v1/models` requests to paired remote peers even when a local model is running or an agent sends `X-Aether-Target: local`; `check_flash.py` and `delegate_task.py` require paired peers to have an active model loaded before reporting ready; `SKILL.md` instructs agents to omit `--target` by default.

## [0.6.31] — 2026-12-31

- **ZeroConf LAN peer discovery, pairing & multi-node routing:**
  - Native Apple Bonjour (`_aether-flash._tcp.`) auto-advertises when **Allow LAN connections** is ON (zero secrets in TXT records) and discovers other Aether Flash Macs in **Settings → LAN Peers & Routing** with 1-click **Copy Peer Key** (`inference`-scoped only) and **Connect…** pairing (plus **Add by URL…** fallback).
  - Supports 4 routing modes (`local_only`, `remote_only`, `both_balanced` for 1-for-each least-busy load splitting, `both_round_robin`) plus per-request `X-Aether-Target: local | remote | <peer-name>` override and `served_node` badges in **Usage → Recent Traces**.
  - Added `/api/peers` (sanitized, never exposes keys), `peers` block in `aether-flash status`, and `--target <auto|local|remote|<name>>` + combined multi-node slot reporting in `aether-flash-delegate`.

## [0.6.30] — 2026-12-31

- **Reliable `(i)` hover & click popovers in Settings (`FlashWindow.swift`):** Replaced flaky macOS `.help()` tooltips on Settings `(i)` icons with a dedicated `InfoTipView` popover (`18×18` hit target, instant hover highlight, `140ms` hover popover, and click toggle) that stays responsive across background refreshes.

## [0.6.29] — 2026-12-31

- **Consistent local timestamps inside Agents → Tasks Details (`FlashWindow.swift`):** Rewrites all embedded ISO-8601 UTC timestamps inside `progress.md` and `result.md` previews into the Mac's local timezone and adds local `Started` / `Finished` detail rows so collapsed task rows and expanded details always agree to the second.

## [0.6.28] — 2026-12-31

- **Compact Settings UI with `(i)` hover tooltips (`FlashWindow.swift`):** Moved all verbose explanatory paragraphs across Network Access, Terminal CLI, Agent Delegation Skill, Model Storage, Tasks & Sessions Storage, and Runtime Limits into subtle `(i)` hover tooltips beside each heading and setting name, with cleanly right-aligned native macOS switches.

## [0.6.27] — 2026-12-31

- **Consecutive task numbers in Usage → Recent Traces (`FlashWindow.swift`):** Displays the matching consecutive `#N` task ID (e.g. `#72`) inside the clickable **Task** pill and expanded trace link (falling back to the short ID suffix if a task folder was deleted).
- **10-per-page pagination (`FlashWindow.swift`, `FlashClient.swift`):** Updated both **Usage → Recent Traces** (from 50) and **Agents → Tasks** (from 8) to show up to 10 rows per page.

## [0.6.26] — 2026-12-31

- **Full agent console log (`CONSOLE.out`) with Settings toggle (`FlashWindow.swift`, `_common.py`, `delegate_task.py`, `resume_task.py`, `SKILL.md`):** Streams combined Aether Pi stdout and stderr live into `CONSOLE.out` inside each `~/.local/aether-flash/task-<id>/` folder for troubleshooting and replay, controllable via **Settings → Agent Delegation Skill → Save full agent console log (`CONSOLE.out`)** (persisted in `agent_control.json`, enabled by default).

## [0.6.25] — 2026-12-31

- **Added `aether-flash restart` & `manage_flash.py restart` (`aether-flash.rs`, `manage_flash.py`):** Agents can now `status`, `start`, `stop`, and `restart` the local inference engine (accepting `--model` and `--json` for compatibility).
- **Sandbox-blocked loopback detection (`aether-flash.rs`, `_common.py`, `check_flash.py`, `manage_flash.py`):** Distinguishes `Operation not permitted` / `PermissionDenied` sandbox errors (exit code `6`) from Aether Flash actually not running, instructing sandboxed agents (Codex, Claude Code) to re-run with escalated/unsandboxed permissions instead of misreporting Flash as stopped.
- **Status & `/health` JSON reference (`SKILL.md`):** Documented every field returned by `/health` and `manage_flash.py status` (including `health.inference: "not_configured"` vs `"configured_unverified"`, `engine.phase`, and exit codes `0`–`6`).

## [0.6.24] — 2026-12-30
- **Consecutive task numbers in Agents → Tasks (`FlashWindow.swift`):** Added a fixed-width, right-aligned monospaced consecutive task ID (`#1`, `#2`, …, `#66`, `#100` — no leading zeros) on each row so single-, double-, and triple-digit task numbers stay cleanly aligned across pages and filters.

## [0.6.23] — 2026-12-29
- **Local timezone timestamps across all views (`FlashWindow.swift`):** Converted all UTC timestamps to the Mac's local timezone (`TimeZone.current`) across **Usage → Hourly Activity** (chart x-axis + section heading timezone label), **Usage → Recent Traces** (column header + row timestamps), and **Agents → Tasks** (task creation timestamps).

## [0.6.22] — 2026-12-29
- **Per-quantization model deletion in Models → Details (`FlashWindow.swift`):** Added a discrete trashcan button directly inside each installed quantization pill in expanded model details (with confirmation dialog; disabled with tooltip while that exact quantization is running) so users can remove individual downloaded quantizations instead of clearing all models.
- **Per-task session deletion in Agents → Tasks (`DelegatedTasksStore.swift`, `FlashWindow.swift`):** Added a discrete trashcan button (with confirmation dialog) on each finished/stopped/failed task row to remove individual task folders from `~/.local/aether-flash`.

## [0.6.21] — 2026-12-29
- **Agent engine lifecycle control:** `aether-flash start|stop|status` CLI commands plus a bundled `manage_flash.py` helper — enabled by default with an opt-out toggle in **Settings → Agent Delegation Skill** (*"Allow agents to start & stop the local model"*) — let coding agents wake the local model on demand before delegating or stop it to free RAM.
- **Removed unused `Admin API Key` / `Copy Admin Key` row** from **Settings → Splash Engine & Advanced**.

## [0.6.20] — 2026-12-29
- **Simplified Terminal CLI setup:** Replaced the three shell install buttons in **Settings → Terminal CLI** (and Overview / Quick-Start Cheatsheet) with a single **Configure Terminal** button — **Reconfigure Terminal** once installed — that configures `~/.zshrc` and `~/.bashrc` in one click, with a clearer explanation of what it does.
- **Quick-Start Cheatsheet setup hint:** Added a one-time setup note and a discrete **Settings →** link in **01 · Standalone** that navigates to **Settings** and highlights **Terminal CLI** with an accent border ring for 3.5 seconds; fixed `$ aether-flash aether-pi` command line wrapping.

## [0.6.19] — 2026-12-29
- **Paginated `Agents → Tasks` list:** Shows 8 tasks per page with `Previous` / `Next` controls and `Showing X–Y of N` so large task histories never cause infinite scrolling.
- **Clickable Task IDs in `Usage → Recent Traces`:** Added `task_id` tagging via `x-aether-task-id` (`0005_trace_task_id.sql`, concurrency-safe per-task `pi-agent` dir) plus a clickable **Task** pill in Recent Traces (with timestamp-window fallback for historical `flash-pi` traces) that jumps straight to that task in **Agents → Tasks**.
- **Terminal CLI reminder & built-in Quick-Start Cheatsheet:** Shows a subtle orange dot on **Settings** (and a 1-click install banner on **Overview**) until the `aether-flash` shell CLI is installed, plus a **`?`** header button opening a 2-column Quick-Start Cheatsheet.
- **Tasks & Models storage cleanup (with confirmation dialogs):** Added **Tasks & Sessions Storage** (`~/.local/aether-flash`, Reveal in Finder, **Clear Tasks…**) and **Model deletion** (per-model delete button in **Models** + Reveal / **Clear Models…** in **Settings**).
- **Native accent primary buttons:** Replaced warning-orange primary buttons (`Open Aether Flash…`, `Run Model`, etc.) with crisp native macOS accent styling (`controlAccentColor`) for better contrast and legibility.

## [0.6.18] — 2026-12-28
- **Consistent centered `Agents` sub-navigation bar:** Moved `Tasks | Tools | Terminal` into a persistent, centered bar directly beneath the main header across all three `Agents` views (no longer jumping or crowding the `Terminal` toolbar), and added comfortable top spacing above the `Agents` heading.

## [0.6.17] — 2026-12-28
- **First-run Qwen4 Ora onboarding dialog:** Prompts new users on first launch (when no local models are installed yet) to download our top-tested **Qwen4-35B-A3B Ora** model matched to their Mac (`Ora-3.5bpw` on 24 GB+, `Ora-2.6bpw` on 16 GB) in one click.
- **Tasks moved into Agents (`Agents → Tasks`) with orange running-count badge:** Streamlined top navigation back to 5 tabs (`Overview`, `Usage`, `Models`, `Agents`, `Settings`) while keeping the orange running-task count badge on both `Agents` and `Tasks`, plus a new **Example Prompts to Delegate** table with 1-click Copy buttons.
- **Antigravity (`agy`) first-class support:** Added `Antigravity (agy)` detection and status row in **Agents → Tools** and auto-symlinked `aether-flash-delegate` into `~/.gemini/antigravity/skills`.
- **Upgraded `aether-flash-delegate` skill with automatic version upgrades:**
  - File-first task definitions (`task.md`) + mandatory Definition of Done (`dod.md`) via `init_task.py` and short CLI bootstrap pointer (never passing huge prompts on the CLI).
  - Hard concurrency cap mirroring Aether Flash's configured `default_max_concurrent_requests` (`check_flash.py`, `delegate_task.py`, `resume_task.py` exit `4` when full).
  - Anti-babysitting parallel-work rules in `SKILL.md`, standardized `completion.json` subagent outcome envelope (`COMPLETED | FAILED | CRASHED | TIMED_OUT | STOPPED`), and `$0` LLM-token `wait_task.py`.
  - Automatic `.skill-version` upgrade on launch in `DelegateSkillManager` so existing users upgrading via Sparkle 2 automatically receive updated skill files (while honoring the Settings opt-out toggle).

## [0.6.16] — 2026-12-27
- **Header layout polish:** Stacked the version label (`8.5pt` mono) directly under `Aether Flash` and locked all 6 navigation tab labels (`Overview`, `Usage`, `Models`, `Agents`, `Tasks`, `Settings`) to full width so section names never truncate.

## [0.6.15] — 2026-12-27
- **Compact menu bar task count:** Shortened the menu bar badge beside the ⚡ icon to show only the active task count (`1`–`9`, or `9+` when > 9), showing the calling coding agent name(s) only when the menu bar icon is clicked.

## [0.6.14] — 2026-12-27
- **Explicit Dock icon loading:** Set `NSApp.applicationIconImage` from the bundled `AppIcon.icns` and refreshed `NSApp.dockTile` on launch so the macOS Dock and `⌘Tab` switcher always show the `.dmg` lightning-bolt icon.

## [0.6.13] — 2026-12-27
- **Delegated Tasks tab & live menu bar indicator:** Added a dedicated **Tasks** tab in Aether Flash (flat hairline-divided table with live status, inline `result.md`/`progress.md`/`artifacts` inspector, and `Stop`/`Stop All` controls) plus a compact macOS menu bar indicator showing only the running count and calling coding agent(s) (e.g. `1 · codex`).
- Auto-linked `aether-flash-delegate` into installed coding agents' skill folders (`~/.codex/skills`, `~/.claude/skills`, `~/.hermes/skills`, `~/.config/opencode/skills`, `~/.cursor/skills`).

## [0.6.12] — 2026-12-27
- **Bundled `aether-flash-delegate` skill & opt-out Settings toggle:** Bundled `skills/aether-flash-delegate/` in `Aether Flash.app`, auto-installed into `~/.agents/skills/aether-flash-delegate` on launch when missing, and added a concise **Agent Delegation Skill** opt-out toggle in **Settings**.

## [0.6.11] — 2026-12-27
- **Replaced floating KPI & model cards with flat hairline-divided tables:** Replaced rounded floating cards across **Overview**, **Usage**, and **Models** with crisp, hairline-bordered table strips and joined rows using the same colors and separator borders.

## [0.6.10] — 2026-12-27
- **Activated live Sparkle 2 auto-updates with 1-hour check interval:** Configured `SUScheduledCheckInterval = 3600` (1 hour) in `Info.plist` and `FlashSparkleManager.swift`, and published the signed `appcast.xml` + DMG feed to `https://flash-models.deivid.ws/app/macos/appcast.xml`.

## [0.6.9] — 2026-12-27
- **Fixed Dock icon activation policy (`main.swift`):** Changed `app.setActivationPolicy(.accessory)` → `.regular` in `main.swift` so Aether Flash reliably displays its native macOS Dock icon and `⌘Tab` presence immediately on launch.
- **Fixed `--max-memory` forwarding & 16 GB MacBook warmup reliability (`supervisor.rs`, `catalog.rs`):** Forwarded `--max-memory <N>G` to Splash whenever `max_memory_gb` is set or on `<= 16 GB` Macs (defaulting 16 GB hosts to `10G`), preventing macOS GUI memory-pressure warmup failures on 16 GB MacBooks.
- **Added Apple M2 · 16 GB benchmark & 1:1 real-time demo (`40.8–46.4 tok/s`, structured tool-calling PASS):** Updated `README.md` and landing page with `flash-m2-16gb.mp4` / `.gif`.

## [0.6.8] — 2026-12-27
- **Removed unvalidated-candidate warning banner:** Stopped emitting the internal `"Unvalidated candidate override enabled"` dev notice in `catalog.rs` so the Overview and Models UI stays clean for end users.
- Updated repository and landing-page screenshots to live `v0.6.8` Models & Usage views.

## [0.6.7] — 2026-12-27
- **Fixed Quit hang (`Aether Flash (Not Responding)`):** Replaced unbounded `proc.waitUntilExit()` on the main thread in `RouterProcess.stop()` with a bounded 1.5 s graceful wait + `SIGKILL` fallback, closed the menu bar popover before calling `NSApp.terminate(nil)`, and tightened the router's shutdown grace period from 10 s to 1 s so idle HTTP keep-alive connections never stall exit.

## [0.6.6] — 2026-12-27
- Enabled a full native macOS **Dock icon** and `⌘Tab` App Switcher presence (`NSApp.setActivationPolicy(.regular)`, removed `LSUIElement` from `Info.plist`) alongside the menu bar status popover, so users can summon Aether Flash directly from the Dock, Spotlight, or menu bar.
- Added native UI screenshot to `README.md`.

## [0.6.5] — 2026-12-26
- Added portable `aether-flash` agent skill (`skills/aether-flash/`) with stdlib-only `scripts/flash_ctl.py` and `--detached` self-interruption protection for `stop`, `restart`, and `switch`.
- Bundled `skills/aether-flash` inside `Aether Flash.app` and wired `aether-flash aether-pi` to load it automatically with zero warnings.

## [0.6.4] — 2026-12-26
- Made `aether-flash <codex|claude|opencode|hermes|aether-pi|status>` zero-env and resilient: auto-discovers `runtime.json`, auto-provisions `0600` per-agent keys, and prints clear guidance if Flash is not running or no model is started.
- Added one-click **Settings → Terminal CLI** installer/remover for `~/.zshrc` and `~/.bashrc` (zero shell startup overhead, zero secrets).
- Simplified **Agents → Copy Command** to copy clean `aether-flash <agent>` commands.

## [0.6.3] — 2026-12-26
- Added built-in **`/cd <path>`** slash command to **Aether Pi** (`~`, `-`, relative/quoted paths, `process.chdir()`, full session/tool/footer/autocomplete rebinding) and startup announcement.

## [0.6.2] — 2026-12-26
- Exposed clean short model names (`Qwen4-35B-A3B`, `Muse-Glimmer-1.5-30B`, `Inkling-2-Mini`, `Qwen3.6-35B-A3B`, etc.) across `/v1/models`, Aether Pi, external coding tools, Overview, Usage, and Menu Bar (keeping full upstream `Engine ID` inside `Models → Details`).

## [0.6.1] — 2026-12-26
- Added automatic internal 1-token Splash startup warmup pass before transitioning to `Ready` (warms Metal kernels, KV cache, DFlash2 draft, and active weights without polluting user usage traces).

## [0.6.0] — 2026-12-26
- Replaced plain `NSMenu` with a native SwiftUI `NSPopover` menu bar card featuring short model name, topmost `Open Aether Flash…`, `Start / Stop / Restart`, `Go to Models…`, in-app `Launch Aether Pi`, and live RAM bar + 24h tokens + decode `tok/s`.
- Integrated **Sparkle 2** signed Ed25519 auto-updates (`FlashSparkleManager.swift`, `publish-flash-update.sh`).

## [0.5.0] – [0.5.6] — 2026-12-26
- Deep **Aether Pi** source branding, isolated home, bundled `fd`, actionable **Start Model & Launch** modal, and dedicated CI/CD.
- Smart dual-listener networking (removed manual bind address; internal loopback auto-probing + live-toggled `0.0.0.0` LAN listener).
- Fixed embedded `wterm` scrollbar ("slider") and tightened terminal typography (`11.5px`).

## [0.3.0] – [0.4.0] — 2026-12-26
- Promoted `Qwen4-35B-A3B` Ora-GGUF (`Ora-3.5bpw` for 24 GB+, `Ora-2.6bpw` for 16–23 GB) with DFlash2 to universal `#1` default across Apple Silicon memory tiers.
- Compact squarish native SwiftUI window (`860 × 700`) with single-row `44 px` titlebar and discrete version badge.
