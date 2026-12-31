#!/usr/bin/env python3
"""Check whether Aether Flash is running, ready, and has available concurrency slots."""

from __future__ import annotations

import argparse
import json
import sys

from _common import probe_flash


def main() -> int:
    parser = argparse.ArgumentParser(description="Check Aether Flash health, model readiness, and concurrency slots.")
    parser.add_argument("--json", action="store_true", help="Print machine-readable JSON.")
    args = parser.parse_args()

    info = probe_flash()
    if args.json:
        print(json.dumps(info, indent=2))
        if info.get("sandbox_blocked"):
            return 6
    else:
        if info.get("sandbox_blocked"):
            print(f"Aether Flash: BLOCKED BY SANDBOX ({info['router_url']})")
            print(f"  Reason: {info['error']}")
            print("  Fix: This agent's sandbox blocked loopback TCP to Aether Flash. Re-run with escalated/unsandboxed permissions (do NOT assume Flash is stopped).")
            return 6
        if not info["running"]:
            print(f"Aether Flash: NOT RUNNING ({info['router_url']})")
            if info["error"]:
                print(f"  Reason: {info['error']}")
            print("  Fix: Open Aether Flash.app and start a model before delegating tasks.")
            return 1
        print(f"Aether Flash: RUNNING (v{info['version'] or '?'}, {info['router_url']})")
        print(f"  CLI:         {info['cli_path'] or 'NOT FOUND'}")
        print(f"  Engine:      {info['engine_phase'] or 'unknown'}")
        if info["active_model"]:
            ctx = f" ({info['effective_context_tokens']:,} ctx)" if info["effective_context_tokens"] else ""
            print(f"  Model:       {info['active_model']}{ctx}")
        else:
            print("  Model:       none running")
        print(
            f"  Concurrency: {info['active_tasks_count']}/{info['max_concurrent_requests']} active "
            f"({info['available_slots']} slot(s) free; source={info['concurrency_source']}, host={info['host_memory_gb']} GB)"
        )
        if info.get("routing_mode"):
            print(f"  Routing:     {info['routing_mode']} (local={info.get('local_node_name') or 'local'})")
        if info.get("peers"):
            peer_bits = []
            for p in info["peers"]:
                st = "healthy" if p.get("healthy") else "offline"
                pm = p.get("model") or "idle"
                peer_bits.append(f"{p.get('name')} ({pm}, {p.get('in_flight', 0)}/{p.get('slots', 4)}, {st})")
            print(f"  Peers:       {', '.join(peer_bits)}")
        if info["active_task_ids"]:
            print(f"  Active IDs:  {', '.join(info['active_task_ids'])}")
        if not info["cli_path"]:
            print("  Fix: Install Aether Flash.app in /Applications (or set AETHER_FLASH_CLI).")
            return 2
        if not info["model_ready"]:
            print("  Fix: Start a model in Aether Flash (Models -> Run Model) before delegating.")
            return 3
        if info["available_slots"] <= 0:
            print(
                f"  Capacity:    FULL ({info['active_tasks_count']}/{info['max_concurrent_requests']}). "
                "Wait for a running task to finish or stop one before delegating more."
            )
            return 4

    if not info["running"]:
        return 1
    if not info["cli_path"]:
        return 2
    if not info["model_ready"]:
        return 3
    if info["available_slots"] <= 0:
        return 4
    return 0


if __name__ == "__main__":
    sys.exit(main())
