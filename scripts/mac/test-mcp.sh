#!/usr/bin/env bash
# test-mcp.sh - Non-interactive end-to-end test: Claude Code inside the container
# calls a whitelisted host command through the CCO host agent (MCP over HTTP).
# Usage: bash scripts/mac/test-mcp.sh [--keep]
# Exit codes: 0 pass; 1 test failed; 2 Docker not answering; 3 agent not reachable
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"

keep=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --keep) keep=1; shift ;;
    *) echo "Unknown option: $1"; exit 3 ;;
  esac
done

script_result='NOT RUN'
function Finish() {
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
if curl -fsS --max-time 5 -X POST "$agent_url" \
  -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}' >/dev/null 2>&1; then
  already_up=1
fi

agent_pid=''
if [[ $already_up -eq 0 ]]; then
  echo 'Starting host agent on port 8765...'
  python "$SCRIPT_DIR/host_agent.py" --port 8765 --bind 127.0.0.1 &
  agent_pid=$!
  sleep 3
  if curl -fsS --max-time 10 -X POST "$agent_url" \
    -H 'Content-Type: application/json' \
    -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}' >/dev/null 2>&1; then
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
echo '=== Claude Code non-interactive MCP test ==='

demo="$(cd "$CCO_ROOT/.." && pwd)/cco-mcp-demo"
if [[ -d "$demo" ]]; then rm -rf "$demo"; fi
mkdir -p "$demo"
printf 'hello world.\n' > "$demo/notes.txt"

prompt='Use the echo_back tool on the cco-host MCP server with the text "mcp-echo-ok". Report back exactly what the tool returned.'
out=$(bash "$SCRIPT_DIR/claude.sh" "$demo" --mode bare --prompt "$prompt" --stop-engine-on-exit 2>&1)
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
