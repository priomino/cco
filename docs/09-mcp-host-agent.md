# MCP host agent - run whitelisted commands on your PC from Claude Code

## What this is

The CCO stack runs Claude Code inside a Docker container that has **no internet access** and **no direct access to your host PC**. By default Claude Code can only read/edit files and run Bash inside the container.

The **MCP host agent** is an optional, opt-in component that breaks that isolation in a controlled way: it lets Claude Code run a small, pre-approved set of commands on your Windows host (for example "list this directory" or "read this file"). Claude Code never gets a shell on your host — it can only trigger commands you explicitly allow.

The feature is disabled by default. Nothing runs unless you start the host agent yourself.

## What MCP is (50-second version)

**MCP = Model Context Protocol.** It's a standard way for an AI client (here, Claude Code) to talk to "servers" that expose tools. A client sends JSON-RPC messages like:

```json
{"jsonrpc": "2.0", "id": 1, "method": "tools/list"}
{"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "echo_back", "arguments": {"text": "hello"}}}
```

and gets JSON responses back. MCP itself doesn't care how the messages travel — it can be stdio (local process), HTTP, WebSocket, etc. In CCO the messages travel **stdin/stdout inside the container → HTTP on your host → back through a TCP bridge → stdout inside the container**.

## How the pieces fit together

```
Claude Code (container, cco_net)
        │  MCP JSON-RPC on stdin/stdout
        ▼
mcp_http_client.py   (stdio → HTTP POST)
        │  HTTP over cco_net
        ▼
mcp_bridge.py          (TCP proxy on :8765)
        │  TCP to host gateway
        ▼
host_agent.py   (Windows host, port 8765)
        │  whitelisted command (allowlist.json)
        ▼
your host PC
```

| Piece | File | Runs on | What it does |
|-------|------|---------|--------------|
| Bridge | `docker/claude/mcp_bridge.py` | Inside the `cco-claude` container | Raw TCP proxy. Listens on `:8765`, forwards everything to `host.docker.internal:8765` (your host). |
| MCP client | `docker/claude/mcp_http_client.py` | Inside the `cco-claude` container | Reads MCP messages from stdin, POSTs them over HTTP, writes responses back to stdout. |
| Host agent | `scripts/host-agent/host_agent.py` | Your Windows host | HTTP server at `/mcp`. Validates every request against `allowlist.json`, then runs the matching command. |
| Allowlist | `scripts/host-agent/allowlist.json` | Your Windows host | The only commands Claude Code is allowed to trigger. Edit this to add your own. |
| Test | `scripts/windows/test-mcp.ps1` (or `.sh`) | Your host | End-to-end test: verifies the bridge, then asks Claude Code to call `echo_back`. |
|------|-------------------------------------------|-----------|----------------------------------------------------------------------------------------|

**Network topology:** The engine's compose network (`cco_net`) is `internal: true` — no route to the internet. But it can reach the host gateway (`host.docker.internal`), which is how the container talks to the host agent. A second Docker network (`cco_bridge`) lets the bridge container sit on both `cco_net` and the host side.

**Security model:** Only commands listed in `allowlist.json` can ever run. There is no arbitrary shell. Each entry names a fixed executable and a fixed argument template; callers supply only named values, and each value is checked against an allow-regex before being interpolated (so command injection via parameters is not possible). The agent binds to `127.0.0.1` by default.

## Quick start

1. On your Windows host, open a terminal in `scripts/host-agent/`.
2. Review `allowlist.json` — it ships with four read-only/smoke-test commands (`host_info`, `list_dir`, `read_file`, `echo_back`). Edit it if you want more (see below).
3. Start the agent:
   ```powershell
   python scripts/host-agent/host_agent.py --config scripts/host-agent/allowlist.json --port 8765 --bind 127.0.0.1
   ```
4. Run the test (it starts the bridge, wires Claude Code, and does a live round-trip):
   ```powershell
   powershell -ExecutionPolicy Bypass -File scripts/windows/test-mcp.ps1 --skip-llm
   ```
   Omit `--skip-llm` to also run the Phase 2 Claude Code round-trip (slower, needs the model loaded).

## How to add your own MCP command

You do not need to rebuild any image or touch Python code. Everything is data-driven through `allowlist.json`.

### Step 1 — Pick a command name and an executable

Choose a name (e.g. `my_tool`) and the executable on your host that will run it (e.g. `powershell`, `git`, `ls`). The executable must exist on your host's PATH (or give an absolute path).

### Step 2 — Add an entry to `allowlist.json`

Open `scripts/host-agent/allowlist.json` and add a command object under `"commands"`:

```json
"my_tool": {
  "description": "What my tool does (shown to Claude Code).",
  "exe": "powershell",
  "args": ["-NoProfile", "-Command", "Get-Item -Path {path}"],
  "params": {
    "path": {
      "description": "File or directory to inspect.",
      "pattern": "^/((tmp|home|Users|projects|Users/[^/]+))(/[^/]+)*$",
      "required": true
    }
  },
  "timeout": 10
}
```

Key fields:
- `exe` — the executable to run (fixed, caller cannot change it).
- `args` — argument template. `{name}` placeholders are interpolated with validated caller values. Everything else is literal.
- `params` — named parameters the caller may supply. Each needs:
  - `description` — shown to Claude Code in the tool schema.
  - `pattern` — a regex the value must fully match. Be restrictive (e.g. allow only safe characters, whitelist paths).
  - `required` — whether the caller must supply it.
  - `default` — optional default when not supplied and not required.
