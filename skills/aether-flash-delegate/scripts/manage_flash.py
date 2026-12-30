#!/usr/bin/env python3
"""Manage Aether Flash engine lifecycle (status, start, stop) via the aether-flash CLI."""

from __future__ import annotations

import argparse
import json
import subprocess
import sys

from _common import SUPPORT_DIR, find_flash_cli


def agent_control_allowed() -> bool:
    cfg = SUPPORT_DIR / "agent_control.json"
    if not cfg.is_file():
        return True
    try:
        data = json.loads(cfg.read_text(encoding="utf-8"))
        return bool(data.get("allow_agent_engine_control", True))
    except Exception:
        return True


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Manage Aether Flash local inference engine (status, start, stop) via aether-flash CLI."
    )
    parser.add_argument("action", choices=["status", "start", "stop"], help="Engine action to run.")
    parser.add_argument("--model", help="Optional model alias, family, or engine_id for 'start'.")
    args = parser.parse_args()

    cli = find_flash_cli()
    if not cli:
        print(
            "Error: aether-flash CLI not found in /Applications/Aether Flash.app (or PATH).",
            file=sys.stderr,
        )
        return 2

    if args.action in ("start", "stop") and not agent_control_allowed():
        print(
            "Error: Agent engine control is disabled in Aether Flash Settings "
            "(enable 'Allow agents to start & stop the local model' to permit start/stop).",
            file=sys.stderr,
        )
        return 5

    cmd = [str(cli), args.action]
    if args.action == "start" and args.model:
        cmd.extend(["--model", args.model])

    proc = subprocess.run(cmd)
    return proc.returncode


if __name__ == "__main__":
    sys.exit(main())
