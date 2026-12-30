#!/usr/bin/env python3
"""Resume an interrupted or failed Aether Flash delegated task using its saved session."""

from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
from pathlib import Path

from _common import (
    find_flash_cli,
    pid_alive,
    probe_flash,
    read_meta,
    tail_file,
    task_dir_for,
    utc_now,
    write_completion_envelope,
    write_meta,
)


def run_resume_worker(task_dir: Path, resume_prompt: str, timeout_sec: int) -> int:
    meta = read_meta(task_dir)
    if not meta:
        return 1

    cli = Path(meta["cli_path"])
    cwd = Path(meta["cwd"])
    read_only = bool(meta.get("read_only"))
    helper_rules = task_dir / "helper_rules.md"
    session_dir = task_dir / "session"
    session_dir.mkdir(parents=True, exist_ok=True)

    meta["status"] = "running"
    meta["pid"] = os.getpid()
    meta["error"] = None
    meta["finished_at"] = None
    write_meta(task_dir, meta)

    with (task_dir / "progress.md").open("a", encoding="utf-8") as prog:
        prog.write(f"- [{utc_now()}] Resumed worker (pid={os.getpid()})\n")

    cmd = [
        str(cli),
        "aether-pi",
        "-p",
        "--continue",
        "--approve",
        "--offline",
        "--session-dir",
        str(session_dir),
        "--append-system-prompt",
        str(helper_rules),
    ]
    if read_only:
        cmd.extend(["--tools", "read,grep,find,ls,write"])
    cmd.extend(["--", resume_prompt])

    stdout_path = task_dir / "stdout.log"
    stderr_path = task_dir / "stderr.log"

    task_id = str(meta.get("task_id") or task_dir.name.removeprefix("task-"))
    child_env = os.environ.copy()
    child_env["AETHER_FLASH_TASK_ID"] = task_id
    pi_agent_dir = task_dir / "pi-agent"
    pi_agent_dir.mkdir(parents=True, exist_ok=True)
    child_env["AETHER_FLASH_PI_DIR"] = str(pi_agent_dir)

    exit_code = 1
    error_msg: str | None = None
    try:
        with stdout_path.open("a", encoding="utf-8") as out_f, stderr_path.open("a", encoding="utf-8") as err_f:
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
                error_msg = f"Resumed task timed out after {timeout_sec}s"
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
            error_msg = err_tail or f"Resumed Aether Pi exited with code {exit_code}"
    latest["outcome"] = outcome
    latest["exit_code"] = exit_code
    latest["finished_at"] = utc_now()
    if error_msg:
        latest["error"] = error_msg
    write_meta(task_dir, latest)
    write_completion_envelope(task_dir, latest, outcome, error_msg)

    with (task_dir / "progress.md").open("a", encoding="utf-8") as prog:
        prog.write(f"- [{utc_now()}] Resumed worker finished (outcome={outcome}, exit_code={exit_code})\n")
    return exit_code


def main() -> int:
    parser = argparse.ArgumentParser(description="Resume an interrupted Aether Flash delegated task.")
    parser.add_argument("--worker", help=argparse.SUPPRESS)
    parser.add_argument("task_id", nargs="?", help="Task ID to resume (with or without 'task-' prefix).")
    parser.add_argument(
        "--prompt",
        default="",
        help="Optional follow-up instruction for the resumed session.",
    )
    parser.add_argument("--timeout", type=int, default=1800, help="Timeout in seconds (default: 1800; 0 = unlimited).")
    parser.add_argument("--json", action="store_true", help="Output updated metadata as JSON.")
    args = parser.parse_args()

    if args.worker:
        return run_resume_worker(Path(args.worker), args.prompt, args.timeout)

    if not args.task_id:
        parser.error("Provide a task_id to resume.")

    tdir = task_dir_for(args.task_id)
    if not tdir.is_dir():
        print(f"Error: task not found: {tdir}", file=sys.stderr)
        return 1

    meta = read_meta(tdir)
    if meta.get("status") in ("queued", "running") and pid_alive(meta.get("pid")):
        print(f"Error: task-{meta.get('task_id')} is already running (pid={meta.get('pid')}).", file=sys.stderr)
        return 1

    flash = probe_flash()
    cli = find_flash_cli()
    if not flash["running"] or not flash["model_ready"] or not cli:
        print("Error: Aether Flash must be running with an active model ready before resuming.", file=sys.stderr)
        return 3

    active_count = int(flash["active_tasks_count"])
    max_concurrent = int(flash["max_concurrent_requests"])
    if active_count >= max_concurrent:
        ids = ", ".join(flash.get("active_task_ids") or []) or "unknown"
        print(
            f"Error: Concurrency limit reached ({active_count}/{max_concurrent} active tasks). Active: {ids}. "
            "Wait for an active task to finish or stop one before resuming.",
            file=sys.stderr,
        )
        return 4

    resume_prompt = args.prompt.strip() or (
        f"Continue from where you left off. Re-check {tdir / 'task.md'} and {tdir / 'dod.md'}, "
        f"finish any remaining unchecked DoD criteria, update {tdir / 'progress.md'}, write {tdir / 'result.md'} "
        f"with PASS/FAIL evidence for every DoD item, and STOP immediately once all DoD items pass."
    )

    meta["cli_path"] = str(cli)
    meta["model"] = flash.get("active_model")
    meta["status"] = "queued"
    write_meta(tdir, meta)

    worker = subprocess.Popen(
        [
            sys.executable,
            str(Path(__file__).resolve()),
            "--worker",
            str(tdir),
            "--prompt",
            resume_prompt,
            "--timeout",
            str(args.timeout),
        ],
        cwd=meta.get("cwd") or os.getcwd(),
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        start_new_session=True,
    )
    meta["pid"] = worker.pid
    write_meta(tdir, meta)
    (tdir / "runner.pid").write_text(f"{worker.pid}\n", encoding="utf-8")

    if args.json:
        print(json.dumps(meta, indent=2))
    else:
        print(f"Resumed task-{meta.get('task_id')} in background (pid={worker.pid})")
        print(f"  Check: python3 {Path(__file__).parent / 'task_status.py'} {meta.get('task_id')}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
