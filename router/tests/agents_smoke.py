"""Exercise all five agent launchers (codex, claude, opencode, hermes, pi) and status CLI."""
import json
import os
import signal
import socket
import subprocess
import tempfile
import threading
import time
import urllib.request
from http.server import ThreadingHTTPServer
from pathlib import Path
from relay_smoke import MockSplash, MODEL, request

FAKE = r'''#!/usr/bin/env python3
import json, os, sys, urllib.request
agent = os.path.basename(sys.argv[0]); args = sys.argv[1:]
if agent == "opencode" and args == ["--version"]:
    assert os.environ.get("AETHER_FLASH_API_KEY") is None
    assert os.environ.get("AETHER_FLASH_API_KEY_FILE") is None
    print(os.environ.get("FLASH_TEST_OPENCODE_VERSION", "1.19.4"))
    sys.exit(0)
assert os.environ.get("AETHER_FLASH_API_KEY") is None
assert os.path.realpath(os.getcwd()) == os.path.realpath(os.environ["FLASH_EXPECT_CWD"])
for var in ("NO_PROXY", "no_proxy"):
    val = os.environ.get(var, "")
    assert not val.startswith(","), f"leading comma in {var}: {val!r}"
    assert "localhost,127.0.0.1,::1" in val, f"missing loopback in {var}: {val!r}"
assert "corp.internal" in os.environ.get("NO_PROXY", "")
if agent == "codex":
    assert 'model_provider="aether_flash"' in args
    assert any('wire_api="responses"' in a for a in args)
    assert not any(os.environ["AETHER_FLASH_AGENT_KEY"] in a for a in args)
    key = os.environ["AETHER_FLASH_AGENT_KEY"]
    route = "/v1/responses"
elif agent == "claude":
    assert os.environ.get("ANTHROPIC_API_KEY") is None
    assert os.environ["ANTHROPIC_MODEL"] == os.environ["FLASH_TEST_MODEL"]
    key = os.environ["ANTHROPIC_AUTH_TOKEN"]
    route = "/v1/messages"
elif agent == "opencode":
    assert os.environ.get("OPENCODE_DISABLE_MODELS_FETCH") == "1"
    major = int(os.environ.get("FLASH_TEST_OPENCODE_VERSION", "1.19.4").split(".")[0])
    assert ("--standalone" in args) == (major >= 2), args
    cfg = json.loads(os.environ["OPENCODE_CONFIG_CONTENT"])
    assert cfg["model"] == "aether-flash/" + os.environ["FLASH_TEST_MODEL"]
    provider = cfg["provider"]["aether-flash"]
    assert provider["options"]["baseURL"] == "http://" + os.environ["AETHER_FLASH_BIND"] + "/v1"
    key = provider["options"]["apiKey"]
    route = "/v1/chat/completions"
elif agent == "hermes":
    cfg_path = os.path.join(os.environ["HERMES_HOME"], "config.yaml")
    text = open(cfg_path).read()
    assert "${AETHER_FLASH_AGENT_KEY}" in text
    assert os.environ["AETHER_FLASH_AGENT_KEY"] not in text, "plaintext key written to hermes config!"
    assert "--provider" in args and "custom" in args
    key = os.environ["AETHER_FLASH_AGENT_KEY"]
    route = "/v1/chat/completions"
elif agent == "pi":
    assert os.environ.get("OPENAI_API_KEY") is None
    assert os.environ.get("ANTHROPIC_API_KEY") is None
    models_path = os.path.join(os.environ["PI_CODING_AGENT_DIR"], "models.json")
    cfg = json.load(open(models_path))
    assert list(cfg["providers"].keys()) == ["aether-flash"], f"unexpected providers: {cfg}"
    pi_model = cfg["providers"]["aether-flash"]["models"][0]
    assert pi_model["maxTokens"] == min(32768, max(1, pi_model["contextWindow"] // 4)), pi_model
    assert cfg["providers"]["aether-flash"]["apiKey"] == "!printenv AETHER_FLASH_AGENT_KEY"
    assert os.environ["AETHER_FLASH_AGENT_KEY"] not in open(models_path).read()
    assert "--provider" in args and "aether-flash" in args
    key = os.environ["AETHER_FLASH_AGENT_KEY"]
    route = "/v1/chat/completions"
else:
    raise AssertionError(f"unknown fake agent {agent}")
assert "--print" in args
req = urllib.request.Request("http://" + os.environ["AETHER_FLASH_BIND"] + route,
    data=json.dumps({"model": os.environ["FLASH_TEST_MODEL"], "stream": True}).encode(),
    headers={"Authorization": "Bearer " + key, "Content-Type": "application/json"})
with urllib.request.urlopen(req) as response:
    assert response.status == 200
    response.read()
'''


