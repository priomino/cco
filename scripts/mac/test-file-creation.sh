#!/usr/bin/env bash
# test-file-creation.sh - Step 22: can Claude Code create new files in each mode? Real engine, bind-mounted folders.
# Usage: bash scripts/mac/test-file-creation.sh [--keep] [--modes bare,lean]
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"

keep=0
modes='bare,lean'
while [[ $# -gt 0 ]]; do
  case "$1" in
    --keep) keep=1; shift ;;
    --modes) modes="$2"; shift 2 ;;
    *) echo "Unknown option: $1"; exit 3 ;;
  esac
done

base="$(cd "$CCO_ROOT/.." && pwd)"
prompt='Create a file named hello.py that prints hello world. Then create a file named todo.md with three bullet points about learning Python.'
declare -A results=()

bash "$SCRIPT_DIR/up.sh" >/dev/null
up_rc=$?
if [[ $up_rc -ne 0 && $up_rc -ne 4 ]]; then echo 'The engine did not start; see above.'; exit 1; fi

IFS=',' read -ra mode_list <<< "$modes"
for mode in "${mode_list[@]}"; do
  mode="${mode// /}"
  [[ -z "$mode" ]] && continue
  dir="$base/cco-filetest-$mode"
  if [[ -d "$dir" ]]; then rm -rf "$dir"; fi
  mkdir -p "$dir"
  echo ""
  echo "=== Mode $mode (up to 40 minutes) ==="
  sw_start=$(date +%s)
  out=$(bash "$SCRIPT_DIR/claude.sh" "$dir" --mode "$mode" --prompt "$prompt" --keep-engine 2>&1)
  secs=$(( $(date +%s) - sw_start ))
  echo "$out"
  hello="$dir/hello.py"; todo="$dir/todo.md"
  hello_ok=0; bullets=0; todo_ok=0
  if [[ -f "$hello" ]] && grep -q 'print' "$hello"; then hello_ok=1; fi
  if [[ -f "$todo" ]]; then bullets=$(grep -cE '^\s*[-*]\s+\S' "$todo" 2>/dev/null || echo 0); fi
  if [[ $bullets -ge 3 ]]; then todo_ok=1; fi
  echo "Files: hello.py exists=$([ -f "$hello" ] && echo yes || echo no) contains print=$hello_ok; todo.md exists=$([ -f "$todo" ] && echo yes || echo no) bullet lines=$bullets"
  if [[ $hello_ok -eq 1 && $todo_ok -eq 1 ]]; then results[$mode]="PASS(${secs}s)"; else results[$mode]="FAIL(${secs}s)"; fi
  echo "Mode ${mode}: ${results[$mode]}"
  echo '--- llama-server prompt timings so far (last 6) ---'
  docker exec "$CCO_CONTAINER" sh -c "grep -hE 'prompt eval time' /home/cco/.unsloth/studio/logs/llama-server/*.log | cut -c1-190 | tail -6" 2>/dev/null || true
done

any_pass=0
for v in "${results[@]:-}"; do if [[ "$v" == PASS* ]]; then any_pass=1; fi; done
if [[ $keep -eq 0 ]]; then
  for mode in "${mode_list[@]}"; do
    mode="${mode// /}"
    rm -rf "$base/cco-filetest-$mode" 2>/dev/null
  done
fi
echo ''
if [[ $any_pass -eq 1 ]]; then echo "RESULT: FILE_CREATION_OK EXIT=0"; exit 0; else echo "RESULT: FILE_CREATION_FAILED EXIT=1"; exit 1; fi
