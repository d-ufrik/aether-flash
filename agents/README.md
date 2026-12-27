# Aether Flash coding agents

Flash provides `aether-flash codex|claude|opencode|hermes|pi [arguments]` and
`aether-flash status`. The launcher reads Flash's loopback bind, confirms one
ready model through authenticated `/v1/models`, then configures the selected
client to use only the Flash router. It rejects command-line provider, model,
and config overrides that could redirect the client. Agent inference goes
through Flash's authenticated API; the private Splash port is never passed to
an agent.

## Launch

The native menu bar app creates local admin and inference keys on first run;
it does not ask the user for a key. For terminal launches, use **Copy Admin
API Key** from the Flash menu, then set the environment for the command:

```sh
export AETHER_FLASH_BIND=127.0.0.1:8281
export AETHER_FLASH_API_KEY='sk-flash-…'
aether-flash codex
aether-flash claude
aether-flash opencode
aether-flash hermes
```

The non-Pi clients must already be installed and available on `PATH`. Pi is
trimmed, pinned and bundled with Flash, including its private Node 22.23.3
runtime. Use `aether-flash pi` from the terminal, or **Launch Pi** from Flash's
native menu bar menu. The native path reads the `0600` inference-key file and
does not put the key value in the command line.

## Isolation and credentials

- Flash provides each client its detected model ID, router URL and context
  limits. The launcher refuses multiple/no ready model conditions and checks
  the key with the router before starting a client.
- OpenCode launches with `OPENCODE_DISABLE_MODELS_FETCH=1`, so its startup
  does not depend on the public models.dev catalog. Its configured provider
  and inference requests stay pointed at the authenticated Flash router.
  Flash probes OpenCode's major version: v2 launches in its private
  `--standalone` service so it reads this launch's inline provider config;
  unparseable versions fail closed. Explicit `--server`/`--attach` overrides
  are rejected to keep model traffic on Flash.
- The key is passed to the child process environment and removed from the
  launcher's environment. Pi runs with a private profile under Flash's
  application data, `PI_OFFLINE=1`, extensions/MCP disabled, and only the
  Flash provider/model in its generated `models.json`. It does not read or
  alter `~/.pi/agent`.
- Pi strips inherited hosted-provider keys. Client config/API overrides are
  rejected. External tools are launched in the caller's current working
  directory; Flash does not rewrite their existing user config files.
- No credentials are stored in Flash's SQLite traces. Request attribution uses
  the Flash key label; that label is supplied by its creator and does not prove
  executable identity.

## Verification boundary

`router/tests/agents_smoke.py` uses fake client executables and a loopback mock
Splash server to check all five launchers, endpoint/model/key wiring, blocked
overrides, live Pi key rotation, status, and trace attribution. This verifies
launcher configuration, not compatibility with each current third-party client
release. Real Codex, Claude Code, OpenCode and Hermes launch/inference checks
remain release gates.
