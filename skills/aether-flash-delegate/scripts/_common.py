#!/usr/bin/env python3
"""Shared utilities for the aether-flash-delegate skill (stdlib-only)."""

from __future__ import annotations

import json
import os
import secrets
import shutil
import signal
import time
import urllib.error
import urllib.request
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

TASKS_ROOT = Path.home() / ".local" / "aether-flash"
SUPPORT_DIR = Path.home() / "Library" / "Application Support" / "Aether Flash"
DEFAULT_BIND = "127.0.0.1:8281"

CLI_CANDIDATES = [
    Path("/Applications/Aether Flash.app/Contents/MacOS/aether-flash"),
    Path.home() / "Applications" / "Aether Flash.app" / "Contents" / "MacOS" / "aether-flash",
]


def utc_now() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def make_task_id() -> str:
    stamp = datetime.now(timezone.utc).strftime("%Y%m%d-%H%M%S")
    suffix = secrets.token_hex(2)
    return f"{stamp}-{suffix}"


def normalize_task_id(raw: str) -> str:
    cleaned = raw.strip()
    if cleaned.startswith("task-"):
        cleaned = cleaned[len("task-"):]
    if not cleaned or "/" in cleaned or "\\" in cleaned or ".." in cleaned:
        raise ValueError(f"Invalid task ID: {raw!r}")
    return cleaned


def task_dir_for(task_id: str) -> Path:
    return TASKS_ROOT / f"task-{normalize_task_id(task_id)}"


def find_flash_cli() -> Path | None:
    env_bin = os.environ.get("AETHER_FLASH_CLI")
    if env_bin:
        p = Path(env_bin).expanduser()
        if p.is_file() and os.access(p, os.X_OK):
            return p
    for cand in CLI_CANDIDATES:
        if cand.is_file() and os.access(cand, os.X_OK):
            return cand
    found = shutil.which("aether-flash")
    return Path(found) if found else None


def host_memory_gb() -> int:
    """Return total host unified memory in GiB (matching Aether Flash's planner)."""
    try:
        page_size = os.sysconf("SC_PAGE_SIZE")
        phys_pages = os.sysconf("SC_PHYS_PAGES")
        total_bytes = int(page_size) * int(phys_pages)
        if total_bytes > 0:
            return max(1, round(total_bytes / (1024 ** 3)))
    except Exception:
        pass
    return 16


def default_concurrency_for_host(total_mem_gb: int) -> int:
    """Mirror aether-flash/router/src/catalog.rs::default_concurrency_for_host."""
    if total_mem_gb <= 16:
        return 1
    if total_mem_gb <= 36:
        return 2
    return 4


def resolve_router_base() -> str:
    runtime_path = SUPPORT_DIR / "runtime.json"
    if runtime_path.is_file():
        try:
            data = json.loads(runtime_path.read_text(encoding="utf-8"))
            bind = data.get("bind") or data.get("loopback_bind") or data.get("address")
            if isinstance(bind, str) and bind.strip():
                bind = bind.strip()
                if bind.startswith("http://") or bind.startswith("https://"):
                    return bind.rstrip("/")
                return f"http://{bind}"
        except Exception:
            pass
    return f"http://{DEFAULT_BIND}"


def read_admin_key() -> str | None:
    key_path = SUPPORT_DIR / "admin.key"
    if key_path.is_file():
        try:
            val = key_path.read_text(encoding="utf-8").strip()
            return val or None
        except Exception:
            return None
    return None


def http_get_json(url: str, token: str | None = None, timeout: float = 3.0) -> tuple[int, Any]:
    req = urllib.request.Request(url, method="GET")
    if token:
        req.add_header("Authorization", f"Bearer {token}")
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            body = resp.read().decode("utf-8", errors="replace")
            return resp.status, json.loads(body) if body.strip() else {}
    except urllib.error.HTTPError as exc:
        body = exc.read().decode("utf-8", errors="replace")
        try:
            return exc.code, json.loads(body)
        except Exception:
            return exc.code, {"error": body}
    except Exception as exc:
        return 0, {"error": str(exc)}


def pid_alive(pid: int | None) -> bool:
    if not pid or pid <= 0:
        return False
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True


def read_meta(task_dir: Path) -> dict[str, Any]:
    meta_path = task_dir / "meta.json"
    if not meta_path.is_file():
        return {}
    try:
        return json.loads(meta_path.read_text(encoding="utf-8"))
    except Exception:
        return {}


def write_meta(task_dir: Path, meta: dict[str, Any]) -> None:
    tmp = task_dir / f".meta.{os.getpid()}.tmp"
    tmp.write_text(json.dumps(meta, indent=2) + "\n", encoding="utf-8")
    tmp.replace(task_dir / "meta.json")