- `timeout` — seconds before the command is killed.

### Step 3 — Restart the host agent

The allowlist is read at startup, so restart `host_agent.py` after editing `allowlist.json`.

## Streaming mode (long-running commands)

By default a command runs buffered: the host agent waits for it to finish, then returns all of stdout/stderr plus the exit code in one JSON-RPC response. For long-running commands that can take minutes, set `"stream": true` on the allowlist entry:

```json
"tail_log": {
  "description": "Tail a log file and stream new lines as they arrive.",
  "exe": "powershell",
  "args": ["-NoProfile", "-Command", "Get-Content -Path {path} -Wait -Tail 20"],
  "stream": true,
  "params": {
    "path": {
      "description": "Log file to tail.",
      "pattern": "^/((tmp|home|Users|projects|Users/[^/]+))(/[^/]+)*\\.log$",
      "required": true
    }
  },
  "timeout": 300
}
```

How stream mode works:

1. Claude Code calls `tools/call` for a stream entry. The host agent replies with HTTP `200` and `Content-Type: text/event-stream`.
2. The host agent starts the process and sends each stdout line as an SSE event: `event: stdout\ndata: "<line>"\n\n`.
3. When the process exits, it sends a final `event: done\ndata: {"exit_code": N, "stderr": "..."}\n\n` and closes the connection.
4. `mcp_http_client.py` parses the SSE stream on the container side and forwards each event as a separate JSON-RPC response to Claude Code on stdout, so Claude Code sees progress line by line instead of waiting for the end.

SSE events are: `stdout` (one line of output), `stderr` (timeout or fatal errors), `done` (final exit code + captured stderr), and `error` (policy rejection before the process starts).

To call a streamed command from Claude Code, you use the same `tools/call` interface as a normal command — nothing changes on the Claude Code side. The client handles the SSE framing transparently.

The demo command `stream_ping` (ping a host 5 times) ships in `allowlist.json` to exercise stream mode.

### Step 4 — Tell Claude Code about it

Claude Code reads MCP servers from a `.claude.json` file at the project root. Add an entry pointing at the bridge:

```json
{
  "mcpServers": {
    "my-host": {
      "command": "python3",
      "args": ["/home/cco/.local/bin/mcp_http_client.py", "http://mcp-bridge:8765/mcp"]
    }
  }
}
```

The `command` and `args` are fixed — they always point at the bridge via `mcp_http_client.py`. Only the server name (`my-host`) and description change per project.

Then start Claude Code with the project folder so it picks up `.claude.json`:
```powershell
powershell -ExecutionPolicy Bypass -File scripts/windows/claude.ps1 -Project C:\path\to\your\project -Prompt "list files with my_tool"
```

Claude Code will now see `my_tool` as an available tool and can call it. The flow:

1. Claude Code sends `tools/call` with `{"name": "my_tool", "arguments": {"path": "/Users/you/project"}}` on stdin.
2. `mcp_http_client.py` POSTs it to `http://mcp-bridge:8765/mcp`.
3. The bridge forwards it to the host agent on your Windows host.
4. The host agent validates `path` against the regex, builds `powershell -NoProfile -Command Get-Item -Path /Users/you/project`, runs it, and returns stdout/exit_code.
5. The response travels back through the bridge, HTTP client, and stdout to Claude Code.

### Safety rules for new entries

- **Never** put raw caller input in `args` outside a `{name}` template slot. The template is fixed; only validated values fill the slots.
- **Always** write a restrictive `pattern`. Prefer whitelisting characters/paths over blacklisting bad ones.
- **Prefer read-only** executables and arguments. Avoid writable flags (`-w`, `--delete`, `>`, `|`, etc.) unless you truly need them.
- Keep `timeout` short.
- Treat `allowlist.json` like a security file — review it before committing.

## Debugging

| Symptom | Likely cause | Check |
|---------|--------------|-------|
| Bridge not ready (HTTP 000) | Host agent not running, or bridge can't reach host gateway | Start `host_agent.py`; confirm it listens on port 8765; confirm `host.docker.internal` resolves inside the container |
| `echo_back` missing from `tools/list` | Allowlist doesn't define it, or agent restarted with a different config | Check `allowlist.json` has `echo_back`; restart agent |
| `claude mcp list` shows nothing | Folder trust blocks `.claude.json` (Claude Code requires trust for project config) | Run Claude Code once interactively in the folder and approve the project settings, or pass `-TrustProjectConfig` |
| Command rejected with "parameter rejected by policy" | Your value didn't match the entry's regex pattern | Tighten your input or loosen the pattern in `allowlist.json` |
| Command not found | `exe` isn't on the host's PATH | Use an absolute path in `exe` |

## Files summary

- `scripts/host-agent/host_agent.py` — host-side MCP-over-HTTP server (start this yourself)
- `scripts/host-agent/allowlist.json` — the only commands Claude Code may run (edit to add your own)
- `scripts/host-agent/README.md` — host-agent setup details
- `scripts/windows/test-mcp.ps1` / `scripts/mac/test-mcp.sh` — end-to-end test (Phase 1 no-LLM, Phase 2 live Claude Code)
- `docker/claude/mcp_bridge.py` — TCP proxy inside the container (built into the image)
- `docker/claude/mcp_http_client.py` — MCP stdio→HTTP client inside the container (built into the image)
- `scripts/windows/claude.ps1` — starts the bridge and wires `.claude.json` when present
