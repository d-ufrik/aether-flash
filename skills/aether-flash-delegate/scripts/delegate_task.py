#!/usr/bin/env python3
"""Create or start a structured task in ~/.local/aether-flash/task-<id>/ and run Aether Pi in the background."""

from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
from pathlib import Path

from _common import (
    TASKS_ROOT,
    find_flash_cli,
    make_task_id,
    normalize_task_id,
    pid_alive,
    probe_flash,
    read_meta,
    tail_file,
    task_dir_for,
    utc_now,
    write_completion_envelope,
    write_meta,
)

DOD_HEADING_RE = re.compile(
    r"(?im)^##+\s+definition\s+of\s+done\b.*?(?=^##+\s+|\Z)",
    re.DOTALL,
)


def extract_dod_section(task_text: str) -> str | None:
    """Extract a '## Definition of Done' section from task.md if present."""
    match = DOD_HEADING_RE.search(task_text)
    if not match:
        return None
    section = match.group(0).strip()
    lines = [ln for ln in section.splitlines()[1:] if ln.strip() and not ln.strip().startswith("<!--")]
    if not lines:
        return None
    return section + "\n"


def has_real_content(text: str) -> bool:
    """Ensure a markdown file has real authored content and no leftover template placeholders."""
    if "<!--" in text:
        return False
    for line in text.splitlines():
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        if stripped in ("- [ ]", "* [ ]", "- [x]", "* [x]"):
            continue
        return True
    return False


def build_helper_rules(task_id: str, task_dir: Path, cwd: Path, caller: str, read_only: bool) -> str:
    mode_note = (
        "READ-ONLY MODE: Do NOT modify files in the working directory. Write all reports, findings, and generated artifacts exclusively inside the task directory."
        if read_only
        else "EDIT MODE: Apply requested code changes in the working directory cleanly, and store any reports, logs, or extra outputs inside the task directory's artifacts/ folder."
    )
    return f"""# Aether Flash Delegated Helper Mode (task-{task_id})

You are running in **non-interactive background helper mode**, delegated by `{caller}` via Aether Flash.
(This protocol applies ONLY to delegated tasks, never to interactive Aether Pi sessions.)

## Authoritative Task Files (READ THESE FIRST)
- **Task ID:** `{task_id}`
- **Task Directory:** `{task_dir}`
- **Task Definition:** `{task_dir}/task.md`  ← Read this completely before doing any work.
- **Definition of Done (DoD):** `{task_dir}/dod.md`  ← Read this before starting; stop as soon as every criterion is verified.
- **Working Directory:** `{cwd}`
- **Mode:** {mode_note}

## Execution & Stop Protocol
1. **Read `task.md` and `dod.md` first:** Never guess requirements from the CLI bootstrap prompt. Everything you need is in `{task_dir}/task.md` and `{task_dir}/dod.md`.
2. **Track progress:** As you complete major steps, append brief timestamped bullets to `{task_dir}/progress.md` so `{caller}` can inspect live progress at any time.
3. **Store artifacts:** Save any analyses, architecture notes, generated plans, diffs, or auxiliary files under `{task_dir}/artifacts/`.
4. **Verify every DoD item & STOP when done:** Check each criterion in `{task_dir}/dod.md` with concrete evidence (commands run, exit codes, files created/modified). As soon as all DoD criteria pass, write `{task_dir}/result.md` and **STOP immediately** — do NOT invent extra refactors, extra features, or out-of-scope edits.
5. **Write final deliverable:** Before exiting, you MUST write a self-contained `{task_dir}/result.md` containing:
   - `## Summary` — what you accomplished (1–3 crisp sentences)
   - `## Definition of Done Check` — each DoD item from `dod.md` marked `PASS` or `FAIL` with concrete evidence
   - `## Files Touched / Examined` — exact paths and what changed or was found
   - `## Verification` — exact commands run and their pass/fail output
   - `## Open Items / Notes for {caller}` — blockers, caveats, or follow-ups (if any)
6. **Stay scoped & self-sufficient:** Do not ask interactive follow-up questions. If blocked on a DoD item, document the exact blocker in `{task_dir}/result.md` and exit cleanly.
"""


