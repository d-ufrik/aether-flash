"""Measure Flash proxy overhead against a deterministic local mock.

This is not a Splash or model benchmark. Both direct and routed calls reach
the same in-process-independent loopback fixture with an empty, fixed response.
"""

import json
import os
import signal
import socket
import statistics
import subprocess
import tempfile
import threading
import time
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

MODEL = "mlx-community/Qwen4-35B-A3B-4bit"
RESPONSE = json.dumps(
    {
        "id": "bench-local",
        "object": "chat.completion",
        "choices": [{"index": 0, "message": {"role": "assistant", "content": "ok"}}],
        "usage": {"prompt_tokens": 2, "completion_tokens": 1, "total_tokens": 3},
    }
).encode()


class MockSplash(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_args):
        pass

    def do_POST(self):
        self.rfile.read(int(self.headers.get("Content-Length", "0")))
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(RESPONSE)))
        self.end_headers()
        self.wfile.write(RESPONSE)


def free_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def percentile(values, fraction):
    ordered = sorted(values)
    index = round((len(ordered) - 1) * fraction)
    return ordered[index]


def post(url, body, key=None):
    headers = {"Content-Type": "application/json"}
    if key:
        headers["Authorization"] = "Bearer " + key
    req = urllib.request.Request(url, data=body, headers=headers, method="POST")
    start = time.perf_counter_ns()
    with urllib.request.urlopen(req, timeout=5) as response:
        result = response.read()
        assert response.status == 200
    return (time.perf_counter_ns() - start) / 1_000_000, result


def main():
    router_dir = Path(__file__).resolve().parents[1]
    binary = router_dir / "target/debug/aether-flash-router"
    body = json.dumps(
        {"model": MODEL, "messages": [{"role": "user", "content": "ping"}]}
    ).encode()

    with tempfile.TemporaryDirectory(prefix="flash-proxy-bench-") as temporary:
        root = Path(temporary)
        mock = ThreadingHTTPServer(("127.0.0.1", 0), MockSplash)
        mock_thread = threading.Thread(target=mock.serve_forever, daemon=True)
        mock_thread.start()
        direct_url = f"http://127.0.0.1:{mock.server_port}/v1/chat/completions"
        bind = f"127.0.0.1:{free_port()}"
        env = dict(
            os.environ,
            AETHER_FLASH_DB_PATH=str(root / "flash.db"),
            AETHER_FLASH_MODELS_DIR=str(root / "Models"),
            AETHER_FLASH_SPLASH_ADDR=f"127.0.0.1:{mock.server_port}",
            AETHER_FLASH_MODEL_ID=MODEL,
            AETHER_FLASH_BIND=bind,
        )
        key = json.loads(
            subprocess.check_output(
                [binary, "create-key", "proxy-overhead-bench"], env=env, text=True
            )
        )["key"]
        router = subprocess.Popen(
            [binary], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL
        )
        routed_url = f"http://{bind}/v1/chat/completions"
        try:
            health_url = f"http://{bind}/health"
            for _ in range(200):
                try:
                    with urllib.request.urlopen(health_url, timeout=1):
                        break
                except OSError:
                    if router.poll() is not None:
                        raise RuntimeError("Flash router exited before health")
                    time.sleep(0.025)
            else:
                raise RuntimeError("Flash router did not become healthy")

            for _ in range(10):
                post(direct_url, body)
                post(routed_url, body, key)

            direct_ms = []
            routed_ms = []
            added_ms = []
            for _ in range(100):
                direct_time, direct_body = post(direct_url, body)
                routed_time, routed_body = post(routed_url, body, key)
                assert direct_body == RESPONSE
                assert json.loads(routed_body)["choices"][0]["message"]["content"] == "ok"
                direct_ms.append(direct_time)
                routed_ms.append(routed_time)
                added_ms.append(routed_time - direct_time)

            print(
                "Local empty-response proxy benchmark (100 paired requests; no model): "
                f"direct p50={statistics.median(direct_ms):.3f} ms, "
                f"routed p50={statistics.median(routed_ms):.3f} ms, "
                f"added p50={statistics.median(added_ms):.3f} ms, "
                f"added p95={percentile(added_ms, 0.95):.3f} ms, "
                f"added p99={percentile(added_ms, 0.99):.3f} ms"
            )
        finally:
            if router.poll() is None:
                router.send_signal(signal.SIGINT)
                router.wait(timeout=10)
            mock.shutdown()
            mock.server_close()


if __name__ == "__main__":
    main()
