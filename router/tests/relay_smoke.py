"""Loopback integration smoke check; runs no real engine and downloads no models."""

import json
import os
import signal
import socket
import sqlite3
import subprocess
import tempfile
import threading
import time
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

MODEL = "mlx-community/Qwen4-35B-A3B-4bit"


class MockSplash(BaseHTTPRequestHandler):
    def log_message(self, *_args):
        pass

    def do_POST(self):
        assert self.headers.get("Authorization") is None
        assert self.headers.get("x-api-key") is None
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        assert body["model"] == MODEL
        if body.get("test_upstream_error"):
            self.send_response(400)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(b'{"error":{"code":"context_length_exceeded","message":"context limit"}}')
            return
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream" if body.get("stream") else "application/json")
        self.end_headers()
        if self.path == "/v1/messages":
            response = b'data: {"message":{"usage":{"input_tokens":5}}}\n\ndata: {"usage":{"output_tokens":3}}\n\n'
        elif self.path == "/v1/responses":
            response = b'data: {"response":{"usage":{"input_tokens":5,"output_tokens":3}}}\n\n'
        elif body.get("stream"):
            assert body["stream_options"]["include_usage"] is True
            response = b'data: {"usage":{"prompt_tokens":5,"completion_tokens":3}}\n\n'
        else:
            response = b'{"usage":{"prompt_tokens":5,"completion_tokens":3}}'
        self.wfile.write(response)

    def do_GET(self):
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(json.dumps({"data": [{"id": MODEL, "context_length": 4096}, {"id": "unlisted"}]}).encode())


def request(url, key=None, body=None, method=None):
    headers = {"Content-Type": "application/json"}
    if key:
        headers["Authorization"] = "Bearer " + key
    req = urllib.request.Request(
        url,
        data=json.dumps(body).encode() if body is not None else None,
        headers=headers,
        method=method,
    )
    with urllib.request.urlopen(req, timeout=5) as response:
        return response.status, response.read()