def main():
    root = Path(__file__).resolve().parents[1]
    router_bin = root / "target/debug/aether-flash-router"
    launcher = root / "target/debug/aether-flash"
    agents = ("codex", "claude", "opencode", "hermes", "pi")
    with tempfile.TemporaryDirectory(prefix="flash-agents-") as tmp:
        temp = Path(tmp)
        for name in agents:
            path = temp / name
            path.write_text(FAKE)
            path.chmod(0o755)
        workdir = temp / "project"
        workdir.mkdir()
        env = os.environ.copy()
        env.pop("no_proxy", None)
        env.update(
            AETHER_FLASH_DB_PATH=str(temp / "flash.db"),
            AETHER_FLASH_MODELS_DIR=str(temp / "Models"),
            AETHER_FLASH_DATA_DIR=str(temp / "FlashData"),
            PATH=str(temp) + os.pathsep + env["PATH"],
            FLASH_TEST_MODEL=MODEL,
            ANTHROPIC_API_KEY="old-key",
            OPENAI_API_KEY="old-openai-key",
            NO_PROXY="corp.internal",
            FLASH_EXPECT_CWD=str(workdir),
        )
        created = {
            name: json.loads(subprocess.check_output([router_bin, "create-key", name], env=env, text=True))
            for name in (*agents, "revoked")
        }
        keys = {name: item["key"] for name, item in created.items()}
        mock = ThreadingHTTPServer(("127.0.0.1", 0), MockSplash)
        threading.Thread(target=mock.serve_forever, daemon=True).start()
        env.update(AETHER_FLASH_SPLASH_ADDR=f"127.0.0.1:{mock.server_port}", AETHER_FLASH_MODEL_ID=MODEL)
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            env["AETHER_FLASH_BIND"] = f"127.0.0.1:{sock.getsockname()[1]}"
        router = subprocess.Popen([router_bin], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        base = "http://" + env["AETHER_FLASH_BIND"]
        try:
            for _ in range(100):
                try:
                    request(base + "/health")
                    break
                except OSError:
                    time.sleep(0.05)
            else:
                raise RuntimeError("router did not start")

            # Verify `aether-flash status`
            status_out = subprocess.check_output(
                [launcher, "status"],
                env=dict(env, AETHER_FLASH_API_KEY=keys["codex"]),
                text=True,
            )
            status_json = json.loads(status_out)
            assert status_json["health"]["status"] == "ok"
            assert status_json["models"]["data"][0]["id"] == MODEL

            for name in agents:
                key = keys[name]
                if name == "pi":
                    key_file = temp / "pi.key"
                    key_file.write_text(key)
                    key_file.chmod(0o600)
                    child_env = dict(
                        env,
                        AETHER_FLASH_API_KEY_FILE=str(key_file),
                        AETHER_FLASH_PI_BIN=str(temp / "pi"),
                    )
                    child_env.pop("AETHER_FLASH_API_KEY", None)
                else:
                    child_env = dict(env, AETHER_FLASH_API_KEY=key)
                subprocess.run([launcher, name, "--print"], env=child_env, cwd=workdir, check=True)
                blocked_args = [
                    ["--model=elsewhere"],
                    ["--model", "elsewhere"],
                    ["-m", "elsewhere"],
                    ["--provider", "openai"],
                    ["--config", "foo"],
                    ["--config=foo"],
                    ["-c", "model=elsewhere"],
                ]
                if name == "codex":
                    blocked_args.append(["-cmodel=elsewhere"])
                if name == "opencode":
                    blocked_args.extend([
                        ["--server", "http://127.0.0.1:4096"],
                        ["--server=http://127.0.0.1:4096"],
                        ["--attach", "http://127.0.0.1:4096"],
                    ])
                if name == "pi":
                    blocked_args.extend([
                        ["--extension", "/tmp/untrusted-pi-extension.js"],
                        ["--extension=/tmp/untrusted-pi-extension.js"],
                        ["-e", "/tmp/untrusted-pi-extension.js"],
                        ["-e/tmp/untrusted-pi-extension.js"],
                        ["--agent-dir", "/tmp/untrusted-pi-profile"],
                        ["--agent-dir=/tmp/untrusted-pi-profile"],
                    ])
                for bad in blocked_args:
                    refused = subprocess.run([launcher, name, *bad], env=child_env, capture_output=True)
                    assert refused.returncode != 0, f"{name} accepted blocked args {bad}"
                bad_bind = dict(child_env, AETHER_FLASH_BIND="192.0.2.1:8181")
                assert subprocess.run([launcher, name, "--print"], env=bad_bind, capture_output=True).returncode != 0

            # OpenCode 2 must isolate its service so it reads this launch's
            # inline Flash config. OpenCode 1 uses its own command process.
            opencode_v2_env = dict(
                env,
                AETHER_FLASH_API_KEY=keys["opencode"],
                FLASH_TEST_OPENCODE_VERSION="2.1.0",
            )
            subprocess.run([launcher, "opencode", "--print"], env=opencode_v2_env, cwd=workdir, check=True)

            # Revoked key must fail before launching the client.
            del_req = urllib.request.Request(
                base + "/api/keys/" + created["revoked"]["id"],
                method="DELETE",
                headers={"Authorization": "Bearer " + keys["codex"]},
            )
            with urllib.request.urlopen(del_req, timeout=5) as resp:
                assert resp.status == 204
            revoked_env = dict(env, AETHER_FLASH_API_KEY=keys["revoked"])
            assert subprocess.run([launcher, "codex", "--print"], env=revoked_env, capture_output=True).returncode != 0

            # Live Pi key lifecycle while router is running: create inference-scoped key via
            # POST /api/keys -> use via 0600 key file -> revoke -> verify rejection -> recreate & reuse.
            def api_json(path, method="GET", body=None):
                req = urllib.request.Request(
                    base + path,
                    data=json.dumps(body).encode() if body is not None else None,
                    method=method,
                    headers={"Authorization": "Bearer " + keys["codex"], "Content-Type": "application/json"},
                )
                with urllib.request.urlopen(req, timeout=5) as resp:
                    raw = resp.read()
                    return resp.status, json.loads(raw) if raw else None

            st, pi_live1 = api_json("/api/keys", "POST", {"name": "pi-live", "scope": "inference"})
            assert st == 201 and pi_live1["scope"] == "inference"
            live_file = temp / "pi-live.key"
            live_file.write_text(pi_live1["key"])
            live_file.chmod(0o600)
            live_env = dict(env, AETHER_FLASH_API_KEY_FILE=str(live_file))
            live_env["AETHER_FLASH_PI_BIN"] = str(temp / "pi")
            live_env.pop("AETHER_FLASH_API_KEY", None)
            subprocess.run([launcher, "pi", "--print"], env=live_env, cwd=workdir, check=True)
            st, _ = api_json("/api/keys/" + pi_live1["id"], "DELETE")
            assert st == 204
            assert subprocess.run([launcher, "pi", "--print"], env=live_env, cwd=workdir, capture_output=True).returncode != 0
            st, pi_live2 = api_json("/api/keys", "POST", {"name": "pi-live", "scope": "inference"})
            assert st == 201
            live_file.write_text(pi_live2["key"])
            live_file.chmod(0o600)
            subprocess.run([launcher, "pi", "--print"], env=live_env, cwd=workdir, check=True)

            for _ in range(100):
                _, raw = request(base + "/api/usage/traces?range=all", keys["codex"])
                traces = json.loads(raw)
                if len(traces) == len(agents) + 3:
                    break
                time.sleep(0.05)
            assert len(traces) == len(agents) + 3, traces
            assert {t["client"] for t in traces} == set(agents) | {"pi-live"}, traces
            assert {t["protocol"] for t in traces} == {"/v1/responses", "/v1/messages", "/v1/chat/completions"}
            _, raw_clients = request(base + "/api/usage/by-client?range=all", keys["codex"])
            clients = {row["key"]: row for row in json.loads(raw_clients)["rows"]}
            assert set(clients) == set(agents) | {"pi-live"}, clients
            for name in agents:
                count = 2 if name == "opencode" else 1
                assert clients[name]["requests"] == count
                assert clients[name]["prompt_tokens"] == 5 * count
                assert clients[name]["completion_tokens"] == 3 * count
                assert clients[name]["known_usage_requests"] == count
            assert clients["pi-live"]["requests"] == 2
            print("PASS: All 5 agents (OpenCode 1.x/2.x launch, Codex, Claude, Hermes, Pi), live Pi key lifecycle, status CLI & traces")
        finally:
            router.send_signal(signal.SIGTERM)
            router.wait(timeout=20)
            mock.shutdown()


if __name__ == "__main__":
    main()
