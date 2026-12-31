---
name: aether-flash-delegate
description: >-
  Delegate short, reachable coding, exploration, refactoring, test-writing, and analysis tasks in the background to local Aether Flash (Aether Pi) at $0/token so the main frontier agent keeps doing heavy independent work unblocked (NEVER sit idle polling status). Use when the user asks to "ask Aether to generate module X", "delegate these tasks to Aether Flash", "tell Aether Flash to explore this directory", "run this on Aether Flash", "check Aether Flash tasks", or "stop Aether Flash tasks".
---

# Aether Flash Delegate

Offload short, well-scoped background coding, codebase exploration, test generation, and analysis tasks to **Aether Flash's bundled Aether Pi** (`aether-flash aether-pi`) running locally on Apple Silicon at **\$0/token**, while the main agent (Codex, Claude Code, Hermes, OpenCode, Antigravity) continues other work unblocked.

> **Not to be confused with the internal `aether-flash` skill** bundled inside Aether Pi (which manages Flash models/settings). This general skill lets *external* coding agents summon Aether Pi as a background helper.

## Ironclad Rules (Read Before Delegating)

1. **DO NOT BABYSIT OR POLL IN A LOOP — KEEP DOING HEAVY WORK.**
   - You are the frontier model, **not a babysitter**. The entire purpose of Aether Flash is to multiply your throughput so you can work on architecture, phased plans, independent modules, complex debugging, or reviews **in parallel** while Aether Pi executes the delegated slice at \$0/token.
   - **NEVER** burn frontier turns repeating `task_status.py` ("still running… waiting… still active…").
   - **Check status ONLY when one of these 3 conditions is true:**
     1. You just finished an independent chunk of your own work and are ready to review/integrate Aether Flash's deliverable;
     2. You genuinely need the delegated output to unblock your next step **and** there is no other independent work left on your plan/TODO list;
     3. The user explicitly asks you to check on Aether Flash tasks.
   - **If there is truly nothing else to do right now:** either tell the user the task ID is running in the background and end your turn (costing 0 tokens), or call `wait_task.py <task-id>` **once** (it blocks locally in Python at \$0 LLM tokens and returns the structured completion envelope when finished).
