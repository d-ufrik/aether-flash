#!/usr/bin/env python3
"""List delegated Aether Flash tasks (filterable by caller agent or status)."""

from __future__ import annotations

import argparse
import json
import sys

from _common import list_all_task_dirs, reconcile_task


def main() -> int:
    parser = argparse.ArgumentParser(description="List delegated Aether Flash tasks.")
    parser.add_argument("--caller", help="Filter by calling agent name (e.g. codex, claude, hermes).")
    parser.add_argument("--status", choices=["queued", "running", "completed", "failed", "stopped"], help="Filter by status.")
    parser.add_argument("--limit", type=int, default=25, help="Maximum tasks to display (default: 25).")
    parser.add_argument("--json", action="store_true", help="Output JSON array.")
    args = parser.parse_args()

    tasks = []
    for d in list_all_task_dirs():
        meta = reconcile_task(d)
        if not meta:
            continue
        if args.caller and meta.get("caller") != args.caller:
            continue
        if args.status and meta.get("status") != args.status:
            continue
        tasks.append(meta)
        if len(tasks) >= args.limit:
            break

    if args.json:
        print(json.dumps(tasks, indent=2))
        return 0

    if not tasks:
        print("No matching Aether Flash tasks found in ~/.local/aether-flash/.")
        return 0

    print(f"{'TASK ID':<22} {'STATUS':<10} {'CALLER':<12} {'MODE':<10} {'TITLE'}")
    print("-" * 86)
    for t in tasks:
        mode = "read-only" if t.get("read_only") else "read-write"
        title = (t.get("title") or "")[:40]
        print(f"{t.get('task_id', '?'):<22} {t.get('status', '?'):<10} {t.get('caller', '?'):<12} {mode:<10} {title}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