def write_completion_envelope(task_dir: Path, meta: dict[str, Any], outcome: str, error: str | None = None) -> dict[str, Any]:
    """Write a standardized subagent-style completion.json so callers unambiguously see COMPLETED/FAILED/CRASHED/TIMED_OUT/STOPPED."""
    result_path = task_dir / "result.md"
    result_ready = result_path.is_file() and result_path.stat().st_size > 0
    artifacts_dir = task_dir / "artifacts"
    artifacts = sorted(p.name for p in artifacts_dir.iterdir()) if artifacts_dir.is_dir() else []

    duration_sec: int | None = None
    try:
        if meta.get("started_at") and meta.get("finished_at"):
            t0 = datetime.strptime(meta["started_at"], "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)
            t1 = datetime.strptime(meta["finished_at"], "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)
            duration_sec = max(0, int((t1 - t0).total_seconds()))
    except Exception:
        pass

    envelope: dict[str, Any] = {
        "task_id": meta.get("task_id"),
        "title": meta.get("title"),
        "caller": meta.get("caller"),
        "outcome": outcome,
        "exit_code": meta.get("exit_code"),
        "duration_sec": duration_sec,
        "result_ready": result_ready,
        "result_path": str(result_path),
        "artifacts": artifacts,
        "error": error or meta.get("error"),
        "finished_at": meta.get("finished_at") or utc_now(),
    }
    tmp = task_dir / f".completion.{os.getpid()}.tmp"
    tmp.write_text(json.dumps(envelope, indent=2) + "\n", encoding="utf-8")
    tmp.replace(task_dir / "completion.json")
    return envelope


def read_completion_envelope(task_dir: Path) -> dict[str, Any]:
    p = task_dir / "completion.json"
    if not p.is_file():
        return {}
    try:
        return json.loads(p.read_text(encoding="utf-8"))
    except Exception:
        return {}


def reconcile_task(task_dir: Path) -> dict[str, Any]:
    meta = read_meta(task_dir)
    if not meta:
        return {}
    status = meta.get("status")
    pid = meta.get("pid")
    if status in ("queued", "running") and not pid_alive(pid):
        result_path = task_dir / "result.md"
        has_result = result_path.is_file() and result_path.stat().st_size > 0
        meta["status"] = "completed" if has_result else "crashed"
        meta["outcome"] = "COMPLETED" if has_result else "CRASHED"
        meta.setdefault("finished_at", utc_now())
        if not has_result and not meta.get("error"):
            meta["error"] = "Background worker crashed or exited unexpectedly without writing result.md"
        write_meta(task_dir, meta)
        write_completion_envelope(task_dir, meta, meta["outcome"], meta.get("error"))
    return meta


def list_all_task_dirs() -> list[Path]:
    if not TASKS_ROOT.is_dir():
        return []
    dirs = [p for p in TASKS_ROOT.iterdir() if p.is_dir() and p.name.startswith("task-")]
    dirs.sort(key=lambda p: p.name, reverse=True)
    return dirs


def get_active_tasks() -> list[dict[str, Any]]:
    """Return all currently live queued/running delegated tasks across all callers."""
    active: list[dict[str, Any]] = []
    for tdir in list_all_task_dirs():
        meta = reconcile_task(tdir)
        if meta.get("status") in ("queued", "running") and pid_alive(meta.get("pid")):
            active.append(meta)
    return active


def probe_flash() -> dict[str, Any]:
    base = resolve_router_base()
    cli = find_flash_cli()
    mem_gb = host_memory_gb()
    max_lanes_for_host = 64 if mem_gb > 36 else 16
    max_concurrent = default_concurrency_for_host(mem_gb)
    concurrency_source = "host-default"

    status_code, health = http_get_json(f"{base}/health")
    running = status_code == 200 and isinstance(health, dict) and health.get("status") == "ok"
    err_str = "" if running else str((health.get("error") if isinstance(health, dict) else "") or "")
    sandbox_blocked = (not running) and (
        "operation not permitted" in err_str.lower() or "permission denied" in err_str.lower()
    )

    active_tasks = get_active_tasks()

    result: dict[str, Any] = {
        "running": running,
        "sandbox_blocked": sandbox_blocked,
        "router_url": base,
        "cli_path": str(cli) if cli else None,
        "version": health.get("version") if isinstance(health, dict) else None,
        "host_memory_gb": mem_gb,
        "engine_phase": None,
        "model_ready": False,
        "active_model": None,
        "effective_context_tokens": None,
        "max_concurrent_requests": max_concurrent,
        "concurrency_source": concurrency_source,
        "active_tasks_count": len(active_tasks),
        "active_task_ids": [t.get("task_id") for t in active_tasks if t.get("task_id")],
        "available_slots": max(0, max_concurrent - len(active_tasks)),
        "error": None if running else (err_str or "Aether Flash is not reachable"),
    }
    if not running:
        return result

    admin_key = read_admin_key()
    if admin_key:
        code_s, settings = http_get_json(f"{base}/api/settings", token=admin_key)
        if code_s == 200 and isinstance(settings, dict):
            configured = settings.get("default_max_concurrent_requests")
            if isinstance(configured, int) and configured >= 1:
                max_concurrent = min(configured, max_lanes_for_host)
                concurrency_source = "settings"
                result["max_concurrent_requests"] = max_concurrent
                result["concurrency_source"] = concurrency_source
                result["available_slots"] = max(0, max_concurrent - len(active_tasks))

        code, engine = http_get_json(f"{base}/api/engine/status", token=admin_key)
        if code == 200 and isinstance(engine, dict):
            phase = engine.get("phase")
            result["engine_phase"] = phase
            result["model_ready"] = phase == "ready"
            result["active_model"] = engine.get("display_model") or engine.get("model")
            result["effective_context_tokens"] = engine.get("effective_context_tokens")
            if engine.get("error"):
                result["error"] = engine.get("error")
        code_m, models = http_get_json(f"{base}/v1/models", token=admin_key)
        if code_m == 200 and isinstance(models, dict):
            data = models.get("data") or []
            if data and isinstance(data[0], dict):
                result["active_model"] = data[0].get("id") or result["active_model"]
                if result["effective_context_tokens"] is None:
                    result["effective_context_tokens"] = data[0].get("context_length")
                if result["engine_phase"] is None:
                    result["engine_phase"] = "ready"
                    result["model_ready"] = True

        code_p, peers_info = http_get_json(f"{base}/api/peers", token=admin_key)
        if code_p == 200 and isinstance(peers_info, dict):
            routing_mode = str(peers_info.get("routing_mode") or "local_only")
            peers_list = peers_info.get("peers") or []
            healthy_peers = [p for p in peers_list if isinstance(p, dict) and p.get("enabled") and p.get("healthy")]
            ready_peers = [p for p in healthy_peers if p.get("model")]
            result["local_node_name"] = peers_info.get("local_node_name")
            result["routing_mode"] = routing_mode
            result["peers"] = peers_list
            if routing_mode == "remote_only":
                if ready_peers:
                    p0 = ready_peers[0]
                    result["engine_phase"] = "ready"
                    result["model_ready"] = True
                    result["active_model"] = p0.get("model") or result["active_model"]
                    result["effective_context_tokens"] = p0.get("context_length") or result["effective_context_tokens"]
                    remote_slots = sum(int(p.get("slots") or 4) for p in ready_peers)
                    result["max_concurrent_requests"] = remote_slots
                    result["concurrency_source"] = "remote-peers"
                    result["available_slots"] = max(0, remote_slots - len(active_tasks))
                else:
                    result["model_ready"] = False
                    result["active_model"] = None
                    result["engine_phase"] = "remote_idle" if healthy_peers else "remote_offline"
                    result["error"] = (
                        "Remote peer(s) are reachable but have no model started yet."
                        if healthy_peers
                        else "No healthy remote Aether Flash peer is reachable."
                    )
            elif routing_mode in ("both_balanced", "both_round_robin") and ready_peers:
                extra_slots = sum(int(p.get("slots") or 4) for p in ready_peers)
                total_slots = (max_concurrent if result["model_ready"] else 0) + extra_slots
                if not result["model_ready"]:
                    result["engine_phase"] = "ready"
                    result["model_ready"] = True
                    result["active_model"] = ready_peers[0].get("model") or result["active_model"]
                    result["effective_context_tokens"] = (
                        ready_peers[0].get("context_length") or result["effective_context_tokens"]
                    )
                result["max_concurrent_requests"] = total_slots
                result["concurrency_source"] = "local+peers"
                result["available_slots"] = max(0, total_slots - len(active_tasks))
    return result


def terminate_process_group(pid: int, grace_seconds: float = 3.0) -> bool:
    """Terminate an entire detached process group cleanly (SIGTERM -> SIGKILL)."""
    if not pid_alive(pid):
        return False
    try:
        pgid = os.getpgid(pid)
    except ProcessLookupError:
        return False
    except Exception:
        pgid = pid

    try:
        os.killpg(pgid, signal.SIGTERM)
    except ProcessLookupError:
        return False
    except Exception:
        try:
            os.kill(pid, signal.SIGTERM)
        except ProcessLookupError:
            return False

    deadline = time.monotonic() + grace_seconds
    while time.monotonic() < deadline:
        if not pid_alive(pid):
            return True
        time.sleep(0.15)

    try:
        os.killpg(pgid, signal.SIGKILL)
    except ProcessLookupError:
        pass
    except Exception:
        try:
            os.kill(pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
    return True


def tail_file(path: Path, max_lines: int = 30) -> str:
    if not path.is_file():
        return ""
    try:
        lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
        return "\n".join(lines[-max_lines:])
    except Exception:
        return ""


def save_console_output_enabled() -> bool:
    """Read save_console_output preference from agent_control.json (enabled by default)."""
    cfg = SUPPORT_DIR / "agent_control.json"
    if not cfg.is_file():
        return True
    try:
        data = json.loads(cfg.read_text(encoding="utf-8"))
        return bool(data.get("save_console_output", True))
    except Exception:
        return True


def run_pi_with_logs(
    cmd: list[str],
    cwd: Path,
    env: dict[str, str],
    task_dir: Path,
    timeout_sec: int,
    meta: dict[str, Any],
    *,
    append: bool = False,
) -> tuple[int, str | None]:
    """Run Aether Pi, writing stdout.log + stderr.log and (when enabled) live-flushed CONSOLE.out."""
    import subprocess
    import threading

    stdout_path = task_dir / "stdout.log"
    stderr_path = task_dir / "stderr.log"
    mode = "a" if append else "w"
    save_console = save_console_output_enabled()
    console_path = task_dir / "CONSOLE.out"
    task_id = str(meta.get("task_id") or task_dir.name.removeprefix("task-"))

    exit_code = 1
    error_msg: str | None = None

    if not save_console:
        try:
            with stdout_path.open(mode, encoding="utf-8") as out_f, stderr_path.open(mode, encoding="utf-8") as err_f:
                proc = subprocess.Popen(
                    cmd,
                    cwd=str(cwd),
                    env=env,
                    stdout=out_f,
                    stderr=err_f,
                    stdin=subprocess.DEVNULL,
                )
                meta["child_pid"] = proc.pid
                write_meta(task_dir, meta)
                try:
                    exit_code = proc.wait(timeout=timeout_sec if timeout_sec > 0 else None)
                except subprocess.TimeoutExpired:
                    proc.terminate()
                    try:
                        proc.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        proc.kill()
                    exit_code = 124
                    error_msg = f"Task timed out after {timeout_sec}s"
        except Exception as exc:
            exit_code = 1
            error_msg = str(exc)
        return exit_code, error_msg

    lock = threading.Lock()
    try:
        with (
            stdout_path.open(mode, encoding="utf-8") as out_f,
            stderr_path.open(mode, encoding="utf-8") as err_f,
            console_path.open(mode, encoding="utf-8") as con_f,
        ):
            header = f"\n=== Aether Pi {'Resumed' if append else 'Console'} Output (task-{task_id}, {utc_now()}) ===\n"
            con_f.write(header)
            con_f.flush()

            proc = subprocess.Popen(
                cmd,
                cwd=str(cwd),
                env=env,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                stdin=subprocess.DEVNULL,
                text=True,
                encoding="utf-8",
                errors="replace",
                bufsize=1,
            )
            meta["child_pid"] = proc.pid
            write_meta(task_dir, meta)

            def _pump(stream: Any, raw_f: Any, prefix: str = "") -> None:
                try:
                    for line in iter(stream.readline, ""):
                        raw_f.write(line)
                        raw_f.flush()
                        with lock:
                            con_f.write(f"{prefix}{line}" if prefix else line)
                            con_f.flush()
                finally:
                    try:
                        stream.close()
                    except Exception:
                        pass

            t_out = threading.Thread(target=_pump, args=(proc.stdout, out_f, ""), daemon=True)
            t_err = threading.Thread(target=_pump, args=(proc.stderr, err_f, "[stderr] "), daemon=True)
            t_out.start()
            t_err.start()

            try:
                exit_code = proc.wait(timeout=timeout_sec if timeout_sec > 0 else None)
            except subprocess.TimeoutExpired:
                proc.terminate()
                try:
                    proc.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    proc.kill()
                exit_code = 124
                error_msg = f"Task timed out after {timeout_sec}s"

            t_out.join(timeout=3)
            t_err.join(timeout=3)
            with lock:
                con_f.write(f"\n=== Exit code: {exit_code} ({utc_now()}) ===\n")
                con_f.flush()
    except Exception as exc:
        exit_code = 1
        error_msg = str(exc)
    return exit_code, error_msg