2. **NEVER exceed Aether Flash's configured concurrent tasks limit.**
   - Aether Flash supports as many concurrent tasks as the Mac and its configured `default_max_concurrent_requests` allow (defaults: `1` on ≤16 GB, `2` on 24–36 GB, `4` on 48 GB+, or the user's explicit value in Aether Flash Settings).
   - Always check available slots with `check_flash.py` first. `delegate_task.py` and `resume_task.py` enforce this limit strictly and refuse (exit code `4`) if `active_tasks >= max_concurrent_requests`. Never try to bypass it — wait for a running task to finish or stop one before launching another.
3. **Delegate short, reachable tasks — NEVER a full big project in one pass.**
   - Local models deliver high-value, near-frontier results on **bounded, single-slice tasks** (typically 1–5 files, one module, one test suite, one targeted refactor, one codebase audit, or one concrete bug fix).
   - **Never** hand Aether Flash an entire application, multi-milestone feature, or open-ended mega-project in one shot.
   - **Use the iterative verify-then-next loop for large work:**
     1. Maintain a phased plan / TODO list with independent tracks so you always have parallel work while Aether runs.
     2. Delegate **one** short, reachable slice with a complete `task.md` and concrete `dod.md`.
     3. Continue working on your own independent tasks — do NOT poll.
     4. When ready, read `completion.json` / `result.md` (`read_task.py --include-dod`), verify against `dod.md`, and only then delegate the next slice.

## Standardized Subagent Completion Envelope (`completion.json`)

Every worker automatically writes `completion.json` when it finishes, times out, is stopped, or crashes — giving you an unambiguous subagent-style outcome:
- `COMPLETED` — exited `0` with non-empty `result.md`
- `FAILED` — exited non-zero (includes exact `exit_code` and `stderr` tail in `error`)
- `CRASHED` — background worker died unexpectedly without writing `result.md` (auto-detected by `reconcile_task`)
- `TIMED_OUT` — hit `--timeout` (`exit_code: 124`)
- `STOPPED` — terminated cleanly via `stop_task.py`

## File-First Task Workspace (`~/.local/aether-flash/task-<id>/`)

Aether Pi does **NOT** depend on a giant CLI prompt. Instead, the main agent writes the full specification into `task.md` and `dod.md` inside the task directory, and `delegate_task.py` passes only a short CLI bootstrap message telling Aether Pi where those files live and how to read them:

```text
~/.local/aether-flash/task-<id>/
├── meta.json        # task_id, caller, status, pid, cwd, model, max_concurrent_requests, timestamps, exit_code
├── task.md          # full, self-contained task definition written by the main agent (NOT passed via CLI)
├── dod.md           # concrete Definition of Done checklist so Aether Pi knows exactly when to stop
├── helper_rules.md  # delegated helper-mode contract (read task.md + dod.md first, stop when DoD passes)
├── progress.md      # live milestone log updated while Aether Pi works
├── result.md        # final deliverable & DoD PASS/FAIL verification written by Aether Pi
├── artifacts/       # reports, analyses, diffs, or auxiliary outputs
├── CONSOLE.out      # full combined Aether Pi output (stdout + stderr; toggleable in Settings)
├── stdout.log       # full stdout capture
├── stderr.log       # full stderr capture
└── session/         # isolated Aether Pi session storage
```

## Scripts (`scripts/`)

All scripts are stdlib-only Python 3 (`SKILL=~/.agents/skills/aether-flash-delegate/scripts`):

| Script | Purpose | Example |
|---|---|---|
| `check_flash.py` | Verify Flash is running, model is ready, and report `active/max` concurrency slots | `python3 $SKILL/check_flash.py` (`--json`) |
| `manage_flash.py` | Check engine `status`, `start`, `stop`, or `restart` the local model on demand (uses `aether-flash` CLI; respects Settings toggle) | `python3 $SKILL/manage_flash.py status` / `start` / `stop` / `restart` |
| `init_task.py` | Scaffold `task-<id>/` with `task.md` and `dod.md` templates to fill in first | `python3 $SKILL/init_task.py --caller codex --cwd /abs/repo --title "Add parser tests"` |
| `delegate_task.py` | Validate `task.md` + `dod.md` + concurrency cap and launch Aether Pi in background | `python3 $SKILL/delegate_task.py --start <task-id>` |
| `list_tasks.py` | List delegated tasks (filter by `--caller` or `--status`) | `python3 $SKILL/list_tasks.py --caller codex --status running` |
| `task_status.py` | Check live status, PID liveness, artifacts, and `progress.md` tail | `python3 $SKILL/task_status.py <task-id>` (`--json`) |
| `read_task.py` | Read `completion.json` outcome, `result.md`, `dod.md` (`--include-dod`), and `artifacts/` | `python3 $SKILL/read_task.py <task-id> --include-dod` |
| `wait_task.py` | **Last resort only** (when zero other work exists): block locally at \$0 LLM tokens until done | `python3 $SKILL/wait_task.py <task-id>` (`--json`) |
| `resume_task.py` | Resume an interrupted/failed task from `session/` (respects concurrency cap) | `python3 $SKILL/resume_task.py <task-id>` |
| `stop_task.py` | Gracefully stop one task, all tasks for a caller, or `--all` | `python3 $SKILL/stop_task.py --caller codex` / `<task-id>` / `--all` |
| `clean_tasks.py` | Prune old finished/stopped/failed task directories (never deletes running tasks) | `python3 $SKILL/clean_tasks.py --older-than-days 7` (`--dry-run`) |

## Status & `/health` JSON Reference (How to Interpret Outputs)

When calling `check_flash.py --json`, `manage_flash.py status`, or `GET /health`:

| Field | Values & Meaning | What to Do |
|---|---|---|
| `health.status` | `"ok"` | Flash router is up and reachable on loopback (`127.0.0.1:8281`). |
| `health.inference` | `"not_configured"` | **No model is currently loaded/running** (normal when Flash just opened or after `stop`; does *not* mean Flash is broken). Run `manage_flash.py start` to load the default model. |
| `health.inference` | `"configured_unverified"` | A model is attached to the router (`/health` is a fast unauthenticated probe so it does not ping the engine). Check `engine.phase` to confirm readiness. |
| `engine.phase` | `"ready"` | Model is warmed up and ready to accept delegated tasks. |
| `engine.phase` | `"starting"` / `"recovering"` | Model is currently loading into unified memory; wait briefly. |
| `engine.phase` | `"stopped"` / `"idle"` / `null` | No model running — call `manage_flash.py start` (or `restart`). |
| `engine.phase` | `"failed"` | Engine failed to start — inspect `engine.error` and try `manage_flash.py restart`. |
| `agent_engine_control_allowed` | `true` / `false` | Whether `start`, `stop`, and `restart` are enabled in Aether Flash Settings. |
| `peers.routing_mode` | `local_only` / `remote_only` / `both_balanced` / `both_round_robin` | Active LAN routing policy across this Mac and paired Aether Flash peers. |
| `peers.peers[]` | `{name, url, healthy, model, slots, in_flight}` | Paired LAN peers discovered via Bonjour or URL (never includes bearer keys). Pass `--target <name>` or `--target remote` to pin a task. |
| `models.data[0].id` | e.g. `"Qwen4-35B-A3B"` | Active served model ID (with `context_length` tokens). |

**Exit codes (`check_flash.py` / `manage_flash.py`):**
- `0` — Ready / action succeeded
- `1` — Aether Flash app is not running (`open -a "Aether Flash"`)
- `2` — `aether-flash` CLI binary not found
- `3` — Flash is running, but no model is started yet → run `python3 $SKILL/manage_flash.py start`
- `4` — All concurrency slots are in use (`active >= max_concurrent_requests`)
- `5` — Agent engine control is disabled in Aether Flash Settings
- `6` — **Sandbox blocked loopback TCP (`Operation not permitted`)** → Flash may be running; re-run with escalated/unsandboxed permissions

## Workflow (File-First Delegation)

1. **Pre-flight & capacity check:** Run `python3 $SKILL/check_flash.py`.
   - **Sandboxed agents (Codex / Claude Code):** If `check_flash.py`, `manage_flash.py`, or `delegate_task.py` exits with code **`6`** (or reports `Operation not permitted` / `Sandbox blocked loopback`), Aether Flash is **NOT** stopped — your agent's sandbox blocked loopback TCP to `127.0.0.1:8281`. **Immediately re-run the command with escalated/unsandboxed permissions** (e.g., request escalation in Codex) rather than telling the user Flash is not running.
   - If Flash is running but no model is started (exit `3`), start it automatically with `python3 $SKILL/manage_flash.py start` (or `restart` to reload; enabled by default in Aether Flash Settings → *Allow agents to start & stop the local model*; if disabled by the user, inform them cleanly).
   - Confirm a model is ready and `available_slots >= 1`.
   - If capacity is full (exit `4`), wait for a running task to finish before delegating another.
2. **Initialize the task directory:** Run `init_task.py`:
   ```bash
   python3 $SKILL/init_task.py --caller codex --cwd /abs/path/to/repo --title "Add parser unit tests"
   ```
   - Add `--read-only` for exploration, audits, and research tasks so Aether Pi is locked to `read,grep,find,ls,write` (scoped to `task-<id>/`).
   - **Multi-node LAN routing (`--target`):** When paired LAN peers exist (visible in `check_flash.py` / `manage_flash.py status`), you can pass `--target local`, `--target remote`, `--target <peer-name>` (e.g., `--target sun` when the user says *"delegate this to Aether Flash on sun"*), or omit it (`auto`) to follow Flash's configured `routing_mode` (`local_only`, `remote_only`, `both_balanced`, `both_round_robin`). To split two independent slices across two Macs simultaneously, pass `--target local` on one and `--target <peer-name>` on the other (or use `both_balanced`).
3. **Author `task.md` and `dod.md` directly inside `~/.local/aether-flash/task-<id>/`:**
   - Write `task.md` with enough concrete detail (goal, exact file paths, existing conventions, allowed/forbidden files, edge cases) that Aether Pi can complete the slice autonomously without asking questions.
   - Write `dod.md` with a crisp, verifiable checkbox list so Aether Pi knows **exactly when to stop** and does not wander into extra refactors.
4. **Start in the background:** Run `delegate_task.py --start <task-id>`.
   - `delegate_task.py` validates `task.md`, `dod.md`, and the concurrency cap, then launches Aether Pi with a short CLI pointer to `task.md` and `dod.md`.
   - *(One-shot alternative: `delegate_task.py --caller ... --cwd ... --title ... --task-file /path/to/task.md --dod-file /path/to/dod.md` copies both files into `task-<id>/` and launches the same way.)*
5. **Keep working unblocked:** `delegate_task.py` returns immediately. Continue other work instead of polling in a tight loop.
6. **Verify against `dod.md` before delegating the next slice:** Run `task_status.py <task-id>` and `read_task.py <task-id> --include-dod`. Verify the changes/tests yourself before launching the next task in a multi-step plan.
7. **Stop if needed:** Run `stop_task.py <task-id>` (or `--caller <agent>` / `--all`) to terminate the detached process group cleanly.

## Writing `task.md` and `dod.md`

### `task.md` (Self-Contained Specification)
```markdown
# Task Definition — Generate Sliding-Window Rate Limiter Tests

## Goal
Add unit tests for `src/rate_limiter.rs` covering burst allowance, window reset, and concurrent callers.

## Context & Relevant Files
- Repo root: `/abs/path/to/repo`
- Read first: `src/rate_limiter.rs`, `src/config.rs`, `Cargo.toml`
- Existing conventions: use `#[tokio::test]` and existing `TestClock` helper in `src/test_utils.rs`.

## Scope & Constraints
- Touch ONLY: `src/rate_limiter.rs` (test module) or `tests/rate_limiter_tests.rs`.
- Do NOT change: public signatures in `src/rate_limiter.rs`, `Cargo.toml`, or unrelated modules.
- Edge cases: zero-limit config, exact window boundary timestamp, 10 concurrent tasks.

## Expected Deliverables
- New/updated unit tests in the allowed path.
- Milestone notes in `progress.md` and final summary in `result.md`.
```

### `dod.md` (Explicit Stop Criteria)
```markdown
# Definition of Done — Generate Sliding-Window Rate Limiter Tests

Complete ONLY the criteria below. When every box is verified with concrete evidence, write `result.md` and STOP immediately.

- [ ] Tests cover burst allowance, window reset, zero-limit config, boundary timestamp, and concurrent callers.
- [ ] No files outside `tests/rate_limiter_tests.rs` were modified (`git status --short` confirms).
- [ ] `cargo test rate_limiter` passes with 0 failures and 0 new warnings.
- [ ] `result.md` is written with `## Summary`, `## Definition of Done Check` (PASS/FAIL + evidence per item), `## Files Touched / Examined`, and `## Verification`.
```

## Good vs. Bad Delegation

- **Good (short, reachable, verifiable slice):**
  - *"Explore `backend/proxy/src/transforms/` in `--read-only` mode, map every transform and its unit tests, and write `artifacts/transforms-map.md`."*
  - *"Write unit tests for `src/parser.ts` covering malformed JSON, UTF-8 escapes, and empty input, and verify `npm test -- parser.test.ts` passes."*
- **Bad (oversized or vague — DO NOT delegate):**
  - *"Build the entire billing service, database migrations, frontend dashboard, and deploy scripts."* (Too big — break into small slices, verify each one, then delegate the next.)
  - *"Fix auth"* (No file paths, no scope, no DoD.)
  - Editing the exact same file concurrently with the main agent (assign disjoint files or use `--read-only`).
