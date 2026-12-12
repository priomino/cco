#!/usr/bin/env bash
# down.sh - stop the engine and remove its container and network (volumes and the model are kept).
# Usage: bash scripts/mac/down.sh
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"

section 'Stopping'
if ! docker version --format 'server={{.Server.Version}}' >/dev/null 2>&1; then
  echo 'Docker is not answering; nothing to stop.'
  exit 2
fi
stop_cco_engine
echo 'Done.'
exit 0
