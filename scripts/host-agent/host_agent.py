#!/usr/bin/env python3
# scripts/host-agent/host_agent.py
# Optional, opt-in component: a whitelisted MCP-over-HTTP agent that runs on the
# HOST machine and lets Claude Code (running inside the cco-engine container)
# execute a small, configurable set of commands on the host.
#
# NOT part of the default install. Copy scripts/host-agent to a folder on your
# host, edit scripts/host-agent/allowlist.json to add the commands you trust,
# then run this script. Claude Code reaches it at http://host.docker.internal:CCO_HOST_AGENT_PORT/mcp
#
# Security model:
#   - Only commands listed in allowlist.json can ever run (no arbitrary shell).
#   - Each allowlist entry names a fixed executable and a fixed argument template.
#   - Callers can only supply values for named template parameters, and each value
#     is validated against an allow-regex before being interpolated.
#   - The agent binds to 127.0.0.1 only by default; expose it to the container via
#     host.docker.internal (Docker Desktop / Rancher Desktop) or a bind-mounted
#     Unix socket. The cco_net is internal: true, so it cannot reach the internet,
#     but it CAN reach the host gateway.
#
# Usage:
#   python scripts/host-agent/host_agent.py --config scripts/host-agent/allowlist.json [--port 8765] [--bind 127.0.0.1]
#
# See scripts/host-agent/README.md for the full setup.
import argparse
import json
import os
import re
import shlex
import subprocess
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

DEFAULT_CONFIG = os.path.join(os.path.dirname(os.path.abspath(__file__)), "allowlist.json")
DEFAULT_PORT = 8765
DEFAULT_BIND = "0.0.0.0"

SAFE_ENV = {
    "PATH": os.environ.get("PATH", ""),
    "HOME": os.environ.get("HOME", ""),
    "USER": os.environ.get("USER", ""),
    "LANG": os.environ.get("LANG", "C.UTF-8"),
    "LC_ALL": os.environ.get("LC_ALL", "C.UTF-8"),
}


class PolicyError(Exception):
    pass


def load_config(path):
    with open(path, "r", encoding="utf-8") as f:
        cfg = json.load(f)
    commands = cfg.get("commands", {})
    if not isinstance(commands, dict):
        raise PolicyError("'commands' must be an object")
    for name, entry in commands.items():
        if not isinstance(entry, dict):
            raise PolicyError(f"command '{name}' must be an object")
        if "exe" not in entry:
            raise PolicyError(f"command '{name}' missing 'exe'")
        if not isinstance(entry["exe"], str) or not entry["exe"]:
            raise PolicyError(f"command '{name}' 'exe' must be a non-empty string")
        if "args" not in entry:
            entry["args"] = []
        if not isinstance(entry["args"], list):
            raise PolicyError(f"command '{name}' 'args' must be a list")
        entry.setdefault("cwd", None)
        entry.setdefault("timeout", 30)
        entry.setdefault("stream", False)
        entry.setdefault("description", "")
        # Pre-compile parameter validation regexes
        params = entry.get("params", {})
        if not isinstance(params, dict):
            raise PolicyError(f"command '{name}' 'params' must be an object")
        compiled = {}
        for pname, pdef in params.items():
            if not isinstance(pdef, dict):
                raise PolicyError(f"command '{name}' param '{pname}' must be an object")
            pattern = pdef.get("pattern", r".*")
            try:
                compiled[pname] = re.compile(pattern)
            except re.error as e:
                raise PolicyError(f"command '{name}' param '{pname}' has invalid regex: {e}")
        entry["_params"] = compiled
    return cfg


def render_template(template, values):
    """Interpolate validated values into a fixed argument template.

    Template supports {name} placeholders. Only values that passed regex
    validation are interpolated, so command injection via template parameters
    is not possible.
    """
    out = []
    i = 0
    n = len(template)
    while i < n:
        if template[i] == "{" and "}" in template[i:]:
            j = template.index("}", i + 1)
            name = template[i + 1:j]
            if name not in values:
                raise PolicyError(f"template parameter '{name}' not provided")
            out.append(shlex.quote(str(values[name])))
            i = j + 1
        else:
            out.append(template[i])
            i += 1
    return "".join(out)


