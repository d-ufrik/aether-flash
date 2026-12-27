"""Exercise managed start/readiness/stop with a fake offline Splash runtime."""
import json
import os
import signal
import socket
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
from pathlib import Path

MODEL = "unsloth/Qwen4-35B-A3B-GGUF:UD-IQ4_NL"
FAKE = r'''
import json, os, sys, time
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
args = sys.argv[1:]
Path(os.environ["FLASH_RUNTIME_MARKER"]).write_text(str(Path(__file__).resolve().parents[1]))
assert "--offline" in args and "--no-webui" in args
assert "--max-context" in args and "--max-concurrent-requests" in args
max_ctx = int(args[args.index("--max-context") + 1])
assert max_ctx >= 4096
assert max_ctx == 4096
assert args[args.index("--max-concurrent-requests") + 1] == "1"
assert os.environ["HF_HUB_OFFLINE"] == "1"
assert os.environ["HF_HUB_CACHE"] == os.environ["FLASH_EXPECT_MODELS"]
assert os.environ["SPLASH_DATA_DIR"] == os.environ["FLASH_EXPECT_DATA"]
assert os.environ["HOME"] == os.path.join(os.environ["FLASH_EXPECT_DATA"], "home")
assert os.environ.get("PYTHONPATH") is None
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
            self.wfile.write(json.dumps({"maximum_context_tokens": max_ctx}).encode())
            return
        self.wfile.write(json.dumps({"data": [{"id": model, "context_length": max_ctx}]}).encode())
    def do_POST(self):
        assert self.headers.get("Authorization") == "Bearer " + key
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        assert body["model"] == model
        self.send_response(200); self.send_header("Content-Type", "application/json"); self.end_headers()
        if body.get("stream"):
            self.wfile.write(b'data: {"choices":[]}\n\n')
            self.wfile.flush()
            release = Path(os.environ["FLASH_EXPECT_DATA"]) / "finish-response"
            for _ in range(300):
                if release.exists():
                    break
                time.sleep(.02)
            else:
                raise RuntimeError("test did not release the stream")
            self.wfile.write(b'data: [DONE]\n\n')
            return
        self.wfile.write(b'{"usage":{"prompt_tokens":2,"completion_tokens":3}}')
HTTPServer(("127.0.0.1", port), Handler).serve_forever()
'''


def free_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def call(url, key=None, body=None):
    headers = {"Content-Type": "application/json"}
    if key:
        headers["Authorization"] = "Bearer " + key
    request = urllib.request.Request(url, data=json.dumps(body).encode() if body is not None else None, headers=headers)
    with urllib.request.urlopen(request, timeout=5) as response:
        return response.status, json.load(response)


