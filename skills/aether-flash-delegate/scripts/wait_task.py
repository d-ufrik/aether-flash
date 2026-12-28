#!/usr/bin/env python3
"""Block locally at $0 LLM tokens until a delegated task finishes, then print its completion envelope + result."""

from __future__ import annotations

import argparse
import json
import sys
import time

from _common import pid_alive, read_completion_envelope, reconcile_task, task_dir_for


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Wait locally (without burning LLM turns) for a delegated task to finish and return its completion envelope."
    )
    parser.add_argument("task_id", help="Task ID (with or without 'task-' prefix).")
    parser.add_argument("--timeout", type=int, default=600, help="Max seconds to wait (default: 600; 0 = wait forever).")
    parser.add_argument("--poll-interval", type=float, default=2.0, help="Local sleep interval in seconds (default: 2.0).")
    parser.add_argument("--json", action="store_true", help="Output completion envelope as JSON.")
    args = parser.parse_args()

    tdir = task_dir_for(args.task_id)
    if not tdir.is_dir():
        print(f"Error: task not found: {tdir}", file=sys.stderr)
        return 1

    deadline = (time.monotonic() + args.timeout) if args.timeout > 0 else None
    while True:
        meta = reconcile_task(tdir)
        status = meta.get("status")
        if status not in ("queued", "running") or not pid_alive(meta.get("pid")):
            break
        if deadline is not None and time.monotonic() >= deadline:
            payload = {
                "task_id": meta.get("task_id"),
                "outcome": "STILL_RUNNING",
                "status": status,
                "pid": meta.get("pid"),
                "message": f"Task still running after {args.timeout}s wait. Continue independent work and check later.",
            }
            if args.json:
                print(json.dumps(payload, indent=2))
            else:
                print(f"STILL_RUNNING: task-{meta.get('task_id')} is still active after {args.timeout}s.")
            return 124
        time.sleep(max(0.5, args.poll_interval))

    env = read_completion_envelope(tdir) or {
        "task_id": meta.get("task_id"),
        "title": meta.get("title"),
        "caller": meta.get("caller"),
        "outcome": meta.get("outcome") or str(meta.get("status", "UNKNOWN")).upper(),
        "exit_code": meta.get("exit_code"),
        "result_ready": (tdir / "result.md").is_file(),
        "result_path": str(tdir / "result.md"),
        "error": meta.get("error"),
        "finished_at": meta.get("finished_at"),
    }

    if args.json:
        print(json.dumps(env, indent=2))
    else:
        print(f"OUTCOME: {env.get('outcome')} (task-{env.get('task_id')}, exit_code={env.get('exit_code')}, duration={env.get('duration_sec')}s)")
        if env.get("error"):
            print(f"ERROR:   {env.get('error')}")
        if env.get("artifacts"):
            print(f"ARTIFACTS: {', '.join(env['artifacts'])}")
        result_path = tdir / "result.md"
        if result_path.is_file() and result_path.stat().st_size > 0:
            print("\n--- result.md ---")
            print(result_path.read_text(encoding="utf-8", errors="replace").rstrip())

    return 0 if env.get("outcome") == "COMPLETED" else 1


if __name__ == "__main__":
    sys.exit(main())