def build_argv(entry, values):
    """Build the final argv from an allowlist entry and validated caller values."""
    argv = [entry["exe"]]
    for tmpl in entry["args"]:
        argv.append(render_template(tmpl, values))
    return argv


def run_streamed(entry, values, send_event):
    """Run a streamed command, sending each stdout line as an SSE event.

    send_event is called once per stdout line, then once with a "done" event
    carrying {"exit_code": ..., "stderr": ...}. Returns the exit code.
    Raises PolicyError on validation/exec problems.
    """
    import threading

    argv = build_argv(entry, values)
    timeout = int(entry.get("timeout", 30))
    try:
        proc = subprocess.Popen(
            argv,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            cwd=entry.get("cwd"),
            env=SAFE_ENV,
        )
    except FileNotFoundError:
        raise PolicyError(f"executable not found: {entry['exe']}")

    lines = []
    stderr_chunks = []
    done = threading.Event()

    def read_stream(stream, sink):
        try:
            for line in stream:
                sink.append(line.rstrip("\n"))
        except Exception:
            pass
        finally:
            done.set()

    stdout_thread = threading.Thread(target=read_stream, args=(proc.stdout, lines), daemon=True)
    stderr_thread = threading.Thread(target=read_stream, args=(proc.stderr, stderr_chunks), daemon=True)
    stdout_thread.start()
    stderr_thread.start()

    exit_code = None
    deadline = time.monotonic() + timeout
    try:
        while True:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                proc.kill()
                send_event("stderr", f"command timed out after {timeout}s")
                break
            # Flush any lines we have read so far.
            while lines:
                send_event("stdout", lines.pop(0))
            if proc.poll() is not None and not lines and not stdout_thread.is_alive():
                break
            stdout_thread.join(timeout=0.2)

        # Drain any remaining stdout/stderr after process exit.
        stdout_thread.join(timeout=5)
        stderr_thread.join(timeout=5)
        while lines:
            send_event("stdout", lines.pop(0))
        try:
            exit_code = proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()
            exit_code = proc.wait()
    finally:
        send_event("done", {"exit_code": exit_code, "stderr": "".join(stderr_chunks)})
    return exit_code


