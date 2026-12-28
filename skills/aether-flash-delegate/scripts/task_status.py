#!/usr/bin/env python3
"""Inspect live status, progress, and recent output of a delegated Aether Flash task."""

from __future__ import annotations

import argparse
import json
import sys

from _common import pid_alive, read_completion_envelope, reconcile_task, tail_file, task_dir_for


def main() -> int:
    parser = argparse.ArgumentParser(description="Check status and progress of a delegated Aether Flash task.")
    parser.add_argument("task_id", help="Task ID (with or without 'task-' prefix).")
    parser.add_argument("--lines", type=int, default=15, help="Tail lines of progress/logs to show (default: 15).")
    parser.add_argument("--json", action="store_true", help="Output JSON.")
    args = parser.parse_args()

    tdir = task_dir_for(args.task_id)
    if not tdir.is_dir():
        print(f"Error: task not found: {tdir}", file=sys.stderr)
        return 1

    meta = reconcile_task(tdir)
    envelope = read_completion_envelope(tdir)
    outcome = envelope.get("outcome") or meta.get("outcome") or (
        "RUNNING" if meta.get("status") in ("queued", "running") else str(meta.get("status", "UNKNOWN")).upper()
    )
    result_path = tdir / "result.md"
    task_path = tdir / "task.md"
    dod_path = tdir / "dod.md"
    artifacts_dir = tdir / "artifacts"
    artifacts = sorted(p.name for p in artifacts_dir.iterdir()) if artifacts_dir.is_dir() else []

    payload = {
        **meta,
        "outcome": outcome,
        "completion": envelope or None,
        "alive": pid_alive(meta.get("pid")),
        "task_file_exists": task_path.is_file(),
        "dod_file_exists": dod_path.is_file(),
        "result_ready": result_path.is_file() and result_path.stat().st_size > 0,
        "artifacts": artifacts,
        "progress_tail": tail_file(tdir / "progress.md", args.lines),
        "stderr_tail": tail_file(tdir / "stderr.log", min(args.lines, 10)),
    }

    if args.json:
        print(json.dumps(payload, indent=2))
        return 0

    print(f"Task:     task-{meta.get('task_id')}")
    print(f"Outcome:  {outcome} (status={meta.get('status')}, pid={meta.get('pid')}, alive={payload['alive']})")
    print(f"Caller:   {meta.get('caller')} | Model: {meta.get('model') or '?'}")
    print(f"Workdir:  {meta.get('cwd')}")
    print(f"Task dir: {tdir}")
    if payload["task_file_exists"]:
        print(f"Task def: {task_path}")
    if payload["dod_file_exists"]:
        print(f"DoD:      {dod_path}")
    print(f"Created:  {meta.get('created_at')} | Started: {meta.get('started_at')} | Finished: {meta.get('finished_at')}")
    if meta.get("exit_code") is not None:
        print(f"Exit:     {meta.get('exit_code')}")
    if meta.get("error"):
        print(f"Error:    {meta.get('error')}")
    print(f"Result:   {'READY (' + str(result_path) + ')' if payload['result_ready'] else 'not written yet'}")
    if artifacts:
        print(f"Artifacts: {', '.join(artifacts)}")
    if payload["progress_tail"]:
        print("\n--- Progress ---")
        print(payload["progress_tail"])
    if payload["stderr_tail"]:
        print("\n--- Stderr (tail) ---")
        print(payload["stderr_tail"])
    return 0


if __name__ == "__main__":
    sys.exit(main())
