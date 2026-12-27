"""Exercise signed Splash runtime update, activation, and rollback end to end.

The test creates an ephemeral Ed25519 key and tiny local fixture archives. It
never contacts a public feed, installs a real engine, or downloads a model.
"""

import json
import os
import shlex
import shutil
import socket
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from supervisor_smoke import FAKE, MODEL


def free_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def request(url, key=None, body=None, method=None):
    headers = {"Content-Type": "application/json"}
    if key:
        headers["Authorization"] = "Bearer " + key
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    with urllib.request.urlopen(req, timeout=5) as response:
        payload = response.read()
        return response.status, json.loads(payload) if payload else None


def make_archive(path, version, omit_launcher=False):
    root = path.parent / ("fixture-" + version)
    (root / "python/bin").mkdir(parents=True)
    (root / "install").mkdir()
    (root / "release.json").write_text(
        json.dumps({"version": version, "commit": "a" * 40, "clean": True})
    )
    if not omit_launcher:
        (root / "install/launcher.py").write_text(
            "import json, pathlib, sys\n"
            "if '--version' in sys.argv:\n"
            " data=json.loads(pathlib.Path(__file__).resolve().parents[1].joinpath('release.json').read_text())\n"
            " print('Splash '+data['version'])\n"
            "else:\n"
            f" exec({FAKE!r})\n"
        )
    (root / "python/bin/python3").write_text(
        "#!/bin/sh\n"
        'if [ "$1" = "-V" ]; then echo "Python 3.13.15"; exit 0; fi\n'
        f"exec {shlex.quote(sys.executable)} \"$@\"\n"
    )
    (root / "python/bin/python3").chmod(0o755)
    with tarfile.open(path, "w:gz") as archive:
        archive.add(root, arcname="splash")


def sign_manifest(
    signer,
    key_path,
    root,
    track,
    version,
    archive,
    source_commit="a" * 40,
    source_repository="https://example.invalid/aether-flash-smoke",
):
    unsigned = root / f"{version}.unsigned.json"
    signed = root / f"{version}.json"
    unsigned.write_text(
        json.dumps(
            {
                "schema_version": 1,
                "engine_family": track,
                "version": version,
                "source_repository": source_repository,
                "source_commit": source_commit,
                "python_version": "3.13.15",
                "minimum_macos": "26.4",
                "arch": "aarch64",
                "archive_sha256": "",
                "archive_url": f"engines/{track}/{version}.tar.gz",
                "archive_size_bytes": None,
                "signature_ed25519": "",
            }
        )
    )
    subprocess.run(
        [signer, "sign", key_path, unsigned, archive, signed], check=True, capture_output=True, text=True
    )
    return json.loads(signed.read_text())