def main():
    root = Path(__file__).resolve().parents[1]
    binary = root / "target/debug/aether-flash-router"
    with tempfile.TemporaryDirectory(prefix="flash-relay-") as temp:
        env = os.environ.copy()
        env["AETHER_FLASH_DB_PATH"] = str(Path(temp) / "flash.db")
        env["AETHER_FLASH_MODELS_DIR"] = str(Path(temp) / "Models")
        key = json.loads(subprocess.check_output([binary, "create-key", "smoke"], env=env, text=True))["key"]
        mock = ThreadingHTTPServer(("127.0.0.1", 0), MockSplash)
        thread = threading.Thread(target=mock.serve_forever, daemon=True)
        thread.start()
        env["AETHER_FLASH_SPLASH_ADDR"] = f"127.0.0.1:{mock.server_port}"
        env["AETHER_FLASH_MODEL_ID"] = MODEL
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            port = sock.getsockname()[1]
        env["AETHER_FLASH_BIND"] = f"127.0.0.1:{port}"
        router = subprocess.Popen([binary], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        base = f"http://127.0.0.1:{port}"
        try:
            for _ in range(100):
                try:
                    request(base + "/health")
                    break
                except OSError:
                    if router.poll() is not None:
                        raise RuntimeError("router exited before health")
                    time.sleep(0.05)
            else:
                raise RuntimeError("router did not start")
            try:
                request(base + "/v1/models")
                raise AssertionError("missing key accepted")
            except urllib.error.HTTPError as error:
                assert error.code == 401
            _, data = request(base + "/v1/models", key)
            assert [m["id"] for m in json.loads(data)["data"]] == [MODEL]
            for route, streaming in [("/v1/chat/completions", False), ("/v1/chat/completions", True),
                                     ("/v1/responses", True), ("/v1/messages", True)]:
                status, _ = request(base + route, key, {"model": MODEL, "stream": streaming})
                assert status == 200
            try:
                request(base + "/v1/chat/completions", key, {"model": "unlisted"})
                raise AssertionError("unlisted model accepted")
            except urllib.error.HTTPError as error:
                assert error.code == 404
            try:
                request(base + "/v1/chat/completions", key, [])
                raise AssertionError("non-object request accepted")
            except urllib.error.HTTPError as error:
                assert error.code == 400
            malformed = urllib.request.Request(base + "/v1/responses", data=b"{", headers={"Authorization": "Bearer " + key, "Content-Type": "application/json"})
            try:
                urllib.request.urlopen(malformed)
                raise AssertionError("malformed JSON accepted")
            except urllib.error.HTTPError as error:
                assert error.code == 400
            try:
                request(base + "/api/usage/traces?range=all")
                raise AssertionError("usage exposed without key")
            except urllib.error.HTTPError as error:
                assert error.code == 401
            _, data = request(base + "/api/settings", key)
            settings_before = json.loads(data)
            assert settings_before["schema_version"] == 1
            assert isinstance(settings_before["cdn_base_url"], str)
            status, data = request(
                base + "/api/settings",
                key,
                {"schema_version": 1, "default_max_context": 8192},
                "PUT",
            )
            assert status == 200 and json.loads(data)["default_max_context"] == 8192
            try:
                request(
                    base + "/api/settings",
                    key,
                    {"models_dir": str(Path(temp) / "ChangedModels"), "retention_days": 0},
                    "PUT",
                )
                raise AssertionError("invalid settings patch accepted")
            except urllib.error.HTTPError as error:
                assert error.code == 422
            _, data = request(base + "/api/settings", key)
            settings_after = json.loads(data)
            assert settings_after["models_dir"] == settings_before["models_dir"]
            assert settings_after["default_max_context"] == 8192
            try:
                request(base + "/api/settings", key,
                        {"default_max_context": 4096, "reset_default_max_context": True}, "PUT")
                raise AssertionError("conflicting context reset accepted")
            except urllib.error.HTTPError as error:
                assert error.code == 422
            status, data = request(base + "/api/settings", key,
                                   {"reset_default_max_context": True}, "PUT")
            assert status == 200 and json.loads(data)["default_max_context"] is None
            _, data = request(base + "/api/settings", key)
            assert json.loads(data)["default_max_context"] is None
            for _ in range(100):
                _, data = request(base + "/api/usage/summary?range=all", key)
                summary = json.loads(data)
                if summary["requests"] == 7:
                    break
                time.sleep(.05)
            assert summary["requests"] == 7 and summary["errors"] == 3 and summary["prompt_tokens"] == 20
            assert summary["completion_tokens"] == 12 and summary["known_usage_requests"] == 4
            assert summary["latency_samples"] == 7 and summary["average_latency_ms"] is not None
            assert summary["ttft_samples"] == 0 and summary["average_ttft_ms"] is None
            for endpoint, expected in (("by-model", MODEL), ("by-client", "smoke")):
                _, data = request(base + "/api/usage/" + endpoint + "?range=all", key)
                result = json.loads(data)
                assert not result["truncated"] and result["rows"][0]["key"] == expected
                assert result["rows"][0]["requests"] == (4 if endpoint == "by-model" else 7)
                assert result["rows"][0]["known_usage_requests"] == 4
                assert result["rows"][0]["latency_samples"] == (4 if endpoint == "by-model" else 7)
                assert result["rows"][0]["average_ttft_ms"] is None
            _, data = request(base + "/api/usage/series?range=all&bucket=hour", key)
            result = json.loads(data)
            assert not result["truncated"] and result["granularity"] == "hour"
            assert sum(row["requests"] for row in result["rows"]) == 7
            try:
                request(base + "/api/usage/series?bucket=minute", key)
                raise AssertionError("invalid series bucket accepted")
            except urllib.error.HTTPError as error:
                assert error.code == 400
            try:
                request(base + "/api/usage/by-client?range=all")
                raise AssertionError("client breakdown exposed without key")
            except urllib.error.HTTPError as error:
                assert error.code == 401
            _, data = request(base + "/api/usage/traces?range=all", key)
            traces = json.loads(data)
            assert len(traces) == 7
            assert sorted(t["status_code"] for t in traces if t["error_type"]) == [400, 400, 404]
            _, data = request(base + "/api/usage/traces/" + traces[0]["request_id"], key)
            assert json.loads(data)["request_id"] == traces[0]["request_id"]
            try:
                request(base + "/v1/chat/completions", key, {"model": MODEL, "stream": True, "test_upstream_error": True})
                raise AssertionError("upstream error was not passed through")
            except urllib.error.HTTPError as error:
                assert error.code == 400
                assert json.loads(error.read())["error"]["code"] == "context_length_exceeded"
            for _ in range(100):
                _, data = request(base + "/api/usage/traces?range=all", key)
                traces = json.loads(data)
                if any(t["error_type"] == "upstream_client_error" for t in traces):
                    break
                time.sleep(.05)
            else:
                raise AssertionError("upstream 400 was not classified")
            router.send_signal(signal.SIGINT)
            assert router.wait(timeout=10) == 0
            with sqlite3.connect(env["AETHER_FLASH_DB_PATH"]) as db:
                assert db.execute("SELECT count(*), sum(prompt_tokens), sum(completion_tokens) FROM usage_traces").fetchone() == (8, 20, 12)
            print("PASS: authentication, model filter, four native relays and SQLite usage")
        finally:
            if router.poll() is None:
                router.send_signal(signal.SIGINT)
                router.wait(timeout=10)
            mock.shutdown()
            mock.server_close()


if __name__ == "__main__":
    main()
