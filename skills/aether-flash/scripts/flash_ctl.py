#!/usr/bin/env python3
"""Resilient control script for Aether Flash (stdlib-only Python 3.9+).

Auto-discovers the active loopback router from:
  ~/Library/Application Support/Aether Flash/runtime.json
and authenticates using the local 0600 admin.key.

Supports --detached mode for stop/restart/switch so a coding agent powered by
Aether Flash can finish its reply cleanly before the model restarts.
"""
import argparse
import json
import os
import subprocess
import sys
import time
import urllib.error
import urllib.request

SUPPORT_DIR = os.path.expanduser(
    os.environ.get("AETHER_FLASH_DATA_DIR", "~/Library/Application Support/Aether Flash")
)
LOG_PATH = os.path.join(SUPPORT_DIR, "flash-ctl-last.log")


def load_connection():
    rt_path = os.path.join(SUPPORT_DIR, "runtime.json")
    bind = "127.0.0.1:8281"
    if os.path.isfile(rt_path):
        try:
            bind = json.load(open(rt_path, encoding="utf-8")).get("local_bind") or bind
        except Exception:
            pass
    key_path = os.path.join(SUPPORT_DIR, "admin.key")
    key = None
    if os.path.isfile(key_path):
        key = open(key_path, encoding="utf-8").read().strip()
    return "http://" + bind, key


def api(base, key, path, method="GET", body=None, auth=True, timeout=30):
    data = json.dumps(body).encode("utf-8") if body is not None else None
    headers = {}
    if data is not None:
        headers["Content-Type"] = "application/json"
    if auth and key:
        headers["Authorization"] = "Bearer " + key
    last_err = None
    for attempt in range(3):
        try:
            req = urllib.request.Request(base + path, data=data, headers=headers, method=method)
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                raw = resp.read().decode("utf-8")
                return resp.status, (json.loads(raw) if raw.strip() else {})
        except urllib.error.HTTPError as exc:
            err_body = exc.read().decode("utf-8", errors="replace")
            raise RuntimeError("HTTP %d on %s %s: %s" % (exc.code, method, path, err_body.strip()))
        except Exception as exc:
            last_err = exc
            if attempt < 2:
                time.sleep(0.4)
    raise RuntimeError("Aether Flash is not reachable at %s (%s). Start Aether Flash first." % (base, last_err))


def resolve_model_target(base, key, requested):
    _, cat = api(base, key, "/api/catalog")
    models = cat.get("models", [])
    if requested:
        req_low = requested.lower()
        for m in models:
            if m["alias"].lower() == req_low or m["engine_id"].lower() == req_low or m["family"].lower() == req_low:
                if m.get("installed"):
                    return m
        raise RuntimeError("Installed model not found matching %r. Run 'flash_ctl.py models' to list installed models." % requested)
    _, rec = api(base, key, "/api/catalog/recommend")
    primary = rec.get("primary")
    if primary and primary.get("installed"):
        return primary
    for m in models:
        if m.get("installed") and m.get("eligible_on_host"):
            return m
    raise RuntimeError("No installed compatible models found. Download a model in Aether Flash -> Models first.")


def wait_until_phase(base, key, target_phases, timeout_s=180, log_fn=print):
    deadline = time.time() + timeout_s
    while time.time() < deadline:
        _, es = api(base, key, "/api/engine/status")
        phase = es.get("phase", "unknown")
        if phase in target_phases:
            return es
        if phase == "failed":
            raise RuntimeError("Engine failed: %s" % (es.get("error") or es))
        time.sleep(2)
    raise RuntimeError("Timed out after %ds waiting for engine phase %s" % (timeout_s, target_phases))


def spawn_detached(worker_args, delay_s):
    os.makedirs(SUPPORT_DIR, exist_ok=True)
    cmd = [sys.executable, os.path.abspath(__file__), "--_worker", "--delay", str(delay_s)] + worker_args
    with open(LOG_PATH, "w", encoding="utf-8") as lf:
        lf.write("[%s] Scheduled detached action: %s (delay=%ss)\n" % (
            time.strftime("%Y-%m-%d %H:%M:%S"), " ".join(worker_args), delay_s
        ))
    subprocess.Popen(
        cmd,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        start_new_session=True,
        close_fds=True,
    )
    print(json.dumps({
        "scheduled": True,
        "detached": True,
        "delay_seconds": delay_s,
        "action": worker_args,
        "log_file": LOG_PATH,
        "note": "Detached worker will execute after the delay so the active agent response can finish cleanly.",
    }, indent=2))


def run_worker(args):
    def log(msg):
        with open(LOG_PATH, "a", encoding="utf-8") as lf:
            lf.write("[%s] %s\n" % (time.strftime("%Y-%m-%d %H:%M:%S"), msg))
    try:
        if args.delay > 0:
            log("Sleeping %.1fs before executing %s..." % (args.delay, args.command))
            time.sleep(args.delay)
        base, key = load_connection()
        if args.command == "stop":
            api(base, key, "/api/engine/stop", method="POST", body={})
            es = wait_until_phase(base, key, {"stopped"}, timeout_s=60, log_fn=log)
            log("STOP COMPLETE: phase=%s" % es.get("phase"))
        elif args.command in ("restart", "switch"):
            _, cur = api(base, key, "/api/engine/status")
            target_hint = args.model or cur.get("model")
            target = resolve_model_target(base, key, target_hint)
            if cur.get("phase") in ("ready", "starting", "recovering"):
                log("Stopping active model...")
                api(base, key, "/api/engine/stop", method="POST", body={})
                wait_until_phase(base, key, {"stopped", "failed"}, timeout_s=60, log_fn=log)
            log("Starting %s (%s)..." % (target["family"], target["alias"]))
            api(base, key, "/api/engine/start", method="POST", body={
                "model": target["engine_id"],
                "allow_unvalidated_candidate": target.get("validated") is not True,
            })
            es = wait_until_phase(base, key, {"ready"}, timeout_s=180, log_fn=log)
            log("READY (warmed up): model=%s phase=%s" % (target["family"], es.get("phase")))
    except Exception as exc:
        log("ERROR: %s" % exc)
        sys.exit(1)


