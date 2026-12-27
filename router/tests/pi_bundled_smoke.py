"""Run the bundled Pi CLI through Flash against a synthetic local Splash API."""

import json
import os
import signal
import socket
import sqlite3
import subprocess
import tempfile
import threading
import time
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path


MODEL = "mlx-community/Qwen4-35B-A3B-4bit"


class MockSplash(BaseHTTPRequestHandler):
    requests = []

    def log_message(self, *_args):
        pass

    def do_GET(self):
        assert self.path == "/v1/models", self.path
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(json.dumps({"data": [{"id": MODEL, "context_length": 4096}]}).encode())

    def do_POST(self):
        assert self.path == "/v1/chat/completions", self.path
        assert self.headers.get("Authorization") is None
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        assert body["model"] == MODEL, body
        assert body["stream"] is True, body
        type(self).requests.append(body)
        chunks = [
            {"choices": [{"index": 0, "delta": {"role": "assistant"}}]},
            {"choices": [{"index": 0, "delta": {"content": "Flash Pi path verified."}}]},
            {"choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}],
             "usage": {"prompt_tokens": 7, "completion_tokens": 4, "total_tokens": 11}},
        ]
        payload = "".join("data: " + json.dumps(chunk) + "\n\n" for chunk in chunks)
        payload += "data: [DONE]\n\n"
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        self.wfile.write(payload.encode())


def free_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def json_request(url, key, body=None):
    headers = {"Authorization": "Bearer " + key, "Content-Type": "application/json"}
    request = urllib.request.Request(
        url,
        data=json.dumps(body).encode() if body is not None else None,
        headers=headers,
    )
    with urllib.request.urlopen(request, timeout=5) as response:
        return json.load(response)


def main():
    app = Path(os.environ["AETHER_FLASH_APP_BUNDLE"]).resolve()
    contents = app / "Contents"
    router_bin = contents / "MacOS/aether-flash-router"
    cli = contents / "MacOS/aether-flash"
    resources = contents / "Resources"
    pi_node = resources / "pi/node/bin/node"
    pi_entrypoint = resources / "pi/dist/bundle/cli.js"
    assert router_bin.is_file() and cli.is_file()
    assert pi_node.is_file() and pi_entrypoint.is_file()

    with tempfile.TemporaryDirectory(prefix="flash-pi-bundled-") as temp:
        temp = Path(temp)
        profile = temp / "pi-profile"
        profile.mkdir(mode=0o700)
        project = temp / "project"
        project.mkdir()
        db = temp / "flash.db"
        models = temp / "Models"
        bind = f"127.0.0.1:{free_port()}"
        mock = ThreadingHTTPServer(("127.0.0.1", 0), MockSplash)
        splash_addr = f"127.0.0.1:{mock.server_port}"
        env = os.environ.copy()
        env.update({
            "AETHER_FLASH_DB_PATH": str(db),
            "AETHER_FLASH_MODELS_DIR": str(models),
            "AETHER_FLASH_BIND": bind,
            "AETHER_FLASH_SPLASH_ADDR": splash_addr,
            "AETHER_FLASH_MODEL_ID": MODEL,
            "AETHER_FLASH_DATA_DIR": str(temp / "data"),
            "AETHER_FLASH_PI_DIR": str(profile),
            "AETHER_FLASH_PI_BIN": str(pi_node),
            "AETHER_FLASH_PI_ENTRYPOINT": str(pi_entrypoint),
            "PI_CODING_AGENT_DIR": str(profile),
            "PI_OFFLINE": "1",
            "HTTP_PROXY": "http://127.0.0.1:9",
            "HTTPS_PROXY": "http://127.0.0.1:9",
            "http_proxy": "http://127.0.0.1:9",
            "https_proxy": "http://127.0.0.1:9",
            "NO_PROXY": "localhost,127.0.0.1,::1",
            "no_proxy": "localhost,127.0.0.1,::1",
        })
        key = json.loads(subprocess.check_output(
            [router_bin, "create-key", "pi-bundled"], env=env, text=True,
        ))["key"]
        key_file = temp / "pi.key"
        key_file.write_text(key)
        key_file.chmod(0o600)
        mock_thread = threading.Thread(target=mock.serve_forever, daemon=True)
        mock_thread.start()
        router = subprocess.Popen(
            [router_bin], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True,
        )
        base = "http://" + bind
        try:
            for _ in range(120):
                try:
                    with urllib.request.urlopen(base + "/health", timeout=1):
                        break
                except OSError:
                    if router.poll() is not None:
                        raise RuntimeError("Flash router exited before readiness: " + router.stderr.read())
                    time.sleep(0.05)
            else:
                raise RuntimeError("Flash router did not become ready")

            for override in (
                ["--extension", "/tmp/untrusted-pi-extension.js"],
                ["--agent-dir", "/tmp/untrusted-pi-profile"],
            ):
                refused = subprocess.run(
                    [cli, "pi", *override], env=dict(env, AETHER_FLASH_API_KEY_FILE=str(key_file)),
                    text=True, capture_output=True, timeout=5,
                )
                assert refused.returncode != 0, f"Pi accepted bypass option: {override}"
                assert "connection, provider, or model overrides" in refused.stderr, refused.stderr

            result = subprocess.run(
                [cli, "pi", "--print", "--no-session", "--no-tools", "Return a short confirmation."],
                cwd=project,
                env=dict(env, AETHER_FLASH_API_KEY_FILE=str(key_file)),
                text=True,
                capture_output=True,
                timeout=45,
            )
            assert result.returncode == 0, result.stdout + "\n" + result.stderr
            assert "Flash Pi path verified." in result.stdout, result.stdout
            assert len(MockSplash.requests) == 1, len(MockSplash.requests)

            traces = None
            for _ in range(100):
                traces = json_request(base + "/api/usage/traces?range=all", key)
                if traces:
                    break
                time.sleep(0.05)
            assert len(traces) == 1, traces
            assert traces[0]["client"] == "pi-bundled", traces
            assert traces[0]["requested_model"] == MODEL, traces
            assert traces[0]["prompt_tokens"] == 7, traces
            assert traces[0]["completion_tokens"] == 4, traces
            config = json.loads((profile / "models.json").read_text())
            assert list(config["providers"]) == ["aether-flash"], config
            assert config["providers"]["aether-flash"]["baseUrl"] == base + "/v1"
            assert config["providers"]["aether-flash"]["models"][0]["id"] == MODEL
            with sqlite3.connect(db) as connection:
                assert connection.execute(
                    "SELECT client, requested_model, prompt_tokens, completion_tokens "
                    "FROM usage_traces"
                ).fetchone() == ("pi-bundled", MODEL, 7, 4)
            print("PASS: bundled Pi used only Flash, reached the synthetic Splash fixture, and wrote one attributed SQLite trace")
        finally:
            if router.poll() is None:
                router.send_signal(signal.SIGTERM)
                router.wait(timeout=15)
            mock.shutdown()
            mock.server_close()
            mock_thread.join(timeout=2)


if __name__ == "__main__":
    main()
