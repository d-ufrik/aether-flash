"""Mock model/draft download and offline launch using a pre-supplied runtime."""
import hashlib
import json
import os
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

ALIAS = "flash__qwen4-35b-a3b-iq4nl"
MODEL = "unsloth/Qwen4-35B-A3B-GGUF:UD-IQ4_NL"

FAKE_LAUNCHER = r'''
import json, os, sys
from pathlib import Path
from http.server import BaseHTTPRequestHandler, HTTPServer
args = sys.argv[1:]
assert "--offline" in args and "--model-dir" in args and "--draft-model" in args
model_dir = Path(args[args.index("--model-dir") + 1])
assert len(list(model_dir.glob("target-*-of-00002.gguf"))) == 2
model = args[args.index("--model") + 1]
port = int(args[args.index("--port") + 1])
key = os.environ["SPLASH_API_KEY"]
class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_): pass
    def do_GET(self):
        if self.path == "/ready":
            self.send_response(200); self.end_headers(); return
        if self.headers.get("Authorization") != "Bearer " + key:
            self.send_response(401); self.end_headers(); return
        self.send_response(200); self.send_header("Content-Type", "application/json"); self.end_headers()
        if self.path == "/status":
            self.wfile.write(json.dumps({"version": "cdn-1.9.0", "maximum_context_tokens": 32768}).encode())
            return
        self.wfile.write(json.dumps({"data": [{"id": model, "context_length": 32768}]}).encode())
HTTPServer(("127.0.0.1", port), Handler).serve_forever()
'''


def free_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def call(url, key=None, body=None, method=None):
    headers = {"Content-Type": "application/json"}
    if key:
        headers["Authorization"] = "Bearer " + key
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    with urllib.request.urlopen(req, timeout=10) as resp:
        raw = resp.read()
        return resp.status, json.loads(raw) if raw else None


def build_fake_runtime(root):
    root.mkdir(parents=True)
    (root / "python/bin").mkdir(parents=True)
    (root / "install").mkdir()
    (root / "release.json").write_text('{"version":"mock-1.9.0"}')
    (root / "install/launcher.py").write_text(FAKE_LAUNCHER)
    (root / "python/bin/python3").write_text(
        f'#!/bin/sh\nexec {sys.executable} "$@"\n'
    )
    (root / "python/bin/python3").chmod(0o755)