def build_cli_bootstrap_prompt(task_id: str, task_dir: Path) -> str:
    """Short CLI pointer prompt so Aether Pi always reads task.md and dod.md from disk."""
    return (
        f"You have been assigned delegated task-{task_id} in non-interactive background helper mode.\n"
        f"Do NOT expect full instructions in this CLI message. Your complete specification lives on disk:\n"
        f"1. Read the full task definition first: {task_dir / 'task.md'}\n"
        f"2. Read the Definition of Done before starting: {task_dir / 'dod.md'}\n"
        f"3. Follow the reporting and stop rules in: {task_dir / 'helper_rules.md'}\n"
        f"Log milestones to {task_dir / 'progress.md'}, store extra outputs in {task_dir / 'artifacts/'}, "
        f"and as soon as every criterion in {task_dir / 'dod.md'} is verified, write {task_dir / 'result.md'} "
        f"(with PASS/FAIL evidence for each DoD item) and STOP immediately."
    )


def run_worker_mode(task_dir: Path, timeout_sec: int) -> int:
    """Internal detached worker entrypoint: executes Aether Pi with a short CLI pointer and updates meta.json."""
    meta = read_meta(task_dir)
    if not meta:
        return 1

    task_id = str(meta["task_id"])
    cli = Path(meta["cli_path"])
    cwd = Path(meta["cwd"])
    read_only = bool(meta.get("read_only"))
    helper_rules = task_dir / "helper_rules.md"
    session_dir = task_dir / "session"
    session_dir.mkdir(parents=True, exist_ok=True)

    meta["status"] = "running"
    meta["pid"] = os.getpid()
    meta["started_at"] = utc_now()
    write_meta(task_dir, meta)

    with (task_dir / "progress.md").open("a", encoding="utf-8") as prog:
        prog.write(f"- [{utc_now()}] Worker started (pid={os.getpid()}, cwd={cwd})\n")

    cli_prompt = build_cli_bootstrap_prompt(task_id, task_dir)
    cmd = [
        str(cli),
        "aether-pi",
        "-p",
        "--approve",
        "--offline",
        "--session-dir",
        str(session_dir),
        "--append-system-prompt",
        str(helper_rules),
    ]
    if read_only:
        cmd.extend(["--tools", "read,grep,find,ls,write"])
    cmd.extend(["--", cli_prompt])

    stdout_path = task_dir / "stdout.log"
    stderr_path = task_dir / "stderr.log"

    child_env = os.environ.copy()
    child_env["AETHER_FLASH_TASK_ID"] = task_id
    pi_agent_dir = task_dir / "pi-agent"
    pi_agent_dir.mkdir(parents=True, exist_ok=True)
    child_env["AETHER_FLASH_PI_DIR"] = str(pi_agent_dir)

    exit_code = 1
    error_msg: str | None = None
    try:
        with stdout_path.open("w", encoding="utf-8") as out_f, stderr_path.open("w", encoding="utf-8") as err_f:
            proc = subprocess.Popen(
                cmd,
                cwd=str(cwd),
                env=child_env,
                stdout=out_f,
                stderr=err_f,
                stdin=subprocess.DEVNULL,
            )
            meta["child_pid"] = proc.pid
            write_meta(task_dir, meta)
            try:
                exit_code = proc.wait(timeout=timeout_sec if timeout_sec > 0 else None)
            except subprocess.TimeoutExpired:
                proc.terminate()
                try:
                    proc.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    proc.kill()
                exit_code = 124
                error_msg = f"Task timed out after {timeout_sec}s"
    except Exception as exc:
        exit_code = 1
        error_msg = str(exc)

    result_path = task_dir / "result.md"
    if not result_path.is_file() or result_path.stat().st_size == 0:
        stdout_text = stdout_path.read_text(encoding="utf-8", errors="replace").strip() if stdout_path.is_file() else ""
        if stdout_text:
            result_path.write_text(
                f"# Task Result (Captured from Aether Pi Output)\n\n{stdout_text}\n",
                encoding="utf-8",
            )

    latest = read_meta(task_dir) or meta
    if latest.get("status") == "stopped":
        outcome = "STOPPED"
    elif exit_code == 124:
        latest["status"] = "failed"
        outcome = "TIMED_OUT"
    elif exit_code == 0 and result_path.is_file() and result_path.stat().st_size > 0:
        latest["status"] = "completed"
        outcome = "COMPLETED"
    else:
        latest["status"] = "failed"
        outcome = "FAILED"
        if not error_msg:
            err_tail = tail_file(stderr_path, 8).strip()
            error_msg = err_tail or f"Aether Pi exited with code {exit_code}"
    latest["outcome"] = outcome
    latest["exit_code"] = exit_code
    latest["finished_at"] = utc_now()
    if error_msg:
        latest["error"] = error_msg
    write_meta(task_dir, latest)
    write_completion_envelope(task_dir, latest, outcome, error_msg)

    with (task_dir / "progress.md").open("a", encoding="utf-8") as prog:
        prog.write(f"- [{utc_now()}] Worker finished (outcome={outcome}, exit_code={exit_code})\n")

    return exit_code


