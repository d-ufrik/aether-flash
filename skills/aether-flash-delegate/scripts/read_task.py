#!/usr/bin/env python3
"""Read the final result, DoD, progress notes, and artifacts of a delegated Aether Flash task."""

from __future__ import annotations

import argparse
import sys

from _common import read_completion_envelope, reconcile_task, tail_file, task_dir_for


def main() -> int:
    parser = argparse.ArgumentParser(description="Read the result and artifacts of a delegated Aether Flash task.")
    parser.add_argument("task_id", help="Task ID (with or without 'task-' prefix).")
    parser.add_argument("--include-dod", action="store_true", help="Also print dod.md for side-by-side verification.")
    parser.add_argument("--include-logs", action="store_true", help="Also print stdout.log and stderr.log tails.")
    args = parser.parse_args()

    tdir = task_dir_for(args.task_id)
    if not tdir.is_dir():
        print(f"Error: task not found: {tdir}", file=sys.stderr)
        return 1

    meta = reconcile_task(tdir)
    envelope = read_completion_envelope(tdir)
    outcome = envelope.get("outcome") or meta.get("outcome") or str(meta.get("status", "UNKNOWN")).upper()
    print(f"# task-{meta.get('task_id')} — {meta.get('title')} [{outcome}]")
    if envelope.get("duration_sec") is not None or meta.get("exit_code") is not None:
        print(f"Outcome:  {outcome} | exit_code={meta.get('exit_code')} | duration={envelope.get('duration_sec')}s")
    if envelope.get("error") or meta.get("error"):
        print(f"Error:    {envelope.get('error') or meta.get('error')}")
    print(f"Task dir: {tdir}")
    if (tdir / "task.md").is_file():
        print(f"Task def: {tdir / 'task.md'}")
    if (tdir / "dod.md").is_file():
        print(f"DoD:      {tdir / 'dod.md'}")

    artifacts_dir = tdir / "artifacts"
    if artifacts_dir.is_dir():
        items = sorted(p for p in artifacts_dir.iterdir())
        if items:
            print("Artifacts:")
            for item in items:
                print(f"  - {item}")

    if args.include_dod and (tdir / "dod.md").is_file():
        print("\n--- dod.md ---")
        print((tdir / "dod.md").read_text(encoding="utf-8", errors="replace").rstrip())

    result_path = tdir / "result.md"
    if result_path.is_file() and result_path.stat().st_size > 0:
        print("\n--- result.md ---")
        print(result_path.read_text(encoding="utf-8", errors="replace").rstrip())
    else:
        print("\n(result.md is not written yet — showing progress.md and stdout.log tail)")
        prog = tail_file(tdir / "progress.md", 30)
        if prog:
            print("\n--- progress.md ---")
            print(prog)
        out = tail_file(tdir / "stdout.log", 40)
        if out:
            print("\n--- stdout.log (tail) ---")
            print(out)

    if args.include_logs:
        out = tail_file(tdir / "stdout.log", 60)
        err = tail_file(tdir / "stderr.log", 40)
        if out:
            print("\n--- stdout.log ---")
            print(out)
        if err:
            print("\n--- stderr.log ---")
            print(err)
    return 0


if __name__ == "__main__":
    sys.exit(main())
