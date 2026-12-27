"""Verify a real packaged runtime is selected by a Flash router; no model load."""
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

binary, engine_root, expected_track, expected_version = sys.argv[1:]
with tempfile.TemporaryDirectory(prefix="flash-track-") as tmp:
    root = Path(tmp)
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0)); port = sock.getsockname()[1]
    env = dict(os.environ, AETHER_FLASH_DB_PATH=str(root / "flash.db"),
               AETHER_FLASH_MODELS_DIR=str(root / "Models"), AETHER_FLASH_BIND=f"127.0.0.1:{port}",
               AETHER_FLASH_BUNDLED_ENGINES=engine_root)
    for name in ("AETHER_FLASH_SPLASH_RUNTIME", "AETHER_FLASH_MODEL_ID", "AETHER_FLASH_SPLASH_ADDR"):
        env.pop(name, None)
    key = json.loads(subprocess.check_output([binary, "create-key", "track-test"], env=env, text=True))["key"]
    router = subprocess.Popen([binary], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    base = f"http://127.0.0.1:{port}"
    def get(path, auth=False):
        headers = {"Authorization": "Bearer " + key} if auth else {}
        with urllib.request.urlopen(urllib.request.Request(base + path, headers=headers), timeout=2) as response:
            return json.load(response)
    try:
        for _ in range(100):
            try: health = get("/health"); break
            except (OSError, urllib.error.URLError):
                if router.poll() is not None: raise RuntimeError("router exited")
                time.sleep(.05)
        else: raise RuntimeError("router startup timed out")
        assert health["engine_track"] == expected_track, health
        packages = get("/api/engine/packages", True)
        assert packages["bundled_version"] == expected_version, packages
        assert get("/api/engine/status", True)["phase"] == "stopped"
        print(f"PASS: {expected_track} selected with packaged Splash {expected_version}; no model loaded")
    finally:
        router.send_signal(signal.SIGTERM)
        router.wait(timeout=20)
