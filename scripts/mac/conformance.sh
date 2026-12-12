#!/usr/bin/env bash
# conformance.sh - start the engine, run the tool-calling conformance test inside the container, stop.
# Usage: bash scripts/mac/conformance.sh [--repeat 2] [--keep-running]
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"

repeat=2
keep_running=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --repeat) repeat="$2"; shift 2 ;;
    --keep-running) keep_running=1; shift ;;
    *) echo "Unknown option: $1"; exit 3 ;;
  esac
done

section 'Preconditions'
echo "Host memory: $(mem)"
if [[ ! -f "$CCO_ENV_FILE" ]]; then echo 'config/.env missing; run install.sh first.'; exit 3; fi
if ! docker version --format 'server={{.Server.Version}}' >/dev/null 2>&1; then
  echo 'Daemon not answering (see troubleshooting: docker CLI hangs).'; exit 2
fi

section 'Start the engine'
if ! start_cco_engine 300; then exit 1; fi

section 'API key'
key=$(get_cco_key)
if [[ -z "$key" ]]; then echo 'No API key found.'; exit 1; fi
echo 'key found (not shown)'

section "Conformance test, $repeat run(s) per case (up to 2400 s)"
py=$(cat "$CCO_ROOT/tests/tool-calling-conformance/conformance.py" | tr -d '\r')
stdin="import os
os.environ['KEY'] = '$key'
os.environ['REPEAT'] = '$repeat'
$py"
out=$(docker exec -i "$CCO_CONTAINER" /home/cco/.unsloth/studio/unsloth_studio/bin/python - 2400 <<< "$stdin" 2>/dev/null)
exit_code=$?
echo "exit=$exit_code"
echo "$out"
masked=$(echo "$out" | sed 's/sk-unsloth-[A-Za-z0-9_-]*/<key>/g')
echo "$masked"
if echo "$out" | grep -q 'gate=PASS'; then gate='PASS'; elif echo "$out" | grep -q 'gate=FAIL'; then gate='FAIL'; else gate='NO_RESULT'; fi

section 'Engine log lines mentioning tools (last 25)'
lg=$(docker logs --tail 800 "$CCO_CONTAINER" 2>/dev/null | sed 's/sk-unsloth-[A-Za-z0-9_-]*/<key>/g')
echo "$lg" | grep -Ei 'tool|heal|nudg' | tail -25 | cut -c1-220

echo "Host memory: $(mem)"
if [[ "$gate" == 'PASS' ]]; then exit 0; else exit 1; fi
