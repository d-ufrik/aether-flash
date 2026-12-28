#!/usr/bin/env python3
"""Create a structured task in ~/.local/aether-flash/task-<id>/ and run Aether Pi in the background."""

from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
from pathlib import Path

from _common import (
    TASKS_ROOT,
    find_flash_cli,
    make_task_id,
    normalize_task_id,
    probe_flash,
    read_meta,
    task_dir_for,
    utc_now,
    write_meta,
)


def build_helper_rules(task_id: str, task_dir: Path, cwd: Path, caller: str, read_only: bool) -> str:
    mode_note = (
        "READ-ONLY MODE: Do NOT modify files in the working directory. Write all reports, findings, and generated artifacts exclusively inside the task directory."
        if read_only
        else "EDIT MODE: Apply requested code changes in the working directory cleanly, and store any reports, logs, or extra outputs inside the task directory's artifacts/ folder."
    )
    return f"""# Aether Flash Delegated Helper Mode (task-{task_id})

You are running in **non-interactive background helper mode**, delegated by `{caller}` via Aether Flash.
(This protocol applies ONLY to delegated tasks, never to interactive Aether Pi sessions.)

## Task Workspace
- **Task ID:** `{task_id}`
- **Task Directory:** `{task_dir}`
- **Working Directory:** `{cwd}`
- **Mode:** {mode_note}

## Mandatory Documentation Rules
1. **Track progress:** As you complete major steps, append brief timestamped bullets to `{task_dir}/progress.md` so `{caller}` can inspect live progress at any time.
2. **Store artifacts:** Save any analyses, architecture notes, generated plans, diffs, or auxiliary files under `{task_dir}/artifacts/`.
3. **Write final deliverable:** Before finishing, you MUST write a clear, self-contained `{task_dir}/result.md` containing:
   - `## Summary` — what you accomplished (1–3 crisp sentences)
   - `## Files Touched / Examined` — exact paths and what changed or was found
   - `## Verification` — exact commands run and their pass/fail results (or why none applied)
   - `## Open Items / Notes for {caller}` — caveats, edge cases, or follow-ups
4. **Stay scoped & self-sufficient:** Do not ask interactive follow-up questions. If blocked, document the exact blocker in `{task_dir}/result.md` and exit cleanly.
"""


