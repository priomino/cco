# CCO host agent (optional, opt-in)

A whitelisted MCP-over-HTTP agent that runs on your **host PC** and lets
Claude Code — which runs inside the `cco-engine-cpu` container — execute a
small, configurable set of commands on the host. Execution is always performed
by the agent on the host; Claude Code only sends structured tool calls.

This is **not** part of the default install. Copy `scripts/host-agent` to a
folder on your host, customize `allowlist.json`, and run the agent manually.
Nothing in the compose stack or the default scripts references it.

## Why this exists

CCO runs entirely offline inside a container (`internal: true`, no published
ports). Sometimes you want Claude Code to do something on the host — list a
project folder, check a log, run a build script — without opening the container
or giving Claude arbitrary shell access.

This agent is the escape hatch. It is deliberately **not** an "run anything"
backdoor: only commands listed in `allowlist.json` can run, and callers can
only supply values for named, regex-validated template parameters.

## How it works

```
Claude Code (inside cco-engine-cpu container)
        │ MCP over HTTP (JSON-RPC)
        ▼
host.docker.internal:CCO_HOST_AGENT_PORT   ← host_agent.py on the host
        │
        ▼
  allowlist.json → fixed exe + validated args → subprocess on host
```

The agent binds to `127.0.0.1` by default. From inside the container you reach
it at `http://host.docker.internal:<port>/mcp` (Docker Desktop / Rancher
Desktop route `host.docker.internal` to the host gateway). The `cco_net`
network is `internal: true`, so it cannot reach the internet — but it *can*
reach the host gateway.

## Files

- `host_agent.py` — the MCP-over-HTTP server (Python 3, stdlib only).
- `allowlist.json` — the command whitelist. Edit this to add your own
  commands. This is the only file you normally need to change.
- `claude_mcp_config.json` — example Claude Code MCP client config.

## Setup

### 1. Copy to your host

```bash
# on Windows host (PowerShell)
Copy-Item -Recurse C:\path\to\cco\scripts\host-agent C:\Users\you\cco-host-agent

# on macOS host
cp -r /path/to/cco/scripts/host-agent ~/cco-host-agent
```

### 2. Edit the allowlist

Open `allowlist.json` and add the commands you trust. Each entry:

```json
{
  "name": "my_build",
  "description": "Run the project build script.",
  "exe": "pwsh",
  "args": ["-File", "C:\\projects\\myapp\\build.ps1", "-Target", "{target}"],
  "cwd": null,
  "params": {
    "target": {
      "pattern": "^(debug|release)$",
      "required": true
    }
  },
  "timeout": 300
}
```

Rules:
- `exe` is a fixed executable path/name — the caller cannot change it.
- `args` is a fixed argument list; `{name}` placeholders are interpolated
  from validated caller values only.
- `params` maps each placeholder to a regex `pattern` the supplied value must
  fully match. Unmatched values are rejected before execution.
- `cwd` (optional) sets the working directory.
- `timeout` (optional, seconds) caps execution; the agent kills the process
  on timeout.

Only `exe`, fixed literal args, and validated `{name}` interpolations ever
reach the OS shell. Command injection through parameters is not possible.

### 3. Run the agent

```bash
# Windows (PowerShell)
python scripts/host-agent/host_agent.py --config scripts/host-agent/allowlist.json --port 8765

# macOS
python3 scripts/host-agent/host_agent.py --config scripts/host-agent/allowlist.json --port 8765
```

By default it binds to `0.0.0.0` so the container can reach it via `host.docker.internal`.

### 4. Wire Claude Code to it

Give Claude Code an MCP client config pointing at the agent. Example
(`claude_mcp_config.json`):

```json
{
  "mcpServers": {
    "cco-host": {
      "command": "python3",
      "args": ["/home/cco/.local/bin/mcp_http_client.py", "http://mcp-bridge:8765/mcp"]
    }
  }
}
```

The exact client invocation depends on your Claude Code version and how it
accepts MCP servers. The agent speaks standard MCP (`initialize`,
`tools/list`, `tools/call`) over JSON-RPC at `POST /mcp`, so any MCP-compliant
HTTP client works.

Once connected, Claude Code will see the whitelisted commands as tools and can
call them with `{"name": "list_dir", "arguments": {"path": "/tmp/cco"}}`.

### 5. Optional: start the agent with the stack

If you want the agent to start together with CCO, add it to your host's
startup (or a small wrapper script) — it is intentionally **not** part of
`docker/compose.yaml` so the default offline stack stays unchanged.

## Security notes

- **Treat the agent like sudo.** Anyone who can reach `host.docker.internal:<port>`
  from the container can run every command in `allowlist.json`. Only add
  commands you are comfortable with Claude Code invoking.
- The agent binds to `0.0.0.0` by default so the container can reach it via
  `host.docker.internal`. If you prefer to limit exposure, pass `--bind 127.0.0.1`
  (then the container cannot reach it) or bind to your host's gateway/LAN IP.
- `allowlist.json` is the security boundary. Review it before running.
- Commands run under the user account that started the agent — no privilege
  escalation is performed by the agent itself.

## Customizing

This is an example component. Adjust `allowlist.json`, the binder address, the
transport (HTTP default; a Unix-socket variant could be added), and the
executables to suit your host and workflow. The agent is ~150 lines of
stdlib Python and is meant to be hacked on.