def main():
    bundled = os.environ.get("AETHER_FLASH_APP_BUNDLE")
    if bundled:
        binary = Path(bundled) / "Contents/MacOS/aether-flash-router"
    else:
        binary = Path(__file__).resolve().parents[1] / "target/debug/aether-flash-router"
    weight_bytes = b"AETHER-FLASH-WEIGHTS" * 1024
    weight_sha = hashlib.sha256(weight_bytes).hexdigest()
    draft_bytes = b"AETHER-FLASH-DRAFT" * 256
    draft_sha = hashlib.sha256(draft_bytes).hexdigest()
    draft_config = b'{"architecture":"fake-dflash2"}'

    routes = {}
    first_shard = f"/models/{ALIAS}/target-00001-of-00002.gguf"
    stalled = threading.Event()
    release = threading.Event()
    resumed_offsets = []
    bad_range = threading.Event()
    bad_range.set()

    class MockCDN(BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def do_GET(self):
            payload = routes.get(self.path)
            if payload is None:
                self.send_response(404)
                self.end_headers()
                return
            rng = self.headers.get("Range")
            if rng and rng.startswith("bytes="):
                start = int(rng.split("=", 1)[1].split("-", 1)[0])
                chunk = payload[start:]
                if self.path == first_shard:
                    resumed_offsets.append(start)
                self.send_response(206)
                reported_start = start - 1 if self.path == first_shard and bad_range.is_set() else start
                self.send_header("Content-Range", f"bytes {reported_start}-{len(payload) - 1}/{len(payload)}")
                self.send_header("Content-Length", str(len(chunk)))
                self.end_headers()
                self.wfile.write(chunk)
                return
            self.send_response(200)
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            if self.path == first_shard and not stalled.is_set():
                self.wfile.write(payload[:4096])
                self.wfile.flush()
                stalled.set()
                release.wait(timeout=10)
                return
            self.wfile.write(payload)

    cdn = ThreadingHTTPServer(("127.0.0.1", 0), MockCDN)
    threading.Thread(target=cdn.serve_forever, daemon=True).start()
    cdn_base = f"http://127.0.0.1:{cdn.server_port}"

    with tempfile.TemporaryDirectory(prefix="flash-cdn-") as tmp:
        root = Path(tmp)
        build_fake_runtime(root / "runtime")
        env = os.environ.copy()
        env.update(
            AETHER_FLASH_DB_PATH=str(root / "flash.db"),
            AETHER_FLASH_MODELS_DIR=str(root / "Models"),
            AETHER_FLASH_BIND=f"127.0.0.1:{free_port()}",
            AETHER_FLASH_SPLASH_ADDR=f"127.0.0.1:{free_port()}",
            AETHER_FLASH_SPLASH_RUNTIME=str(root / "runtime"),
            AETHER_FLASH_CDN_URL=cdn_base,
        )
        key = json.loads(subprocess.check_output([binary, "create-key", "cdn-smoke"], env=env, text=True))["key"]
        router = subprocess.Popen([binary], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        base = "http://" + env["AETHER_FLASH_BIND"]
        try:
            for _ in range(100):
                try:
                    call(base + "/health")
                    break
                except OSError:
                    time.sleep(0.05)
            else:
                raise RuntimeError("router did not start")

            _, hw = call(base + "/api/system/hardware", key)
            track = hw["track"]
            _, settings = call(base + "/api/settings", key)
            assert settings["cdn_base_url"] == cdn_base
            try:
                call(base + "/api/models/download", key, {"model": "flash__qwen4-35b-a3b-mlx4"})
                raise AssertionError("retired variant accepted for new download")
            except urllib.error.HTTPError as error:
                assert error.code == 409 and b"no longer offered" in error.read()
            draft_repo = (
                "RadixArk/Qwen4-35B-A3B-Dflash2"
                if track == "splash-m1-m2"
                else "incoai/Qwen4-35B-A3B-DFlash2"
            )
            try:
                call(base + "/api/engine/packages/install", key, {})
                raise AssertionError("engine update was accepted without a trusted release key")
            except urllib.error.HTTPError as error:
                assert error.code == 409
                assert b"no trusted release signing key" in error.read()
            manifest_path = f"/models/{track}/{ALIAS}/manifest.json"
            routes[manifest_path] = json.dumps({
                "schema_version": 2,
                "alias": ALIAS,
                "engine_id": MODEL,
                "engine_track": track,
                "revision": "2026-12-20",
                "draft_dir": "draft",
                "draft_repo": draft_repo,
                "files": [
                    {"path": "target-00001-of-00002.gguf", "url": f"models/{ALIAS}/target-00001-of-00002.gguf", "size_bytes": len(weight_bytes), "sha256": weight_sha},
                    {"path": "target-00002-of-00002.gguf", "url": f"models/{ALIAS}/target-00002-of-00002.gguf", "size_bytes": len(weight_bytes), "sha256": weight_sha},
                    {"path": "draft/model.safetensors", "url": f"models/{ALIAS}/draft/model.safetensors", "size_bytes": len(draft_bytes), "sha256": draft_sha},
                    {"path": "draft/config.json", "url": f"models/{ALIAS}/draft/config.json", "size_bytes": len(draft_config), "sha256": hashlib.sha256(draft_config).hexdigest()},
                ],
            }).encode()
            routes[f"/models/{ALIAS}/target-00001-of-00002.gguf"] = weight_bytes
            routes[f"/models/{ALIAS}/target-00002-of-00002.gguf"] = weight_bytes
            routes[f"/models/{ALIAS}/draft/model.safetensors"] = draft_bytes
            routes[f"/models/{ALIAS}/draft/config.json"] = draft_config

            # Stall the first shard mid-transfer. Cancel without waiting for more bytes.
            assert call(base + "/api/models/download", key, {"model": ALIAS})[0] == 202
            assert stalled.wait(timeout=5)
            for _ in range(100):
                _, jobs = call(base + "/api/models/downloads", key)
                if any(j["id"] == ALIAS and j["received_bytes"] == 4096 for j in jobs):
                    break
                time.sleep(0.05)
            else:
                raise AssertionError("partial shard was not recorded")
            assert call(base + f"/api/models/downloads/{ALIAS}/cancel", key, {}, "POST")[0] == 204
            for _ in range(40):
                _, jobs = call(base + "/api/models/downloads", key)
                if any(j["id"] == ALIAS and j["phase"] == "cancelled" for j in jobs):
                    break
                time.sleep(0.05)
            else:
                raise AssertionError("cancel waited on the stalled CDN")
            assert not (root / "Models" / ALIAS / "installed.json").exists()
            release.set()
            assert call(base + "/api/models/download", key, {"model": ALIAS})[0] == 202
            for _ in range(100):
                _, jobs = call(base + "/api/models/downloads", key)
                mod = next(j for j in jobs if j["id"] == ALIAS)
                if mod["phase"] == "failed":
                    assert "Content-Range does not match" in mod["error"], mod
                    break
                time.sleep(0.05)
            else:
                raise AssertionError("wrong resume range was accepted")
            partial = root / "Models" / ".partial" / ALIAS / Path(first_shard).name
            assert partial.read_bytes() == weight_bytes[:4096]
            bad_range.clear()

            # Download only model+draft. The engine runtime is already provided.
            status, _ = call(base + "/api/models/download", key, {"model": ALIAS})
            assert status == 202
            for _ in range(100):
                _, jobs = call(base + "/api/models/downloads", key)
                mod = next((j for j in jobs if j["id"] == ALIAS), None)
                if mod and mod["phase"] == "done":
                    break
                if mod and mod["phase"] == "failed":
                    raise RuntimeError(f"model download failed: {mod}")
                time.sleep(0.05)
            else:
                raise RuntimeError("model download timed out")
            _, cat = call(base + "/api/catalog", key)
            entry = next(m for m in cat["models"] if m["alias"] == ALIAS)
            assert entry["installed"] is True
            assert resumed_offsets == [4096, 4096], resumed_offsets

            # Start the model with the pre-supplied fake runtime.
            start_body = {
                "model": ALIAS,
                "allow_low_memory_override": hw["total_memory_gb"] < 36,
                "allow_unvalidated_candidate": True,
            }
            status, _ = call(base + "/api/engine/start", key, start_body)
            assert status == 202
            for _ in range(100):
                _, st = call(base + "/api/engine/status", key)
                if st["phase"] == "ready":
                    break
                if st["phase"] == "failed":
                    raise RuntimeError(f"engine start failed: {st}")
                time.sleep(0.1)
            else:
                raise RuntimeError("engine readiness timed out")
            assert st["engine_version"] == "cdn-1.9.0"

            # A stale or compromised CDN must not stream more bytes than its
            # manifest declares, even when the destination model was installed
            # successfully earlier in this smoke run.
            oversize_manifest = json.loads(routes[manifest_path])
            oversize_manifest["revision"] = "oversize-regression"
            oversize_manifest["files"][0]["size_bytes"] = len(weight_bytes) - 1
            routes[manifest_path] = json.dumps(oversize_manifest).encode()
            status, _ = call(base + "/api/models/download", key, {"model": ALIAS})
            assert status == 202
            for _ in range(100):
                _, jobs = call(base + "/api/models/downloads", key)
                mod = next((j for j in jobs if j["id"] == ALIAS), None)
                if mod and mod["phase"] == "failed":
                    assert "exceeds declared file size" in (mod["error"] or ""), mod
                    break
                time.sleep(0.05)
            else:
                raise RuntimeError(f"oversized manifest payload was not rejected: {mod}")
            _, cat = call(base + "/api/catalog", key)
            entry = next(m for m in cat["models"] if m["alias"] == ALIAS)
            assert entry["installed"] is True
            print("PASS: model+draft SHA-256 download and offline --model-dir launch with a pre-supplied runtime; no engine download")
            print("PASS: oversized CDN response rejected without replacing the installed model")
        finally:
            release.set()
            router.send_signal(signal.SIGTERM)
            router.wait(timeout=20)
            cdn.shutdown()


if __name__ == "__main__":
    main()
