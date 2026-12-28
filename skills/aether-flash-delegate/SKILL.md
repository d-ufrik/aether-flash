---
name: aether-flash-delegate
description: >-
  Delegate coding, exploration, refactoring, test-writing, and analysis tasks in the background to local Aether Flash (Aether Pi) at $0/token, letting the main agent keep working unblocked. Use when the user asks to "ask Aether to generate module X", "delegate these tasks to Aether Flash", "tell Aether Flash to explore this directory", "run this on Aether Flash", "check Aether Flash tasks", or "stop Aether Flash tasks".
---

# Aether Flash Delegate

Offload background coding, codebase exploration, test generation, and analysis tasks to **Aether Flash's bundled Aether Pi** (`aether-flash aether-pi`) running locally on Apple Silicon at **\$0/token**, while the main agent (Codex, Claude Code, Hermes, OpenCode, Antigravity) continues other work unblocked.

> **Not to be confused with the internal `aether-flash` skill** bundled inside Aether Pi (which manages Flash models/settings). This general skill lets *external* coding agents summon Aether Pi as a background helper.

## Task Workspace (`~/.local/aether-flash/task-<id>/`)

Every delegated task gets a unique ID and a self-contained folder where Aether Pi documents **everything** (helper-mode rules are injected only for delegated runs via `--append-system-prompt`, never affecting interactive Aether Pi sessions):

```text
~/.local/aether-flash/task-<id>/
├── meta.json        # task_id, caller, status, pid, cwd, model, timestamps, exit_code
├── prompt.md        # exact structured brief passed by the main agent
├── helper_rules.md  # delegated helper-mode documentation contract
├── progress.md      # live milestone log updated while Aether Pi works
├── result.md        # final structured deliverable written by Aether Pi
├── artifacts/       # reports, analyses, diffs, or auxiliary outputs
├── stdout.log       # full stdout capture
├── stderr.log       # full stderr capture
└── session/         # isolated Aether Pi session storage
```

## Scripts (`scripts/`)

All scripts are stdlib-only Python 3. Run them directly from this skill directory (`SKILL=~/.agents/skills/aether-flash-delegate/scripts`):

| Script | Purpose | Example |
|---|---|---|
| `check_flash.py` | Verify Aether Flash is running, CLI is present, and a model is ready | `python3 $SKILL/check_flash.py` (`--json`) |
| `delegate_task.py` | Create `task-<id>/` and launch Aether Pi **detached in the background** | `python3 $SKILL/delegate_task.py --caller codex --cwd . --title "Explore auth" --read-only --prompt-file /tmp/brief.md` |
| `list_tasks.py` | List delegated tasks (filter by `--caller` or `--status`) | `python3 $SKILL/list_tasks.py --caller codex --status running` |
| `task_status.py` | Check live status, PID liveness, artifacts, and `progress.md` tail | `python3 $SKILL/task_status.py <task-id>` (`--json`) |
| `read_task.py` | Read `result.md`, `progress.md`, and list `artifacts/` for review | `python3 $SKILL/read_task.py <task-id>` (`--include-logs`) |
| `resume_task.py` | Resume an interrupted/failed task from its saved `session/` | `python3 $SKILL/resume_task.py <task-id>` |
| `stop_task.py` | Gracefully stop one task, all tasks for a caller, or `--all` | `python3 $SKILL/stop_task.py --caller codex` / `<task-id>` / `--all` |
| `clean_tasks.py` | Prune old finished/stopped/failed task directories (never deletes running tasks) | `python3 $SKILL/clean_tasks.py --older-than-days 7` (`--dry-run`) |

## Workflow

1. **Pre-flight check:** Run `python3 $SKILL/check_flash.py`. If Flash is not running or no model is started, inform the user clearly (do not spin or retry blindly).
2. **Write an exceptional brief** (see template below). Local models deliver frontier-grade value when given crisp context, exact file paths, constraints, and a concrete verification command — never delegate vague one-liners like `"fix auth"`.
3. **Launch in the background:** Call `delegate_task.py` with:
   - `--caller <your-agent-name>` (`codex`, `claude`, `hermes`, `opencode`, `antigravity`) so you can list or stop *your own* tasks cleanly.
   - `--read-only` for exploration, audits, and research tasks (locks Aether Pi to `read,grep,find,ls` so it cannot edit repo files).
   - `--cwd <absolute-project-dir>` so Aether Pi starts in the right repository.
4. **Keep working unblocked:** `delegate_task.py` returns immediately with `task_id` and `task_dir`. Continue other work instead of polling in a tight loop.
5. **Review & integrate:** When ready, run `task_status.py <task-id>` and `read_task.py <task-id>` to inspect `result.md`, `artifacts/`, and any modified files, then verify/integrate into your main task.
6. **Stop if needed:** Run `stop_task.py <task-id>` (or `stop_task.py --caller <agent>` / `--all`) to cleanly terminate the detached process group (`SIGTERM` → `SIGKILL`).

## Writing an Exceptional Delegation Brief

Pass `--prompt-file` (or `--prompt`) structured with these 5 sections so Aether Pi produces high-value, review-ready work on the first pass:

```markdown
## Goal
[One concrete outcome — e.g. "Generate the rate_limiter module in src/rate_limiter.rs with sliding-window unit tests."]

## Context & Relevant Files
- Repo root: /abs/path/to/repo
- Read first: src/middleware.rs, src/config.rs, Cargo.toml
- Existing conventions: [error types, style rules, async runtime, test patterns]

## Scope & Constraints
- Touch ONLY: [exact files/dirs allowed, or "Read-only — do not edit any repo files"]
- Do NOT change: [protected interfaces, schemas, unrelated modules]
- Edge cases to handle: [list concrete edge cases]

## Expected Deliverables
- [Code changes in <cwd> OR markdown report saved to artifacts/<name>.md]
- Update progress.md at major milestones and write a concise final summary in result.md.

## Verification
- Run: `<exact test/lint/build command>` and include the exact pass/fail output in result.md.
```

## Good vs. Bad Delegation Examples

- **Good (high-leverage background offload):**
  - *"Explore `backend/proxy/src/transforms/` in `--read-only` mode, map every backend transform and its unit tests, and write a table to `artifacts/transforms-map.md`."*
  - *"Generate unit tests for `src/parser.ts` covering malformed JSON, UTF-8 escapes, and empty input, then run `npm test -- parser.test.ts`."*
- **Bad (vague / wrong fit):**
  - *"Fix the app"* (no scope, no files, no verification).
  - Editing the exact same file concurrently with the main agent (avoid write-conflicts — assign disjoint files or use `--read-only`).
