#!/usr/bin/env python3
"""Check whether Aether Flash is running and has a model ready for delegation."""

from __future__ import annotations

import argparse
import json
import sys

from _common import probe_flash


def main() -> int:
    parser = argparse.ArgumentParser(description="Check Aether Flash health and active model readiness.")
    parser.add_argument("--json", action="store_true", help="Print machine-readable JSON.")
    args = parser.parse_args()

    info = probe_flash()
    if args.json:
        print(json.dumps(info, indent=2))
    else:
        if not info["running"]:
            print(f"Aether Flash: NOT RUNNING ({info['router_url']})")
            if info["error"]:
                print(f"  Reason: {info['error']}")
            print("  Fix: Open Aether Flash.app and start a model before delegating tasks.")
            return 1
        print(f"Aether Flash: RUNNING (v{info['version'] or '?'}, {info['router_url']})")
        print(f"  CLI:     {info['cli_path'] or 'NOT FOUND'}")
        print(f"  Engine:  {info['engine_phase'] or 'unknown'}")
        if info["active_model"]:
            ctx = f" ({info['effective_context_tokens']:,} ctx)" if info["effective_context_tokens"] else ""
            print(f"  Model:   {info['active_model']}{ctx}")
        else:
            print("  Model:   none running")
        if not info["cli_path"]:
            print("  Fix: Install Aether Flash.app in /Applications (or set AETHER_FLASH_CLI).")
            return 2
        if not info["model_ready"]:
            print("  Fix: Start a model in Aether Flash (Models -> Run Model) before delegating.")
            return 3
    if not info["running"]:
        return 1
    if not info["cli_path"]:
        return 2
    if not info["model_ready"]:
        return 3
    return 0


if __name__ == "__main__":
    sys.exit(main())
