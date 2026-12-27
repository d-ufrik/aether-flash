"""Check both bundled Splash runtimes and local track selection without models."""
import json
import os
import signal
import socket
import subprocess
import tempfile
import time
import urllib.error
import urllib.request
from pathlib import Path


def main():
    root = Path(__file__).resolve().parents[2]
    bundle = os.environ.get("AETHER_FLASH_APP_BUNDLE")
    app = Path(bundle) if bundle else root / "packaging/macos/build/Aether Flash.app"
    app = app / "Contents"
    engines = app / "Resources/engines"
    binary = app / "MacOS/aether-flash-router"
    expected = {"splash-m1-m2": "1.9.1-m1", "splash-m3-plus": "1.9.1"}
    for track, version in expected.items():
        runtime = engines / track
        metadata = json.loads((runtime / "release.json").read_text())
        assert metadata["version"] == version
        env = dict(os.environ, PYTHONNOUSERSITE="1", PYTHONDONTWRITEBYTECODE="1", HF_HUB_OFFLINE="1")
        result = subprocess.check_output([runtime / "python/bin/python3", "-s", "-B", runtime / "install/launcher.py", "--version"], env=env, text=True)
        assert version in result
        assert (runtime / "LICENSE").is_file() and (runtime / "THIRD_PARTY_NOTICES").is_file()
    sharing = json.loads((engines / "python-sharing.json").read_text())
    if sharing["mode"] == "shared":
        major, minor, *_ = map(int, sharing["python_version"].split("."))
        abi = f"python{major}.{minor}"
        runtimes = [(engines / track / "python").resolve() for track in expected]
        assert runtimes[0] == runtimes[1], runtimes
        assert sharing["python_runtime_mode"] == "shared"
        assert sharing["duplicate_python_runtime_bytes_shared"] > 0
        sites = [
            (engines / track / "python/lib" / abi / "site-packages").resolve()
            for track in expected
        ]
        assert sites[0] == sites[1], sites
        assert sharing["runtime_imports_after_trim"] == "passed for both tracks"
        assert sharing["pip_check_before_trim"] == "passed for both tracks"
        for track in expected:
            site = engines / track / "python/lib" / abi / "site-packages"
            assert not (site / "pip").exists(), f"pip unexpectedly shipped for {track}"
    with tempfile.TemporaryDirectory(prefix="flash-bundled-") as tmp:
        root = Path(tmp)
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0)); port = sock.getsockname()[1]
        env = dict(os.environ, AETHER_FLASH_DB_PATH=str(root / "flash.db"),
                   AETHER_FLASH_MODELS_DIR=str(root / "Models"), AETHER_FLASH_BIND=f"127.0.0.1:{port}",
                   AETHER_FLASH_BUNDLED_ENGINES=str(engines))
        env.pop("AETHER_FLASH_SPLASH_RUNTIME", None)
        env.pop("AETHER_FLASH_MODEL_ID", None)
        env.pop("AETHER_FLASH_SPLASH_ADDR", None)
        key = json.loads(subprocess.check_output([binary, "create-key", "test"], env=env, text=True))["key"]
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
            track = health["engine_track"]
            assert track in expected, f"unsupported host track: {track}"
            packages = get("/api/engine/packages", True)
            assert packages["bundled_version"] == expected[track], packages
            assert get("/api/engine/status", True)["phase"] == "stopped"
            print(f"PASS: both packaged runtimes present; {track} selected ({expected[track]}), no models downloaded")
        finally:
            router.send_signal(signal.SIGTERM)
            router.wait(timeout=20)


if __name__ == "__main__": main()