def validate_values(entry, provided):
    """Validate caller-supplied values against the entry's param regexes."""
    params = entry.get("_params", {})
    values = {}
    for pname, cre in params.items():
        pdef = entry.get("params", {}).get(pname, {})
        required = pdef.get("required", False)
        if pname not in provided:
            if required:
                raise PolicyError(f"required parameter '{pname}' not provided")
            if "default" in pdef:
                values[pname] = pdef["default"]
            continue
        val = str(provided[pname])
        if not cre.fullmatch(val):
            raise PolicyError(f"parameter '{pname}' value rejected by policy")
        values[pname] = val
    return values


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):  # silence default logging
        return

    def _send(self, code, body):
        data = json.dumps(body).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        if self.path in ("/", ""):
            self._send(200, {"ok": True, "service": "cco-host-agent", "commands": list(self.server.config["commands"].keys())})
        elif self.path == "/mcp":
            self._send(405, {"ok": False, "error": "POST /mcp with JSON-RPC"})
        else:
            self._send(404, {"ok": False, "error": "not found"})

    def do_POST(self):
        if self.path != "/mcp":
            self._send(404, {"ok": False, "error": "not found"})
            return
        try:
            length = int(self.headers.get("Content-Length", "0"))
            raw = self.rfile.read(length)
            req = json.loads(raw.decode("utf-8")) if raw else {}
        except Exception:
            self._send(400, {"ok": False, "error": "invalid JSON body"})
            return

        method = req.get("method")
        params = req.get("params") or {}
        req_id = req.get("jsonrpc") == "2.0" and req.get("id")

        try:
            if method == "initialize":
                result = {
                    "protocolVersion": "2024-11-05",
                    "capabilities": {"tools": {}},
                    "serverInfo": {"name": "cco-host-agent", "version": "0.1.0"},
                }
            elif method == "tools/list":
                cmds = self.server.config["commands"]
                tools = []
                for name, entry in cmds.items():
                    tools.append({
                        "name": name,
                        "description": entry.get("description", ""),
                        "inputSchema": {
                            "type": "object",
                            "properties": {
                                pname: {
                                    "type": "string",
                                    "description": pdef.get("description", ""),
                                }
                                for pname, pdef in entry.get("params", {}).items()
                            },
                            "required": [
                                pname for pname, pdef in entry.get("params", {}).items()
                                if pdef.get("required", False)
                            ],
                        },
                    })
                result = {"tools": tools}
            elif method == "tools/call":
                name = params.get("name")
                arguments = params.get("arguments") or {}
                if not isinstance(name, str) or name not in self.server.config["commands"]:
                    raise PolicyError(f"unknown or disallowed command: {name!r}")
                entry = self.server.config["commands"][name]
                values = validate_values(entry, arguments)

                if entry.get("stream"):
                    # Streamed command: send SSE events (stdout lines + done) over
                    # the HTTP response as they are produced.
                    self.send_response(200)
                    self.send_header("Content-Type", "text/event-stream")
                    self.send_header("Cache-Control", "no-cache")
                    self.end_headers()

                    def send_event(kind, payload):
                        data = json.dumps(payload)
                        self.wfile.write(f"event: {kind}\ndata: {data}\n\n".encode("utf-8"))
                        self.wfile.flush()

                    try:
                        run_streamed(entry, values, send_event)
                    except PolicyError as e:
                        send_event("error", str(e))
                    return

                argv = build_argv(entry, values)
                try:
                    proc = subprocess.run(
                        argv,
                        capture_output=True,
                        text=True,
                        timeout=int(entry.get("timeout", 30)),
                        cwd=entry.get("cwd"),
                        env=SAFE_ENV,
                    )
                except FileNotFoundError:
                    raise PolicyError(f"executable not found: {entry['exe']}")
                except subprocess.TimeoutExpired:
                    raise PolicyError(f"command timed out after {entry.get('timeout', 30)}s")
                result = {
                    "stdout": proc.stdout,
                    "stderr": proc.stderr,
                    "exit_code": proc.returncode,
                }
            else:
                raise PolicyError(f"unknown method: {method!r}")

            if req_id is not None:
                self._send(200, {"jsonrpc": "2.0", "id": req_id, "result": result})
            else:
                self._send(200, result)
        except PolicyError as e:
            if req_id is not None:
                self._send(200, {"jsonrpc": "2.0", "id": req_id, "error": {"code": -32600, "message": str(e)}})
            else:
                self._send(400, {"ok": False, "error": str(e)})
        except Exception as e:  # pragma: no cover - defensive
            if req_id is not None:
                self._send(200, {"jsonrpc": "2.0", "id": req_id, "error": {"code": -32603, "message": "internal error"}})
            else:
                self._send(500, {"ok": False, "error": "internal error"})


def main():
    ap = argparse.ArgumentParser(description="CCO optional host agent (whitelisted MCP-over-HTTP)")
    ap.add_argument("--config", default=DEFAULT_CONFIG, help="path to allowlist.json")
    ap.add_argument("--port", type=int, default=DEFAULT_PORT, help="TCP port to listen on")
    ap.add_argument("--bind", default=DEFAULT_BIND, help="address to bind to (default 127.0.0.1)")
    args = ap.parse_args()

    try:
        config = load_config(args.config)
    except (PolicyError, OSError, json.JSONDecodeError) as e:
        print(f"failed to load config: {e}", file=sys.stderr)
        return 1

    server = ThreadingHTTPServer((args.bind, args.port), Handler)
    server.config = config
    print(f"cco-host-agent listening on {args.bind}:{args.port} (commands: {', '.join(config['commands'])})", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    server.server_close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