def main():
    repo = Path(__file__).resolve().parents[2]
    router_dir = repo / "router"
    prebuilt = os.environ.get("FLASH_SMOKE_PREBUILT_DIR")
    target = Path(prebuilt) if prebuilt else router_dir / "target/debug"
    signer = target / "flash-engine-release"
    router_bin = target / "aether-flash-router"

    with tempfile.TemporaryDirectory(prefix="flash-engine-update-") as temp:
        root = Path(temp)
        key_path = root / "engine-release.pk8"
        if prebuilt:
            shutil.copyfile(Path(prebuilt) / "engine-release.pk8", key_path)
            key_path.chmod(0o600)
        else:
            subprocess.run(
                ["cargo", "build", "--offline", "--bin", "flash-engine-release"],
                cwd=router_dir, check=True, stdout=subprocess.DEVNULL,
            )
            keygen = subprocess.run(
                [signer, "keygen", key_path], check=True, capture_output=True, text=True
            )
            public_key = next(
                line.split("=", 1)[1] for line in keygen.stdout.splitlines()
                if line.startswith("public_key_hex=")
            )
            build_env = dict(os.environ, AETHER_FLASH_ENGINE_RELEASE_PUBLIC_KEY_HEX=public_key)
            subprocess.run(
                ["cargo", "build", "--offline", "--bin", "aether-flash-router"],
                cwd=router_dir, env=build_env, check=True, stdout=subprocess.DEVNULL,
            )

        files = {}
        requested_paths = []
        hold_manifest = threading.Event()
        manifest_entered = threading.Event()
        release_manifest = threading.Event()
        class Feed(BaseHTTPRequestHandler):
            def log_message(self, *_args):
                pass

            def do_GET(self):
                requested_paths.append(self.path)
                if hold_manifest.is_set() and self.path.endswith("/manifest.json"):
                    manifest_entered.set()
                    if not release_manifest.wait(15):
                        self.send_error(503)
                        return
                payload = files.get(self.path)
                if payload is None:
                    self.send_response(404)
                    self.end_headers()
                    return
                self.send_response(200)
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)

        feed = ThreadingHTTPServer(("127.0.0.1", 0), Feed)
        threading.Thread(target=feed.serve_forever, daemon=True).start()
        feed_base = f"http://127.0.0.1:{feed.server_port}"
        bind = f"127.0.0.1:{free_port()}"
        make_archive(root / "bundled.tar.gz", "bundled")
        bundle = root / "bundled-engines"
        bundle.mkdir()
        for family in ("splash-m1-m2", "splash-m3-plus"):
            (bundle / family).symlink_to(root / "fixture-bundled")
        env = dict(
            os.environ,
            AETHER_FLASH_DB_PATH=str(root / "flash.db"),
            AETHER_FLASH_MODELS_DIR=str(root / "Aether Flash Models"),
            AETHER_FLASH_BIND=bind,
            AETHER_FLASH_CDN_URL=feed_base + "/initial-model-cdn",
            AETHER_FLASH_TEST_ENGINE_RELEASE_URL=feed_base + "/git-release",
            AETHER_FLASH_BUNDLED_ENGINES=str(bundle),
            AETHER_FLASH_SPLASH_ADDR=f"127.0.0.1:{free_port()}",
            AETHER_FLASH_SPLASH_DATA_DIR=str(root / "splash-data"),
            FLASH_EXPECT_DATA=str(root / "splash-data"),
            FLASH_EXPECT_MODELS=str(root / "Aether Flash Models"),
            FLASH_RUNTIME_MARKER=str(root / "runtime-marker"),
        )
        key = json.loads(
            subprocess.check_output([router_bin, "create-key", "engine-update-smoke"], env=env, text=True)
        )["key"]
        router = subprocess.Popen([router_bin], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        base = "http://" + bind
        try:
            for _ in range(100):
                try:
                    request(base + "/health")
                    break
                except OSError:
                    if router.poll() is not None:
                        raise RuntimeError("Flash router exited before health")
                    time.sleep(0.05)
            else:
                raise RuntimeError("Flash router did not start")

            _, hardware = request(base + "/api/system/hardware", key)
            track = hardware["track"]
            assert track in ("splash-m1-m2", "splash-m3-plus"), hardware
            model_dir = root / "Aether Flash Models"
            model_dir.mkdir()
            preserved_file = model_dir / "user-data-marker.txt"
            preserved_file.write_text("preserve model directory across engine updates")
            status, settings = request(
                base + "/api/settings",
                key,
                {
                    "schema_version": 1,
                    "retention_days": 30,
                    "default_max_context": 4096,
                    "default_max_concurrent_requests": 1,
                    "cdn_base_url": feed_base + "/changed-model-cdn",
                },
                "PUT",
            )
            assert status == 200 and settings["retention_days"] == 30
            assert settings["cdn_base_url"] == feed_base + "/changed-model-cdn"

            def check_running_runtime(expected):
                status, _ = request(base + "/api/engine/start", key, {
                    "model": MODEL,
                    "allow_low_memory_override": True,
                    "allow_unvalidated_candidate": True,
                }, "POST")
                assert status == 202
                for _ in range(100):
                    _, state = request(base + "/api/engine/status", key)
                    if state["phase"] == "ready":
                        break
                    if state["phase"] == "failed":
                        raise RuntimeError(str(state))
                    time.sleep(0.1)
                else:
                    raise RuntimeError("fixture engine failed to become ready")
                assert Path(env["FLASH_RUNTIME_MARKER"]).read_text() == str(expected.resolve())
                for endpoint in ("install", "rollback"):
                    try:
                        request(base + "/api/engine/packages/" + endpoint, key, {}, "POST")
                        raise AssertionError(f"{endpoint} accepted while engine is running")
                    except urllib.error.HTTPError as error:
                        assert error.code == 409
                status, _ = request(base + "/api/engine/stop", key, {}, "POST")
                assert status == 200

            check_running_runtime(root / "fixture-bundled")

            release_path = f"/git-release/engines/{track}"
            manifest_path = f"{release_path}/manifest.json"
            manifests = {}
            for version in ("smoke-1", "smoke-2", "smoke-bad-runtime"):
                archive = root / f"{version}.tar.gz"
                make_archive(archive, version, omit_launcher=version == "smoke-bad-runtime")
                manifests[version] = sign_manifest(signer, key_path, root, track, version, archive)
                files[f"{release_path}/{version}.tar.gz"] = archive.read_bytes()

            bad = dict(manifests["smoke-1"])
            bad["signature_ed25519"] = "0" * 128
            files[manifest_path] = json.dumps(bad).encode()
            hold_manifest.set()
            status, _ = request(base + "/api/engine/packages/install", key, {}, "POST")
            assert status == 202
            assert manifest_entered.wait(5), "update did not reach the held manifest"
            for path, body in (
                ("/api/engine/start", {"model": MODEL, "allow_unvalidated_candidate": True,
                                       "allow_low_memory_override": True}),
                ("/api/engine/packages/install", {}),
                ("/api/engine/packages/rollback", {}),
            ):
                try:
                    request(base + path, key, body, "POST")
                    raise AssertionError(f"{path} accepted while an update was held")
                except urllib.error.HTTPError as error:
                    assert error.code == 409
            hold_manifest.clear()
            release_manifest.set()

            def wait_for_job(expected_version, expected_error=None):
                last_job = None
                for _ in range(600):
                    _, jobs = request(base + "/api/models/downloads", key)
                    job = next((item for item in jobs if item["id"] == f"engine:{track}"), None)
                    last_job = job
                    if job and expected_error and expected_error in (job.get("error") or ""):
                        return job
                    if (
                        job
                        and job["phase"] == "failed"
                        and expected_version in (job.get("current_file") or "")
                    ):
                        return job
                    if job and job["phase"] == "done":
                        _, inventory = request(base + "/api/engine/packages", key)
                        if inventory["active_version"] == expected_version:
                            return job
                    time.sleep(0.05)
                raise RuntimeError(
                    f"engine update {expected_version} timed out; last job: {last_job}"
                )

            failed = wait_for_job("bad-signature", "signature is invalid")
            assert failed["phase"] == "failed" and "signature is invalid" in (failed["error"] or ""), failed
            _, packages = request(base + "/api/engine/packages", key)
            assert packages["active_version"] is None, packages

            def install(version):
                files[manifest_path] = json.dumps(manifests[version]).encode()
                status, _ = request(base + "/api/engine/packages/install", key, {}, "POST")
                assert status == 202
                job = wait_for_job(version)
                assert job["phase"] == "done", job
                _, inventory = request(base + "/api/engine/packages", key)
                assert inventory["active_version"] == version, inventory
                return inventory

            first = install("smoke-1")
            assert first["installed_versions"] == ["smoke-1"]
            check_running_runtime(root / "engines/releases/smoke-1")
            files[manifest_path] = json.dumps(
                manifests["smoke-bad-runtime"]
            ).encode()
            status, _ = request(base + "/api/engine/packages/install", key, {}, "POST")
            assert status == 202
            bad_runtime = wait_for_job("smoke-bad-runtime", "missing required file")
            assert bad_runtime["phase"] == "failed", bad_runtime
            _, after_bad_runtime = request(base + "/api/engine/packages", key)
            assert after_bad_runtime["active_version"] == "smoke-1", after_bad_runtime
            assert "smoke-bad-runtime" not in after_bad_runtime["installed_versions"]
            second = install("smoke-2")
            assert second["previous_version"] == "smoke-1"
            check_running_runtime(root / "engines/releases/smoke-2")
            status, rollback = request(
                base + "/api/engine/packages/rollback", key, {}, "POST"
            )
            assert status == 200 and rollback["restored_version"] == "smoke-1", rollback
            check_running_runtime(root / "engines/releases/smoke-1")
            _, final = request(base + "/api/engine/packages", key)
            assert final["active_version"] == "smoke-1"
            assert final["previous_version"] == "smoke-2"
            _, final_settings = request(base + "/api/settings", key)
            assert final_settings["retention_days"] == 30
            assert preserved_file.read_text() == "preserve model directory across engine updates"

            # Verify the updater's exact offline launcher probe against the
            # real archive bundled for this test host's track.
            archives = {
                "splash-m1-m2": router_dir.parent
                / "engines/artifacts/splash-m1-m2-1.9.1-m1.tar.gz",
                "splash-m3-plus": router_dir.parent
                / "engines/artifacts/splash-m3-plus-1.9.1.tar.gz",
            }
            real_archive = archives[track]
            with tarfile.open(real_archive, "r:gz") as bundle:
                release_name = next(
                    name for name in bundle.getnames() if name.endswith("/release.json")
                )
                release = json.load(bundle.extractfile(release_name))
            real_version = release["version"]
            source_repository = (
                "https://github.com/paperniuk/splash"
                if track == "splash-m1-m2"
                else "https://github.com/incoai/splash"
            )
            real_manifest = sign_manifest(
                signer,
                key_path,
                root,
                track,
                real_version,
                real_archive,
                source_commit=release["commit"],
                source_repository=source_repository,
            )
            files[f"{release_path}/{real_version}.tar.gz"] = real_archive.read_bytes()
            files[manifest_path] = json.dumps(real_manifest).encode()
            status, _ = request(base + "/api/engine/packages/install", key, {}, "POST")
            assert status == 202
            real_job = wait_for_job(real_version)
            assert real_job["phase"] == "done", real_job
            _, real_inventory = request(base + "/api/engine/packages", key)
            assert real_inventory["active_version"] == real_version, real_inventory
            status, rollback = request(
                base + "/api/engine/packages/rollback", key, {}, "POST"
            )
            assert status == 200 and rollback["restored_version"] == "smoke-1", rollback
            assert preserved_file.read_text() == "preserve model directory across engine updates"
            assert manifest_path in requested_paths, requested_paths
            assert f"{release_path}/{real_version}.tar.gz" in requested_paths, requested_paths
            assert all(path.startswith(release_path + "/") for path in requested_paths), requested_paths
            print(
                f"PASS: ephemeral signed release for {track}; bad signature rejected; "
                "runtime smoke rejected an incomplete package and accepted the "
                f"real bundled {real_version} runtime; fixture install/rollback "
                "and production-archive rollback passed; settings/model-directory "
                "marker preserved; the model CDN received no engine requests; no model downloaded"
            )
        finally:
            router.terminate()
            try:
                router.wait(timeout=5)
            except subprocess.TimeoutExpired:
                router.kill()
                router.wait(timeout=5)
            feed.shutdown()
            feed.server_close()
            # Restore the ordinary fail-closed development router binary.
            if not prebuilt:
                subprocess.run(
                    ["cargo", "build", "--offline", "--bin", "aether-flash-router"],
                    cwd=router_dir, check=True, stdout=subprocess.DEVNULL,
                )


if __name__ == "__main__":
    main()
