---
name: aether-flash
description: >-
  Understand and manage Aether Flash — check status, list or recommend local
  DFlash2 models, view usage/speed, toggle LAN access, and safely start, stop,
  restart, or switch models. Use when the user asks about Aether Flash, its
  components, active local model, inference speed, or wants to control Flash
  models from Aether Pi or any coding agent.
---

# Aether Flash

Aether Flash is a native macOS app and local OpenAI/Anthropic-compatible router for running fast local coding models on Apple Silicon using **Splash + DFlash2** speculative decoding.

For deeper architecture, benchmarks, or source code beyond this overview, refer to the Aether Flash repository (`https://github.com/d-ufrik/aether-flash`).

## Core Components

- **Aether Flash App (`Aether Flash.app`):** Native macOS menu bar app and SwiftUI console (Overview, Usage, Models, Agents, embedded Terminal, Settings, and Sparkle 2 updates).
- **Local Router (`aether-flash-router`):** Authenticated loopback HTTP router (port auto-discovered via `~/Library/Application Support/Aether Flash/runtime.json`), optional separate LAN listener (`0.0.0.0`), SQLite usage/trace store, and model downloader.
- **Inference Engine (`Splash` + `DFlash2`):** Bundled Apple Silicon runtime (`splash-m1-m2` for M1/M2, `splash-m3-plus` for M3/M4+) with speculative decoding and automatic 1-token startup warmup before reporting `ready`.
- **Aether Pi:** Bundled, strictly isolated local coding agent inside Flash with built-in `/cd <path>` project directory switching.
- **CLI Launcher (`aether-flash`):** Zero-env launcher (`aether-flash codex|claude|opencode|hermes|aether-pi|status`) that auto-discovers Flash and injects local auth/model config.

## Critical Safety Rule: Self-Interruption When Stopping or Restarting

> **STOP AND READ BEFORE RUNNING `stop`, `restart`, OR `switch`:**
> If you (Aether Pi, Codex, Claude Code, OpenCode, or Hermes) are currently **powered by Aether Flash**, stopping, restarting, or switching the active model **immediately cuts off your own inference backend**. A synchronous `stop` or `restart` call will kill the model while you are still mid-turn!

Always follow this safe protocol:
1. **Read-only checks are always safe:** `status`, `models`, `recommend`, `usage`, `network`.
2. **Starting a model when none is running is safe:** `start` (waits for Splash + warmup to reach `ready`).
3. **Before `stop`, `restart`, or `switch`:**
   - **Warn the user** that the active model will go offline briefly (typically 25–75 s on restart) and confirm if they did not explicitly ask for it.
   - **Use `--detached` (default recommended mode when running inside Aether Pi / a Flash-backed agent):**
     `python3 scripts/flash_ctl.py restart --detached --delay 3`
     This schedules a detached background worker that waits 3 seconds so **your final reply finishes streaming cleanly** before Splash stops, then completes the stop → start → warmup cycle reliably and writes progress to `~/Library/Application Support/Aether Flash/flash-ctl-last.log`.
   - Only use `--sync` when you are **not** relying on Aether Flash for your own inference (for example, running from a cloud-backed agent or external shell).

## Management Script (`scripts/flash_ctl.py`)

Execute `scripts/flash_ctl.py` (stdlib-only Python 3, auto-discovers `runtime.json` and `admin.key`, zero secrets printed):

```bash
# 1. Inspect health, active model, and router endpoint (always safe)
python3 scripts/flash_ctl.py status

# 2. List installed & available models, or see the #1 recommended model for this Mac
python3 scripts/flash_ctl.py models
python3 scripts/flash_ctl.py recommend

# 3. Check 24h token usage & measured tok/s, or network/LAN status
python3 scripts/flash_ctl.py usage
python3 scripts/flash_ctl.py network

# 4. Start the recommended (or specific) installed model and wait for warmed-up ready
python3 scripts/flash_ctl.py start
python3 scripts/flash_ctl.py start flash__qwen4-35b-a3b-ora-35bpw

# 5. Safely restart, switch, or stop (ALWAYS use --detached when running on Flash!)
python3 scripts/flash_ctl.py restart --detached --delay 3
python3 scripts/flash_ctl.py switch flash__qwen4-35b-a3b-ora-26bpw --detached --delay 3
python3 scripts/flash_ctl.py stop --detached --delay 3

# 6. Check the result of the last detached operation
python3 scripts/flash_ctl.py last-log
```

## Portable Installation for Other Coding Agents

Users can copy this entire `aether-flash/` skill folder into any coding agent's skills directory (for example `~/.agents/skills/aether-flash/`, `~/.codex/skills/aether-flash/`, or `.cursor/skills/aether-flash/`) and manage Aether Flash directly from that agent.