def check_preflight_and_capacity(skip_preflight: bool) -> tuple[dict, Path] | tuple[None, int]:
    flash = probe_flash()
    cli = find_flash_cli()

    if not skip_preflight:
        if not flash["running"]:
            print(
                f"Error: Aether Flash is not running ({flash['router_url']}). Start Aether Flash first.",
                file=sys.stderr,
            )
            return None, 1
        if not cli:
            print("Error: aether-flash CLI not found in /Applications/Aether Flash.app.", file=sys.stderr)
            return None, 2
        if not flash["model_ready"]:
            print(
                "Error: Aether Flash is running, but no model is ready. Start a model in Aether Flash first.",
                file=sys.stderr,
            )
            return None, 3
    elif not cli:
        print("Error: aether-flash CLI not found.", file=sys.stderr)
        return None, 2

    # HARD CONCURRENCY CAP: never exceed Aether Flash's configured max_concurrent_requests.
    active_count = int(flash["active_tasks_count"])
    max_concurrent = int(flash["max_concurrent_requests"])
    if active_count >= max_concurrent:
        ids = ", ".join(flash.get("active_task_ids") or []) or "unknown"
        print(
            f"Error: Concurrency limit reached ({active_count}/{max_concurrent} active tasks; "
            f"source={flash['concurrency_source']}). Active task(s): {ids}.\n"
            f"NEVER exceed Aether Flash's configured concurrent tasks limit. "
            f"Wait for an active task to finish (or stop one with stop_task.py) before delegating another.",
            file=sys.stderr,
        )
        return None, 4

    return flash, cli


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Delegate a file-defined background task (task.md + dod.md) to Aether Flash (Aether Pi)."
    )
    parser.add_argument("--worker", help=argparse.SUPPRESS)
    parser.add_argument(
        "--start",
        dest="start_task_id",
        help="Start a task directory previously scaffolded with init_task.py (reads task.md & dod.md from task-<id>/).",
    )
    parser.add_argument("--title", default="", help="Short human-readable task title.")
    parser.add_argument("--task-file", "--prompt-file", dest="task_file", help="Path to markdown file containing the full task definition (copied to task.md).")
    parser.add_argument("--prompt", help="Inline task definition (fallback; prefer writing task.md via init_task.py or --task-file).")
    parser.add_argument("--dod-file", help="Path to markdown file containing the Definition of Done (copied to dod.md).")
    parser.add_argument("--dod", help="Inline Definition of Done checklist (written to dod.md).")
    parser.add_argument("--cwd", default=os.getcwd(), help="Working directory for the task (default: current dir).")
    parser.add_argument("--caller", default="agent", help="Calling agent name (e.g. codex, claude, hermes, opencode, antigravity).")
    parser.add_argument("--id", dest="task_id", help="Optional custom task ID (default: auto-generated timestamp+hex).")
    parser.add_argument("--read-only", action="store_true", help="Restrict Aether Pi to read-only exploration tools.")
    parser.add_argument("--timeout", type=int, default=1800, help="Hard timeout in seconds (default: 1800; 0 = unlimited).")
    parser.add_argument("--skip-preflight", action="store_true", help="Skip Flash /health check (concurrency cap still enforced).")
    parser.add_argument("--json", action="store_true", help="Output task metadata as JSON.")
    args = parser.parse_args()

    if args.worker:
        return run_worker_mode(Path(args.worker), args.timeout)

    preflight = check_preflight_and_capacity(args.skip_preflight)
    if preflight[0] is None:
        return int(preflight[1])
    flash, cli = preflight

    if args.start_task_id:
        task_id = normalize_task_id(args.start_task_id)
        task_dir = task_dir_for(task_id)
        if not task_dir.is_dir():
            print(f"Error: task directory not found: {task_dir}", file=sys.stderr)
            return 1
        meta = read_meta(task_dir)
        if not meta:
            print(f"Error: meta.json missing in {task_dir}", file=sys.stderr)
            return 1
        if meta.get("status") in ("queued", "running") and pid_alive(meta.get("pid")):
            print(f"Error: task-{task_id} is already running (pid={meta.get('pid')}).", file=sys.stderr)
            return 1

        task_md_path = task_dir / "task.md"
        dod_md_path = task_dir / "dod.md"
        if not task_md_path.is_file():
            print(f"Error: missing task definition file: {task_md_path}", file=sys.stderr)
            return 1
        task_text = task_md_path.read_text(encoding="utf-8").strip()
        if not has_real_content(task_text):
            print(f"Error: {task_md_path} is empty or still has only template placeholders. Fill it in first.", file=sys.stderr)
            return 1

        if not dod_md_path.is_file() or not has_real_content(dod_md_path.read_text(encoding="utf-8")):
            extracted = extract_dod_section(task_text)
            if extracted:
                dod_md_path.write_text(extracted, encoding="utf-8")
            else:
                print(
                    f"Error: {dod_md_path} is missing or unfilled. Write a concrete Definition of Done so Aether Pi knows when to stop.",
                    file=sys.stderr,
                )
                return 1

        cwd = Path(meta["cwd"]).expanduser().resolve()
        if not cwd.is_dir():
            print(f"Error: working directory does not exist: {cwd}", file=sys.stderr)
            return 1
        caller = args.caller if args.caller != "agent" else str(meta.get("caller") or "agent")
        read_only = bool(meta.get("read_only")) or bool(args.read_only)
        title = args.title.strip() or str(meta.get("title") or task_text.splitlines()[0][:80])

        (task_dir / "helper_rules.md").write_text(
            build_helper_rules(task_id, task_dir, cwd, caller, read_only),
            encoding="utf-8",
        )
        with (task_dir / "progress.md").open("a", encoding="utf-8") as prog:
            prog.write(f"- [{utc_now()}] Queued by `{caller}`: {title}\n")

        meta.update(
            {
                "title": title,
                "caller": caller,
                "status": "queued",
                "read_only": read_only,
                "cwd": str(cwd),
                "task_file": str(task_md_path),
                "dod_file": str(dod_md_path),
                "cli_path": str(cli),
                "model": flash.get("active_model"),
                "context_tokens": flash.get("effective_context_tokens"),
                "max_concurrent_requests": flash.get("max_concurrent_requests"),
                "timeout_sec": args.timeout,
                "error": None,
            }
        )
        write_meta(task_dir, meta)
    else:
        if args.task_file:
            task_text = Path(args.task_file).expanduser().read_text(encoding="utf-8").strip()
        elif args.prompt:
            task_text = args.prompt.strip()
        elif not sys.stdin.isatty():
            task_text = sys.stdin.read().strip()
        else:
            parser.error("Provide --start <task-id> (recommended after init_task.py), --task-file, --prompt, or stdin.")

        if not has_real_content(task_text):
            parser.error("Task definition cannot be empty.")

        dod_text: str | None = None
        if args.dod_file:
            dod_text = Path(args.dod_file).expanduser().read_text(encoding="utf-8").strip()
        elif args.dod:
            dod_text = args.dod.strip()
        else:
            dod_text = extract_dod_section(task_text)

        if not dod_text or not has_real_content(dod_text):
            print(
                "Error: A Definition of Done is required so Aether Pi knows when to stop.\n"
                "Provide --dod-file <path>, --dod '<checklist>', include a '## Definition of Done' section in task.md, "
                "or use init_task.py to author task.md and dod.md inside the task directory.",
                file=sys.stderr,
            )
            return 1

        cwd = Path(args.cwd).expanduser().resolve()
        if not cwd.is_dir():
            print(f"Error: working directory does not exist: {cwd}", file=sys.stderr)
            return 1

        task_id = normalize_task_id(args.task_id) if args.task_id else make_task_id()
        TASKS_ROOT.mkdir(parents=True, exist_ok=True)
        task_dir = task_dir_for(task_id)
        if task_dir.exists():
            print(f"Error: task directory already exists: {task_dir}", file=sys.stderr)
            return 1

        (task_dir / "artifacts").mkdir(parents=True, exist_ok=True)
        (task_dir / "session").mkdir(parents=True, exist_ok=True)

        title = args.title.strip() or task_text.splitlines()[0].lstrip("# ").strip()[:80]
        task_md_path = task_dir / "task.md"
        dod_md_path = task_dir / "dod.md"
        task_md_path.write_text(task_text + "\n", encoding="utf-8")
        dod_md_path.write_text(dod_text.rstrip() + "\n", encoding="utf-8")
        (task_dir / "helper_rules.md").write_text(
            build_helper_rules(task_id, task_dir, cwd, args.caller, args.read_only),
            encoding="utf-8",
        )
        (task_dir / "progress.md").write_text(
            f"# Progress — task-{task_id}\n\n- [{utc_now()}] Queued by `{args.caller}`: {title}\n",
            encoding="utf-8",
        )

        meta = {
            "task_id": task_id,
            "title": title,
            "caller": args.caller,
            "status": "queued",
            "read_only": args.read_only,
            "cwd": str(cwd),
            "task_dir": str(task_dir),
            "task_file": str(task_md_path),
            "dod_file": str(dod_md_path),
            "cli_path": str(cli),
            "model": flash.get("active_model"),
            "context_tokens": flash.get("effective_context_tokens"),
            "max_concurrent_requests": flash.get("max_concurrent_requests"),
            "created_at": utc_now(),
            "started_at": None,
            "finished_at": None,
            "pid": None,
            "child_pid": None,
            "exit_code": None,
            "timeout_sec": args.timeout,
        }
        write_meta(task_dir, meta)

    # Spawn detached background worker so the calling agent returns immediately.
    worker_cmd = [
        sys.executable,
        str(Path(__file__).resolve()),
        "--worker",
        str(task_dir),
        "--timeout",
        str(args.timeout),
    ]
    worker = subprocess.Popen(
        worker_cmd,
        cwd=str(cwd),
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        start_new_session=True,
    )
    meta["pid"] = worker.pid
    write_meta(task_dir, meta)
    (task_dir / "runner.pid").write_text(f"{worker.pid}\n", encoding="utf-8")

    active_after = int(flash["active_tasks_count"]) + 1
    max_concurrent = int(flash["max_concurrent_requests"])

    if args.json:
        print(json.dumps(meta, indent=2))
    else:
        print(f"Delegated task-{task_id} in background (pid={worker.pid})")
        print(f"  Title:       {meta['title']}")
        print(f"  Caller:      {meta['caller']}")
        print(f"  Model:       {meta['model'] or 'active Flash model'}")
        print(f"  Mode:        {'read-only' if meta['read_only'] else 'read-write'}")
        print(f"  Concurrency: {active_after}/{max_concurrent} active")
        print(f"  Workdir:     {cwd}")
        print(f"  Task def:    {task_dir / 'task.md'}")
        print(f"  DoD:         {task_dir / 'dod.md'}")
        print(f"  Check later: python3 {Path(__file__).parent / 'read_task.py'} {task_id} --include-dod")
        print("  IMPORTANT:   Keep working on independent tasks now. Do NOT poll task_status.py in a loop.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
