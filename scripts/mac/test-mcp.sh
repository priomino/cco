# test-mcp.sh - Non-interactive end-to-end test: Claude Code inside the container
# calls a whitelisted host command through the CCO host agent (MCP over HTTP).
#
# Two-phase design:
#   Phase 1 (fast, no LLM): verify the MCP chain end-to-end without the model.
#       - Bridge readiness poll (any TCP response on :8765 = bridge is listening)
#       - Bridge -> host agent tools/list: echo_back tool present with inputSchema
#       - claude mcp list inside container: cco-host shows connected
#   Phase 2 (slow, LLM): Claude Code calls echo_back and returns mcp-echo-ok
#
# Usage: bash scripts/mac/test-mcp.sh [--keep] [--skip-llm]
# Exit codes: 0 pass; 1 test failed; 2 Docker not answering; 3 agent not reachable
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"

keep=0
skip_llm=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --keep) keep=1; shift ;;
    --skip-llm) skip_llm=1; shift ;;
    *) echo "Unknown option: $1"; exit 3 ;;
  esac
done

script_result='NOT RUN'

# Resolve image name from config/.env
img="${CCO_CLAUDE_IMAGE:-cco-claude}"
if [[ -f "$CCO_ENV_FILE" ]]; then
  while IFS= read -r line; do
    if [[ "$line" =~ ^[[:space:]]*CCO_CLAUDE_IMAGE[[:space:]]*=[[:space:]]*([^#[:space:]]+) ]]; then
      img="${BASH_REMATCH[1]}"
    fi
  done < "$CCO_ENV_FILE"
fi

# MCP request payloads (stdin-fed to curl via -d @-)
INIT_PAYLOAD='{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"t","version":"0"}}}'
TOOLS_PAYLOAD='{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}'

# curl args common to all MCP calls: -i forwards stdin, --entrypoint curl avoids
# CC entrypoint swallowing 'curl'. -d @- reads the body from stdin.
MSYS_NO_PATHCONV=1
export MSYS_NO_PATHCONV

Finish() {
  local code="$1"
  bash "$SCRIPT_DIR/down.sh" >/dev/null 2>&1
  echo ""
  echo "RESULT: MCP_TEST=$script_result EXIT=$code"
  echo '=== TEST-MCP COMPLETE ==='
  exit $code
}

echo '=== Host agent ==='

agent_port=8765
agent_url="http://127.0.0.1:$agent_port/mcp"

already_up=0
if printf '%s' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}' | curl -fsS --max-time 5 -X POST "$agent_url" \
  -H 'Content-Type: application/json' \
  -H 'Accept: application/json, text/event-stream' \
  -d @- >/dev/null 2>&1; then
  already_up=1
fi

agent_pid=''
if [[ $already_up -eq 0 ]]; then
  echo 'Starting host agent on port 8765...'
  python "$SCRIPT_DIR/host_agent.py" --port 8765 --bind 0.0.0.0 &
  agent_pid=$!
  sleep 3
  if printf '%s' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}' | curl -fsS --max-time 10 -X POST "$agent_url" \
    -H 'Content-Type: application/json' \
    -H 'Accept: application/json, text/event-stream' \
    -d @- >/dev/null 2>&1; then
    already_up=1
  fi
fi
if [[ $already_up -eq 0 ]]; then
  echo 'Host agent is not answering on port 8765. Start it and run again.'
  script_result='AGENT_DOWN'; Finish 3
fi
echo 'Host agent is answering.'

echo ''
echo '=== Stack ==='

if ! docker version --format 'server={{.Server.Version}}' >/dev/null 2>&1; then
  echo 'Docker is not answering.'; script_result='DOCKER_DOWN'; Finish 2
fi

if [[ ! -f "$CCO_ENV_FILE" ]]; then
  echo 'config/.env missing; run install first.'; script_result='ENV_MISSING'; Finish 3
fi

if ! ensure_cco_engine 300; then
  echo 'The engine did not start.'; script_result='ENGINE_FAILED'; Finish 1
fi

echo ''
echo '=== MCP Bridge ==='

bridge='cco-mcp-bridge'
existing=$(docker ps -aq --filter "name=^${bridge}$" 2>/dev/null)
if [[ -n "$existing" ]]; then
  echo "=== Previous bridge diagnostics ==="
  docker ps -a --filter "name=^${bridge}$"
  echo "--- bridge logs ---"
  docker logs "$bridge" 2>&1 || true
  docker rm -f "$existing" >/dev/null 2>&1
fi
if ! docker create -it --name "$bridge" --network cco_net --network cco_bridge --add-host host.docker.internal:host-gateway "${img}:cli" \
  python3 /home/cco/.local/bin/mcp_bridge.py --listen :8765 --upstream host.docker.internal:8765 >/dev/null 2>&1; then
  echo "Could not create the MCP bridge container."; exit 1
fi
if ! docker start "$bridge" >/dev/null 2>&1; then
  echo "Could not start the MCP bridge container."; exit 1
fi

# Wait for bridge readiness: any HTTP 1xx-5xx response on :8765 means the TCP proxy
# is listening. Since mcp_bridge.py is a raw TCP proxy (not an HTTP server), any
# status code proves the bridge is up; 000 means connection refused / no response.
echo 'Waiting for MCP bridge readiness...'
bridge_ready=0
for i in $(seq 1 30); do
  code=$(printf '%s' "$INIT_PAYLOAD" | MSYS_NO_PATHCONV=1 docker run --rm -i --entrypoint curl --network cco_net "${img}:cli" \
    -s -o /dev/null -w '%{http_code}' --max-time 5 -X POST http://mcp-bridge:8765/mcp \
    -H 'Content-Type: application/json' \
    -H 'Accept: application/json, text/event-stream' \
    -d @- 2>/dev/null || echo '000')
  if [[ "$code" =~ ^[1-5][0-9][0-9]$ ]]; then
    echo "Bridge responded HTTP $code (listening)."
    bridge_ready=1
    break
  fi
  sleep 2
done

if [[ $bridge_ready -eq 0 ]]; then
  echo 'MCP bridge not ready after 60 s. Diagnostics:'
  echo "=== docker ps -a ==="
  docker ps -a --filter "name=^${bridge}$"
  echo "=== bridge logs ==="
  docker logs "$bridge" 2>&1 || true
  echo "=== ss inside bridge ==="
  docker exec "$bridge" ss -tlnp 2>&1 || true
  echo "=== network inspect ==="
  docker inspect -f '{{json .NetworkSettings.Networks}}' "$bridge" 2>&1 || true
  script_result='BRIDGE_DOWN'; Finish 1
fi
echo 'MCP bridge is ready.'

echo ''
echo '=== Demo Folder ==='

demo="$(cd "$CCO_ROOT/.." && pwd)/cco-mcp-demo"
if [[ -d "$demo" ]]; then rm -rf "$demo"; fi
mkdir -p "$demo"
printf 'hello world.\n' > "$demo/notes.txt"

# Wire Claude Code to the host agent MCP server inside the container.
# Claude Code reads MCP config from .claude.json at project root (user scope, auto-approved).
cat > "$demo/.claude.json" <<'EOF'
{
  "mcpServers": {
    "cco-host": {
      "description": "CCO optional host agent: run whitelisted commands on the host PC from Claude Code inside the container.",
      "command": "python3",
      "args": ["/home/cco/.local/bin/mcp_http_client.py", "http://mcp-bridge:8765/mcp"]
    }
  }
}
EOF

echo ''
echo '=== Phase 1: MCP Infrastructure Check (no LLM) ==='

echo '--- tools/list via bridge ---'
tools_list=$(printf '%s' "$TOOLS_PAYLOAD" | MSYS_NO_PATHCONV=1 docker run --rm -i --entrypoint curl --network cco_net "${img}:cli" \
  -s --max-time 10 -X POST http://mcp-bridge:8765/mcp \
  -H 'Content-Type: application/json' \
  -H 'Accept: application/json, text/event-stream' \
  -d @- 2>/dev/null || true)
echo "tools/list response: $tools_list"
if ! echo "$tools_list" | grep -q 'echo_back'; then
  echo 'echo_back tool not found in tools/list response.'; script_result='MCP_CHAIN_FAILED'; Finish 1
fi
if ! echo "$tools_list" | grep -q 'inputSchema'; then
  echo 'echo_back missing inputSchema in tools/list response.'; script_result='MCP_CHAIN_FAILED'; Finish 1
fi
echo 'tools/list: echo_back tool present with inputSchema.'

echo '--- claude mcp list ---'
mcp_list=$(docker run --rm --network cco_net \
  --mount "type=bind,source=$demo,target=/workspace" \
  --mount "type=bind,source=$demo/.claude.json,target=/workspace/.claude.json" \
  -e ANTHROPIC_BASE_URL=http://engine:8888 \
  "${img}:cli" claude mcp list --mcp-config /workspace/.claude.json 2>&1 || true)
echo "claude mcp list output:"
echo "$mcp_list"
if ! echo "$mcp_list" | grep -q 'cco-host'; then
  echo 'cco-host not found in claude mcp list output.'; script_result='MCP_LIST_FAILED'; Finish 1
fi
if ! echo "$mcp_list" | grep -q 'connected'; then
  echo 'cco-host not connected in claude mcp list output.'; script_result='MCP_LIST_FAILED'; Finish 1
fi
echo 'claude mcp list: cco-host connected.'

echo ''
echo '=== Phase 1 PASSED: MCP infrastructure is verified ==='
if [[ $skip_llm -eq 1 ]]; then script_result='PASS'; Finish 0; fi

echo ''
echo '=== Phase 2: Claude Code LLM Round-Trip ==='

prompt='Use the echo_back tool on the cco-host MCP server with the text "mcp-echo-ok". Report back exactly what the tool returned.'
out=$(bash "$SCRIPT_DIR/claude.sh" "$demo" --mode lean --prompt "$prompt" --stop-engine-on-exit 2>&1)
rc=$?
echo "$out"

echo ''
echo '=== Verification ==='

echo_ok=0
notes_ok=0
if echo "$out" | grep -q 'mcp-echo-ok'; then echo_ok=1; fi
if [[ -f "$demo/notes.txt" ]]; then notes_ok=1; fi

"echo_back returned mcp-echo-ok: $echo_ok"
"claude.sh exit code: $rc"

if [[ $rc -eq 0 && $echo_ok -eq 1 ]]; then script_result='PASS'; Finish 0; else script_result='FAIL'; Finish 1; fi
