"""Verify native switch sends stop before start and does not start after stop failure."""
import http.server
import os
from pathlib import Path
import subprocess
import tempfile
import threading

class Server(http.server.ThreadingHTTPServer):
    def __init__(self, stop_status):
        super().__init__(("127.0.0.1", 0), Handler)
        self.stop_status = stop_status
        self.actions = []

class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass
    def do_GET(self):
        self.send_response(503)
        self.end_headers()
    def do_POST(self):
        self.rfile.read(int(self.headers.get("Content-Length", "0")))
        self.server.actions.append(self.path)
        self.send_response(self.server.stop_status if self.path == "/api/engine/stop" else 200)
        self.end_headers()
        self.wfile.write(b'{}')

root = Path(__file__).resolve().parents[1]
servers = [Server(200), Server(500)]
for server in servers:
    threading.Thread(target=server.serve_forever, daemon=True).start()
try:
    with tempfile.TemporaryDirectory(prefix="flash-switch-smoke-") as tmp:
        binary = Path(tmp) / "smoke"
        env = dict(os.environ, CLANG_MODULE_CACHE_PATH="/tmp/flash-clang-cache", SWIFT_MODULECACHE_PATH="/tmp/flash-swift-cache")
        sources = [root / "Sources/AetherFlashApp" / f for f in ("FlashClient.swift", "RouterProcess.swift", "FlashWindow.swift")]
        subprocess.run(["swiftc", *map(str, sources), str(root / "Tests/ModelSwitchSmoke.swift"), "-o", str(binary)], env=env, check=True)
        subprocess.run([binary, *(str(s.server_port) for s in servers)], check=True)
        assert servers[0].actions == ["/api/engine/stop", "/api/engine/start"], servers[0].actions
        assert servers[1].actions == ["/api/engine/stop"], servers[1].actions
        print("PASS: stop precedes start; stop failure prevents start")
finally:
    for server in servers:
        server.shutdown()
        server.server_close()
