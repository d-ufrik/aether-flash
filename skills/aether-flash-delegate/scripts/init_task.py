#!/usr/bin/env python3
"""Initialize a draft task directory with task.md and dod.md templates before launching."""

from __future__ import annotations

import argparse
import json
import os
import sys
from pathlib import Path

from _common import TASKS_ROOT, make_task_id, normalize_task_id, task_dir_for, utc_now, write_meta

TASK_TEMPLATE = """# Task Definition — {title}

## Goal
<!-- One short, concrete, reachable outcome (1-5 files, single verifiable slice — never a whole project). -->

## Context & Relevant Files
- Repo root: `{cwd}`
- Read first:
- Existing conventions & patterns:

## Scope & Constraints
- Mode: {mode}
- Touch ONLY:
- Do NOT change:
- Edge cases to handle:

## Expected Deliverables
- Exact files to create/edit (or report path under `artifacts/`):
- Update `progress.md` at major milestones.
- Write final summary & DoD verification in `result.md`.
"""

DOD_TEMPLATE = """# Definition of Done — {title}

Complete ONLY the criteria below. When every box is satisfied and verified with concrete evidence, write `result.md` and STOP immediately (do not add extra refactors or out-of-scope work).

- [ ] <!-- Criterion 1: exact file/function/report created or updated -->
- [ ] <!-- Criterion 2: exact verification command passes (e.g. `pytest tests/test_foo.py`, `cargo test ...`) -->
- [ ] <!-- Criterion 3: `result.md` written with summary, files touched, and exact verification output -->
"""


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Scaffold ~/.local/aether-flash/task-<id>/ with task.md and dod.md for the main agent to fill in."
    )
    parser.add_argument("--title", required=True, help="Short human-readable task title.")
    parser.add_argument("--cwd", default=os.getcwd(), help="Working directory for the task (default: current dir).")
    parser.add_argument("--caller", default="agent", help="Calling agent name (e.g. codex, claude, hermes, opencode, antigravity).")
    parser.add_argument("--id", dest="task_id", help="Optional custom task ID.")
    parser.add_argument("--read-only", action="store_true", help="Restrict Aether Pi to read-only exploration tools.")
    parser.add_argument("--target", help="Optional target node: auto, local, remote, or a paired LAN peer name (e.g. sun).")
    parser.add_argument("--json", action="store_true", help="Output task metadata and file paths as JSON.")
    args = parser.parse_args()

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

    title = args.title.strip()
    mode = "READ-ONLY (do not edit repo files)" if args.read_only else "READ-WRITE (scoped edits allowed)"
    task_md = task_dir / "task.md"
    dod_md = task_dir / "dod.md"
    task_md.write_text(TASK_TEMPLATE.format(title=title, cwd=cwd, mode=mode), encoding="utf-8")
    dod_md.write_text(DOD_TEMPLATE.format(title=title), encoding="utf-8")
    (task_dir / "progress.md").write_text(
        f"# Progress — task-{task_id}\n\n- [{utc_now()}] Initialized draft by `{args.caller}`: {title}\n",
        encoding="utf-8",
    )

    meta = {
        "task_id": task_id,
        "title": title,
        "caller": args.caller,
        "status": "draft",
        "read_only": args.read_only,
        "target": args.target.strip() if args.target else None,
        "cwd": str(cwd),
        "task_dir": str(task_dir),
        "task_file": str(task_md),
        "dod_file": str(dod_md),
        "created_at": utc_now(),
        "started_at": None,
        "finished_at": None,
        "pid": None,
        "child_pid": None,
        "exit_code": None,
    }
    write_meta(task_dir, meta)

    if args.json:
        print(json.dumps(meta, indent=2))
    else:
        print(f"Initialized task-{task_id}")
        print(f"  Task dir:  {task_dir}")
        print(f"  Task file: {task_md}")
        print(f"  DoD file:  {dod_md}")
        print(f"Next: fill in task.md and dod.md, then run:")
        print(f"  python3 {Path(__file__).parent / 'delegate_task.py'} --start {task_id}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
