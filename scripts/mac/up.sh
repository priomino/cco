#!/usr/bin/env bash
# up.sh - start the engine (if needed), wait until the model is loaded and healthy.
# Usage: bash scripts/mac/up.sh
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"

section 'Engine'
echo "Host memory: $(mem)"

if ! docker version --format 'server={{.Server.Version}}' >/dev/null 2>&1; then
  echo 'Docker is not answering. Start Docker Desktop and try again.'
  exit 2
fi
echo "Docker engine: $(docker version --format 'server={{.Server.Version}}' 2>/dev/null)"

if ! ensure_cco_engine 300; then
  exit 1
fi

sw=$(date +%s)
h=''
while (( $(date +%s) - sw < 180 )); do
  h=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$CCO_CONTAINER" 2>/dev/null)
  if [[ "$h" == "healthy" ]]; then
    echo 'Engine health: healthy. Stop it with down.sh when you are done.'
    exit 0
  fi
  echo "[$(($(date +%s) - sw))s] engine health: $h"
  sleep 10
done
echo "WARNING: the model is loaded but the health check says '$h'. The engine is usable; the health check needs attention."
exit 4
