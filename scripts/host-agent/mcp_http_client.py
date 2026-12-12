#!/usr/bin/env python3
# mcp_http_client.py - Minimal MCP stdio-to-HTTP client for the CCO host agent.
# SOURCE OF TRUTH: docker/claude/mcp_http_client.py (copied into the container image by Dockerfile).
# This local mirror is used for host-side testing — keep it in sync with the source of truth.
# Reads MCP JSON-RPC messages from stdin (newline-delimited JSON per the MCP stdio
# spec, or Content-Length framed if that's what Claude Code sends), forwards them
# to an HTTP endpoint, and writes responses back to stdout as newline-delimited JSON.
# Works offline with Python stdlib only. Logs to stderr only; stdout carries MCP
# responses exclusively.
import json
import sys
import urllib.request
import urllib.error


def read_stdio_message(stdin):
    """Read one MCP message from stdin.

    Supports both newline-delimited JSON (MCP stdio spec: one JSON object per line)
    and Content-Length framing (LSP-style). Returns (message_dict, None) or
    (None, error_string).
    """
    # Skip blank lines until we hit a real line.
    while True:
        line = stdin.readline()
        if not line:
            return None, "eof"
        line = line.strip()
        if line:
            break

    # Content-Length framing: first line is a header like "Content-Length: 52".
    if line.lower().startswith(b"content-length:"):
        headers = {}
        while True:
            k, v = line.split(b":", 1)
            headers[k.strip().decode("utf-8").lower()] = v.strip().decode("utf-8")
            line = stdin.readline()
            if not line:
                return None, "eof"
            line = line.strip()
            if not line:
                break  # end of headers
        length = int(headers.get("content-length", "0"))
        body = stdin.read(length)
        if not body:
            return None, "eof-body"
        try:
            return json.loads(body.decode("utf-8")), None
        except json.JSONDecodeError:
            return None, "invalid-json"

    # Newline-delimited JSON: the first line IS the message.
    try:
        return json.loads(line), None
    except json.JSONDecodeError:
        return None, "invalid-json"


def write_stdio_message(stdout, msg):
    """Write one message as newline-delimited JSON to stdout."""
    data = json.dumps(msg).encode("utf-8") + b"\n"
    out = getattr(stdout, "buffer", stdout)
    out.write(data)
    out.flush()


def main():
    if len(sys.argv) < 2:
        sys.stderr.write("Usage: mcp_http_client.py <url>\n")
        sys.exit(2)

    url = sys.argv[1]
    stdin = sys.stdin.buffer
    stdout = sys.stdout

    while True:
        msg, err = read_stdio_message(stdin)
        if err == "eof" or err == "eof-body":
            break
        if err:
            sys.stderr.write(f"mcp_http_client: {err}\n")
            continue

        method = msg.get("method")
        params = msg.get("params")
        req_id = msg.get("id")

        body = {"jsonrpc": "2.0", "method": method}
        if params is not None:
            body["params"] = params
        if req_id is not None:
            body["id"] = req_id

        data = json.dumps(body).encode("utf-8")
        req = urllib.request.Request(
            url, data=data,
            headers={"Content-Type": "application/json"},
        )

        try:
            with urllib.request.urlopen(req, timeout=30) as resp:
                response = json.loads(resp.read().decode("utf-8"))
        except Exception as exc:
            sys.stderr.write(f"mcp_http_client: upstream error: {exc}\n")
            response = {
                "jsonrpc": "2.0",
                "id": req_id,
                "error": {"code": -32603, "message": str(exc)},
            }

        # Notifications (no id) must produce no response per MCP spec.
        if req_id is not None:
            write_stdio_message(stdout, response)


if __name__ == "__main__":
    main()
