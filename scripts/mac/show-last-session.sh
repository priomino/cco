#!/usr/bin/env bash
# show-last-session.sh - summarize Claude Code's session transcript(s) from the cco_claude_home volume.
# Usage: bash scripts/mac/show-last-session.sh [--sessions 1] [--max-lines 80]
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"

sessions=1
max_lines=80
while [[ $# -gt 0 ]]; do
  case "$1" in
    --sessions) sessions="$2"; shift 2 ;;
    --max-lines) max_lines="$2"; shift 2 ;;
    *) echo "Unknown option: $1"; exit 3 ;;
  esac
done

declare -A cfg=()
if [[ -f "$CCO_ENV_FILE" ]]; then
  while IFS= read -r line; do
    if [[ "$line" =~ ^[[:space:]]*([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*=[[:space:]]*([^#[:space:]].*) ]]; then
      cfg["${BASH_REMATCH[1]}"]="${BASH_REMATCH[2]}"
    fi
  done < "$CCO_ENV_FILE"
fi
img="${cfg[CCO_CLAUDE_IMAGE]:-cco-claude}"

if ! docker version --format 'server={{.Server.Version}}' >/dev/null 2>&1; then echo 'Docker is not answering.'; exit 2; fi

py=$(cat "$CCO_ROOT/tests/transcript/summarize.py" | tr -d '\r')
docker run --rm -i --mount "type=volume,source=cco_claude_home,target=/cfg,readonly" "${img}:cli" python3 - "$sessions" "$max_lines" <<< "$py"
exit $?
