"""Exercise native key validation against a local HTTP fixture, with no credentials."""
import http.server
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import threading

class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_args):
        pass

    def do_GET(self):
        assert self.path == "/v1/models"
        key = self.headers.get("Authorization")
        self.send_response({"Bearer accepted": 200, "Bearer revoked": 401}.get(key, 500))
        self.end_headers()

root = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory(prefix="flash-key-validation-") as tmp:
    binary = Path(tmp) / "smoke"
    env = dict(os.environ, CLANG_MODULE_CACHE_PATH="/tmp/flash-clang-cache", SWIFT_MODULECACHE_PATH="/tmp/flash-swift-cache")
    subprocess.run(["swiftc", str(root / "Sources/AetherFlashApp/FlashClient.swift"), str(root / "Tests/KeyValidationSmoke.swift"), "-o", str(binary)], check=True, env=env)
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    with socket.socket() as closed:
        closed.bind(("127.0.0.1", 0))
        closed_port = closed.getsockname()[1]
    try:
        subprocess.run([binary, str(server.server_port), str(closed_port)], check=True)
    finally:
        server.shutdown()
        server.server_close()
