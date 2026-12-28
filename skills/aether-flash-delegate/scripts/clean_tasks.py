#!/usr/bin/env python3
"""Prune old finished/stopped/failed Aether Flash task directories (never touches running tasks)."""

from __future__ import annotations

import argparse
import shutil
import sys
from datetime import datetime, timedelta, timezone

from _common import list_all_task_dirs, reconcile_task, task_dir_for


def parse_iso(ts: str | None) -> datetime | None:
    if not ts:
        return None
    try:
        return datetime.strptime(ts, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)
    except Exception:
        return None


def main() -> int:
    parser = argparse.ArgumentParser(description="Clean up finished Aether Flash task directories.")
    parser.add_argument("--task-id", help="Delete one specific finished task directory.")
    parser.add_argument("--older-than-days", type=float, default=7.0, help="Delete finished tasks older than N days (default: 7).")
    parser.add_argument("--dry-run", action="store_true", help="Show what would be deleted without removing anything.")
    args = parser.parse_args()

    if args.task_id:
        tdir = task_dir_for(args.task_id)
        if not tdir.is_dir():
            print(f"Error: task not found: {tdir}", file=sys.stderr)
            return 1
        meta = reconcile_task(tdir)
        if meta.get("status") in ("queued", "running"):
            print(f"Refusing to delete running task-{meta.get('task_id')}. Stop it first.", file=sys.stderr)
            return 1
        if args.dry_run:
            print(f"[dry-run] Would delete {tdir}")
        else:
            shutil.rmtree(tdir)
            print(f"Deleted {tdir}")
        return 0

    cutoff = datetime.now(timezone.utc) - timedelta(days=args.older_than_days)
    removed = 0
    for tdir in list_all_task_dirs():
        meta = reconcile_task(tdir)
        if meta.get("status") in ("queued", "running"):
            continue
        ts = parse_iso(meta.get("finished_at") or meta.get("created_at"))
        if ts and ts < cutoff:
            if args.dry_run:
                print(f"[dry-run] Would delete {tdir} ({meta.get('status')}, {meta.get('created_at')})")
            else:
                shutil.rmtree(tdir)
                print(f"Deleted {tdir}")
            removed += 1
    if removed == 0:
        print("No finished tasks matched cleanup criteria.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
