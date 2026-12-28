#!/usr/bin/env python3
"""Stop one delegated Aether Flash task, all tasks for a caller agent, or all running tasks."""

from __future__ import annotations

import argparse
import sys

from _common import (
    list_all_task_dirs,
    reconcile_task,
    task_dir_for,
    terminate_process_group,
    utc_now,
    write_completion_envelope,
    write_meta,
)


def stop_one(tdir) -> bool:
    meta = reconcile_task(tdir)
    if not meta:
        return False
    if meta.get("status") not in ("queued", "running"):
        print(f"task-{meta.get('task_id')}: already {meta.get('status')}")
        return False
    pid = meta.get("pid")
    killed = terminate_process_group(pid) if pid else False
    meta["status"] = "stopped"
    meta["outcome"] = "STOPPED"
    meta["finished_at"] = utc_now()
    write_meta(tdir, meta)
    write_completion_envelope(tdir, meta, "STOPPED")
    with (tdir / "progress.md").open("a", encoding="utf-8") as prog:
        prog.write(f"- [{utc_now()}] Stopped by caller\n")
    print(f"Stopped task-{meta.get('task_id')} (pid={pid}, signal_sent={killed})")
    return True


def main() -> int:
    parser = argparse.ArgumentParser(description="Stop running Aether Flash delegated tasks.")
    parser.add_argument("task_id", nargs="?", help="Specific task ID to stop.")
    parser.add_argument("--caller", help="Stop all running tasks started by this caller agent.")
    parser.add_argument("--all", action="store_true", help="Stop ALL running delegated tasks.")
    args = parser.parse_args()

    if not args.task_id and not args.caller and not args.all:
        parser.error("Provide a task_id, --caller <agent>, or --all.")

    if args.task_id:
        tdir = task_dir_for(args.task_id)
        if not tdir.is_dir():
            print(f"Error: task not found: {tdir}", file=sys.stderr)
            return 1
        stop_one(tdir)
        return 0

    stopped = 0
    for tdir in list_all_task_dirs():
        meta = reconcile_task(tdir)
        if not meta or meta.get("status") not in ("queued", "running"):
            continue
        if args.caller and meta.get("caller") != args.caller:
            continue
        if stop_one(tdir):
            stopped += 1
    if stopped == 0:
        print("No running tasks matched.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