def main():
    binary = Path(__file__).resolve().parents[1] / "target/debug/aether-flash-router"
    with tempfile.TemporaryDirectory(prefix="flash-supervisor-") as tmp:
        root = Path(tmp)
        runtime = root / "bundled" / "splash-m1-m2"
        (runtime / "python/bin").mkdir(parents=True)
        (runtime / "install").mkdir()
        (runtime / "python/bin/python3").symlink_to(sys.executable)
        (runtime / "release.json").write_text('{"version":"fake"}')
        (runtime / "install/launcher.py").write_text(FAKE)
        # Both track paths are available just as in the packaged application.
        (root / "bundled" / "splash-m3-plus").symlink_to(runtime)
        updated = root / "updated"
        (updated / "python/bin").mkdir(parents=True)
        (updated / "install").mkdir()
        (updated / "python/bin/python3").symlink_to(sys.executable)
        (updated / "release.json").write_text('{"version":"updated"}')
        (updated / "install/launcher.py").write_text(FAKE)
        active = root / "engines" / "active"
        active.parent.mkdir()
        marker = root / "runtime-marker"
        env = os.environ.copy()
        env.update(AETHER_FLASH_DB_PATH=str(root / "flash.db"), AETHER_FLASH_MODELS_DIR=str(root / "Models"),
                   AETHER_FLASH_BUNDLED_ENGINES=str(root / "bundled"), AETHER_FLASH_SPLASH_DATA_DIR=str(root / "SplashData"),
                   AETHER_FLASH_SPLASH_ADDR=f"127.0.0.1:{free_port()}", AETHER_FLASH_BIND=f"127.0.0.1:{free_port()}",
                   FLASH_EXPECT_MODELS=str(root / "Models"), FLASH_EXPECT_DATA=str(root / "SplashData"),
                   FLASH_RUNTIME_MARKER=str(marker))
        key = json.loads(subprocess.check_output([binary, "create-key", "smoke"], env=env, text=True))["key"]
        router = subprocess.Popen([binary], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        base = "http://" + env["AETHER_FLASH_BIND"]
        try:
            for _ in range(100):
                try:
                    call(base + "/health")
                    break
                except OSError:
                    if router.poll() is not None: raise RuntimeError("router exited")
                    time.sleep(.05)
            else: raise RuntimeError("router startup timeout")
            try:
                call(base + "/api/engine/status")
                raise AssertionError("engine status exposed without key")
            except urllib.error.HTTPError as error:
                assert error.code == 401
            new_models = root / "New Models"
            settings_request = urllib.request.Request(
                base + "/api/settings", data=json.dumps({"models_dir": str(new_models), "default_max_context": 4096,
                                                         "default_max_concurrent_requests": 1}).encode(),
                headers={"Authorization": "Bearer " + key, "Content-Type": "application/json"}, method="PUT")
            with urllib.request.urlopen(settings_request, timeout=5) as response:
                assert response.status == 200
            # The current supervisor must still use the old path until restart.
            try:
                call(base + "/api/engine/start", key, {"model": "unlisted/model"})
                raise AssertionError("unlisted model accepted")
            except urllib.error.HTTPError as error:
                assert error.code == 409
            _, hw = call(base + "/api/system/hardware", key)
            assert hw["supported"] is True and hw["track"] in ("splash-m1-m2", "splash-m3-plus")
            _, cat = call(base + "/api/catalog", key)
            assert all(m["family"] in ("Qwen4-35B-A3B", "Muse-Glimmer-1.5-30B", "Inkling-2-Mini", "Qwen3.6-35B-A3B", "Ternary Bonsai 2.5") for m in cat["models"])
            assert all(m["minimum_memory_for_host_gb"] <= hw["total_memory_gb"] for m in cat["models"])
            if hw["track"] == "splash-m1-m2":
                try:
                    call(base + "/api/engine/start", key, {"model": "flash__muse-glimmer-1.5-30b-mlx4"})
                    raise AssertionError("wrong-track model accepted")
                except urllib.error.HTTPError as error:
                    assert error.code == 409
            # Unvalidated candidate must be refused by default.
            try:
                call(base + "/api/engine/start", key, {"model": MODEL})
                raise AssertionError("unvalidated candidate accepted without opt-in")
            except urllib.error.HTTPError as error:
                assert error.code == 409
            start_body = {
                "model": MODEL,
                "allow_low_memory_override": hw["total_memory_gb"] < 24,
                "allow_unvalidated_candidate": True,
            }
            _, plan = call(base + "/api/engine/plan", key, start_body)
            assert plan["effective_max_context"] == 4096
            assert plan["max_concurrent_requests"] == 1
            engine_port = int(env["AETHER_FLASH_SPLASH_ADDR"].rsplit(":", 1)[1])
            with socket.socket() as occupied:
                occupied.bind(("127.0.0.1", engine_port))
                occupied.listen()
                try:
                    call(base + "/api/engine/start", key, start_body)
                    raise AssertionError("occupied Splash port accepted")
                except urllib.error.HTTPError as error:
                    assert error.code == 409
            status, body = call(base + "/api/engine/start", key, start_body)
            assert status == 202 and body["phase"] == "starting"
            for _ in range(100):
                _, body = call(base + "/api/engine/status", key)
                if body["phase"] == "ready": break
                if body["phase"] == "failed": raise RuntimeError(str(body))
                time.sleep(.1)
            else: raise RuntimeError("managed engine readiness timeout")
            assert body["engine_version"] == "fake"
            assert Path(marker.read_text()) == runtime.resolve()
            assert body["effective_context_tokens"] == plan["effective_max_context"]
            _, result = call(base + "/v1/models", key)
            assert result["data"][0]["id"] == MODEL
            _, result = call(base + "/v1/chat/completions", key, {"model": MODEL, "messages": []})
            assert result["usage"]["completion_tokens"] == 3
            held = urllib.request.Request(
                base + "/v1/chat/completions",
                data=json.dumps({"model": MODEL, "stream": True}).encode(),
                headers={"Authorization": "Bearer " + key, "Content-Type": "application/json"},
            )
            with urllib.request.urlopen(held, timeout=5) as response:
                assert response.readline().startswith(b"data:")
                try:
                    call(base + "/api/engine/stop", key, {})
                    raise AssertionError("stop interrupted an active response")
                except urllib.error.HTTPError as error:
                    assert error.code == 409
                    assert b"active requests" in error.read()
                (root / "SplashData" / "finish-response").touch()
                assert b"[DONE]" in response.read()
            _, result = call(base + "/api/engine/stop", key, {})
            assert result["phase"] == "stopped"
            _, result = call(base + "/v1/models", key)
            assert result["data"] == []
            active.symlink_to(updated)
            call(base + "/api/engine/start", key, start_body)
            for _ in range(100):
                _, body = call(base + "/api/engine/status", key)
                if body["phase"] == "ready": break
                if body["phase"] == "failed": raise RuntimeError(str(body))
                time.sleep(.1)
            else: raise RuntimeError("managed engine restart timeout")
            assert Path(marker.read_text()) == updated.resolve()
            assert body["engine_version"] == "updated"
            router.send_signal(signal.SIGTERM)
            assert router.wait(timeout=20) == 0
            with socket.socket() as probe:
                assert probe.connect_ex(("127.0.0.1", engine_port)) != 0, "engine survived router shutdown"
            assert not new_models.exists(), "new model path was applied before restart"
            active.unlink()
            active.symlink_to(runtime)
            env["FLASH_EXPECT_MODELS"] = str(new_models)
            router = subprocess.Popen([binary], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            for _ in range(100):
                try: call(base + "/health"); break
                except OSError:
                    if router.poll() is not None: raise RuntimeError("router restart failed")
                    time.sleep(.05)
            else: raise RuntimeError("router restart timeout")
            _, settings = call(base + "/api/settings", key)
            assert settings["models_dir"] == str(new_models), settings
            call(base + "/api/engine/start", key, start_body)
            for _ in range(100):
                _, body = call(base + "/api/engine/status", key)
                if body["phase"] == "ready": break
                if body["phase"] == "failed": raise RuntimeError(str(body))
                time.sleep(.1)
            else: raise RuntimeError("engine did not start with persisted directory")
            assert Path(marker.read_text()) == runtime.resolve()
            assert new_models.is_dir()
            print("PASS: bundled, selected and rollback runtime startup; offline stop, SIGTERM cleanup, and model-directory restart persistence")
        finally:
            if router.poll() is None:
                router.send_signal(signal.SIGINT)
                router.wait(timeout=15)


if __name__ == "__main__":
    main()
