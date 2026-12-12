#!/usr/bin/env bash
# test-claude-entry.sh - Step 19: run claude.sh non-interactively on a demo folder and verify the result.
# Usage: bash scripts/mac/test-claude-entry.sh [--keep]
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

demo="$(cd "$CCO_ROOT/.." && pwd)/cco-demo-project"
result='NOT RUN'
function Finish() {
  local code="$1"
  if [[ $keep -eq 0 ]]; then rm -rf "$demo" 2>/dev/null; fi
  echo ''
  echo "RESULT: ENTRY_TEST=$result EXIT=$code"
  echo '=== TEST-CLAUDE-ENTRY COMPLETE ==='
  exit $code
}

echo '=== Demo project ==='
if [[ -d "$demo" ]]; then rm -rf "$demo"; fi
mkdir -p "$demo"
printf '{"name":"demo2","version":"2.0.1"}\n' > "$demo/package.json"
printf 'foo is here. foo again.\n' > "$demo/notes.txt"
echo "Created $demo"

echo ''
echo '=== claude.sh -Prompt (up to 40 minutes) ==='
prompt='Read package.json and tell me the version number. Then in notes.txt replace every word foo with bar, and finally show me notes.txt.'
out=$(bash "$SCRIPT_DIR/claude.sh" "$demo" --prompt "$prompt" --stop-engine-on-exit 2>&1)
rc=$?
echo "$out"
echo ''
echo '=== Verification ==='
notes=''
if [[ -f "$demo/notes.txt" ]]; then notes=$(cat "$demo/notes.txt"); fi
echo "notes.txt: $notes"
edit_ok=0; version_ok=0
if echo "$notes" | grep -q 'bar' && ! echo "$notes" | grep -q 'foo'; then edit_ok=1; fi
if echo "$out" | grep -q '2\.0\.1'; then version_ok=1; fi
echo "claude.sh exit code: $rc; edit visible: $edit_ok; version reported: $version_ok"
if [[ $rc -eq 0 && $edit_ok -eq 1 && $version_ok -eq 1 ]]; then result='PASS'; Finish 0; else result='FAIL'; Finish 1; fi