def main():
    parser = argparse.ArgumentParser(description="Resilient Aether Flash management CLI")
    parser.add_argument("--_worker", action="store_true", help=argparse.SUPPRESS)
    parser.add_argument("--delay", type=float, default=0.0, help="Seconds to wait before detached action")
    sub = parser.add_subparsers(dest="command", required=True)

    sub.add_parser("status", help="Show Flash health, active model, and endpoint")
    sub.add_parser("models", help="List catalog models and install status")
    sub.add_parser("recommend", help="Show recommended model for this Mac")
    sub.add_parser("usage", help="Show 24h usage summary and decode tok/s")
    sub.add_parser("network", help="Show loopback and optional LAN listener status")
    sub.add_parser("last-log", help="Print log from the last detached stop/restart/switch")

    p_start = sub.add_parser("start", help="Start a model and wait until warmed-up ready")
    p_start.add_argument("model", nargs="?", default=None, help="Alias, family, or engine ID (default: recommended)")

    for name in ("stop", "restart", "switch"):
        p = sub.add_parser(name, help="%s the active model (use --detached if running on Flash)" % name.capitalize())
        if name in ("restart", "switch"):
            p.add_argument("model", nargs="?" if name == "restart" else None, default=None)
        p.add_argument("--detached", action="store_true", help="Run in detached background process after delay (safe for Flash-backed agents)")
        p.add_argument("--sync", action="store_true", help="Run synchronously (only safe when NOT powered by Flash)")
        p.add_argument("--delay", type=float, default=3.0, help="Delay in seconds for --detached mode (default: 3)")

    args = parser.parse_args()
    if args._worker:
        run_worker(args)
        return

    if args.command == "last-log":
        if os.path.isfile(LOG_PATH):
            print(open(LOG_PATH, encoding="utf-8").read().strip())
        else:
            print("No detached action log found at %s" % LOG_PATH)
        return

    base, key = load_connection()

    if args.command == "status":
        _, health = api(base, key, "/health", auth=False)
        _, engine = api(base, key, "/api/engine/status")
        _, models = api(base, key, "/v1/models")
        print(json.dumps({
            "router": base,
            "version": health.get("version"),
            "track": health.get("engine_track"),
            "engine_phase": engine.get("phase"),
            "active_model": (models.get("data") or [{}])[0].get("id") if models.get("data") else None,
            "error": engine.get("error"),
        }, indent=2))
    elif args.command == "models":
        _, cat = api(base, key, "/api/catalog")
        rows = [{
            "family": m["family"],
            "alias": m["alias"],
            "installed": bool(m.get("installed")),
            "eligible": bool(m.get("eligible_on_host")),
            "min_ram_gb": m.get("minimum_memory_for_host_gb"),
        } for m in cat.get("models", [])]
        print(json.dumps(rows, indent=2))
    elif args.command == "recommend":
        _, rec = api(base, key, "/api/catalog/recommend")
        p = rec.get("primary") or {}
        print(json.dumps({
            "primary_family": p.get("family"),
            "primary_alias": p.get("alias"),
            "installed": p.get("installed"),
            "recommended_concurrency": rec.get("recommended_concurrency"),
            "rationale": rec.get("rationale"),
        }, indent=2))
    elif args.command == "usage":
        _, u = api(base, key, "/api/usage/summary?window=24h")
        print(json.dumps(u, indent=2))
    elif args.command == "network":
        _, n = api(base, key, "/api/network")
        print(json.dumps(n, indent=2))
    elif args.command == "start":
        target = resolve_model_target(base, key, args.model)
        api(base, key, "/api/engine/start", method="POST", body={
            "model": target["engine_id"],
            "allow_unvalidated_candidate": target.get("validated") is not True,
        })
        es = wait_until_phase(base, key, {"ready"}, timeout_s=180)
        print(json.dumps({"started": target["family"], "alias": target["alias"], "phase": es.get("phase")}, indent=2))
    elif args.command in ("stop", "restart", "switch"):
        if not args.detached and not args.sync:
            raise SystemExit(
                "Refusing ambiguous '%s': pass --detached (recommended when running inside Aether Pi / Flash-backed agents) "
                "or --sync (only from an external shell or non-Flash agent)." % args.command
            )
        if args.detached:
            worker_args = [args.command]
            if getattr(args, "model", None):
                worker_args.append(args.model)
            spawn_detached(worker_args, args.delay)
        else:
            args.delay = 0.0
            run_worker(args)
            print(open(LOG_PATH, encoding="utf-8").read().strip())


if __name__ == "__main__":
    try:
        main()
    except Exception as exc:
        print("Error: %s" % exc, file=sys.stderr)
        sys.exit(1)