def run_worker_mode(task_dir: Path, timeout_sec: int) -> int:
    """Internal detached worker entrypoint: executes Aether Pi and updates meta.json."""
    meta = read_meta(task_dir)
    if not meta:
        return 1

    cli = Path(meta["cli_path"])
    cwd = Path(meta["cwd"])
    read_only = bool(meta.get("read_only"))
    prompt_text = (task_dir / "prompt.md").read_text(encoding="utf-8")
    helper_rules = task_dir / "helper_rules.md"
    session_dir = task_dir / "session"
    session_dir.mkdir(parents=True, exist_ok=True)

    meta["status"] = "running"
    meta["pid"] = os.getpid()
    meta["started_at"] = utc_now()
    write_meta(task_dir, meta)

    with (task_dir / "progress.md").open("a", encoding="utf-8") as prog:
        prog.write(f"- [{utc_now()}] Worker started (pid={os.getpid()}, cwd={cwd})\n")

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
        cmd.extend(["--tools", "read,grep,find,ls"])
    cmd.extend(["--", prompt_text])

    stdout_path = task_dir / "stdout.log"
    stderr_path = task_dir / "stderr.log"

    exit_code = 1
    error_msg: str | None = None
    try:
        with stdout_path.open("w", encoding="utf-8") as out_f, stderr_path.open("w", encoding="utf-8") as err_f:
            proc = subprocess.Popen(
                cmd,
                cwd=str(cwd),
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

    # If Aether Pi wrote output to stdout.log but forgot result.md, synthesize result.md
    # so the main agent always has a clean file to review.
    result_path = task_dir / "result.md"
    if not result_path.is_file() or result_path.stat().st_size == 0:
        stdout_text = stdout_path.read_text(encoding="utf-8", errors="replace").strip() if stdout_path.is_file() else ""
        if stdout_text:
            result_path.write_text(
                f"# Task Result (Captured from Aether Pi Output)\n\n{stdout_text}\n",
                encoding="utf-8",
            )

    # Reload meta in case stop_task.py already marked it stopped
    latest = read_meta(task_dir) or meta
    if latest.get("status") != "stopped":
        latest["status"] = "completed" if exit_code == 0 else "failed"
    latest["exit_code"] = exit_code
    latest["finished_at"] = utc_now()
    if error_msg:
        latest["error"] = error_msg
    write_meta(task_dir, latest)

    with (task_dir / "progress.md").open("a", encoding="utf-8") as prog:
        prog.write(f"- [{utc_now()}] Worker finished (status={latest['status']}, exit_code={exit_code})\n")

    return exit_code


def main() -> int:
    parser = argparse.ArgumentParser(description="Delegate a background task to Aether Flash (Aether Pi).")
    parser.add_argument("--worker", help=argparse.SUPPRESS)
    parser.add_argument("--title", default="", help="Short human-readable task title.")
    parser.add_argument("--prompt", help="Full structured task brief for Aether Pi.")
    parser.add_argument("--prompt-file", help="Path to a markdown/text file containing the task brief.")
    parser.add_argument("--cwd", default=os.getcwd(), help="Working directory for the task (default: current dir).")
    parser.add_argument("--caller", default="agent", help="Calling agent name (e.g. codex, claude, hermes, opencode, antigravity).")
    parser.add_argument("--id", dest="task_id", help="Optional custom task ID (default: auto-generated timestamp+hex).")
    parser.add_argument("--read-only", action="store_true", help="Restrict Aether Pi to read-only exploration tools.")
    parser.add_argument("--timeout", type=int, default=1800, help="Hard timeout in seconds (default: 1800; 0 = unlimited).")
    parser.add_argument("--skip-preflight", action="store_true", help="Skip Flash /health check.")
    parser.add_argument("--json", action="store_true", help="Output task metadata as JSON.")
    args = parser.parse_args()

    if args.worker:
        return run_worker_mode(Path(args.worker), args.timeout)

    if args.prompt_file:
        prompt_text = Path(args.prompt_file).expanduser().read_text(encoding="utf-8").strip()
    elif args.prompt:
        prompt_text = args.prompt.strip()
    elif not sys.stdin.isatty():
        prompt_text = sys.stdin.read().strip()
    else:
        parser.error("Provide --prompt, --prompt-file, or pipe the prompt via stdin.")

    if not prompt_text:
        parser.error("Task prompt cannot be empty.")

    cwd = Path(args.cwd).expanduser().resolve()
    if not cwd.is_dir():
        print(f"Error: working directory does not exist: {cwd}", file=sys.stderr)
        return 1

    flash = probe_flash()
    cli = find_flash_cli()
    if not args.skip_preflight:
        if not flash["running"]:
            print(f"Error: Aether Flash is not running ({flash['router_url']}). Start Aether Flash first.", file=sys.stderr)
            return 1
        if not cli:
            print("Error: aether-flash CLI not found in /Applications/Aether Flash.app.", file=sys.stderr)
            return 2
        if not flash["model_ready"]:
            print("Error: Aether Flash is running, but no model is ready. Start a model in Aether Flash first.", file=sys.stderr)
            return 3
    elif not cli:
        print("Error: aether-flash CLI not found.", file=sys.stderr)
        return 2

    task_id = normalize_task_id(args.task_id) if args.task_id else make_task_id()
    TASKS_ROOT.mkdir(parents=True, exist_ok=True)
    task_dir = task_dir_for(task_id)
    if task_dir.exists():
        print(f"Error: task directory already exists: {task_dir}", file=sys.stderr)
        return 1

    (task_dir / "artifacts").mkdir(parents=True, exist_ok=True)
    (task_dir / "session").mkdir(parents=True, exist_ok=True)

    title = args.title.strip() or prompt_text.splitlines()[0][:80]
    (task_dir / "prompt.md").write_text(prompt_text + "\n", encoding="utf-8")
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
        "cli_path": str(cli),
        "model": flash.get("active_model"),
        "context_tokens": flash.get("effective_context_tokens"),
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

    if args.json:
        print(json.dumps(meta, indent=2))
    else:
        print(f"Delegated task-{task_id} in background (pid={worker.pid})")
        print(f"  Title:    {title}")
        print(f"  Caller:   {args.caller}")
        print(f"  Model:    {meta['model'] or 'active Flash model'}")
        print(f"  Mode:     {'read-only' if args.read_only else 'read-write'}")
        print(f"  Workdir:  {cwd}")
        print(f"  Task dir: {task_dir}")
        print(f"  Check:    python3 {Path(__file__).parent / 'task_status.py'} {task_id}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
