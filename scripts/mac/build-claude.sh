#!/usr/bin/env bash
# build-claude.sh - build the Claude Code image (official native installer, tracks latest by default).
# Usage: bash scripts/mac/build-claude.sh [--upgrade]
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"
source "$SCRIPT_DIR/versions.sh"

upgrade=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --upgrade) upgrade=1; shift ;;
    *) echo "Unknown option: $1"; exit 3 ;;
  esac
done

env_file="$CCO_ROOT/config/.env"
declare -A cfg=()
if [[ -f "$env_file" ]]; then
  while IFS= read -r line; do
    if [[ "$line" =~ ^[[:space:]]*([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*=[[:space:]]*([^#[:space:]].*) ]]; then
      cfg["${BASH_REMATCH[1]}"]="${BASH_REMATCH[2]}"
    fi
  done < "$env_file"
fi
img="${cfg[CCO_CLAUDE_IMAGE]:-cco-claude}"
ver="${cfg[CCO_CLAUDE_VERSION]:-latest}"
tag="${img}:cli"
echo "Building $tag (Claude Code version requested: $ver)"
if [[ "$ver" == 'latest' ]]; then
  if [[ "$upgrade" -eq 1 ]]; then echo 'Tracking latest (--upgrade: rebuilding without cache)'
  else echo 'Tracking latest (cached layers reused; use --upgrade to pick up newer releases)'; fi
fi

if ! docker version --format 'server={{.Server.Version}}' >/dev/null 2>&1; then echo "BUILD FAILED: docker daemon not answering"; exit 2; fi
free_gb=$(df -g "$CCO_ROOT" 2>/dev/null | awk 'NR==2{print $4}')
echo "Disk free: ${free_gb:-?} GiB (about 3 GiB needed). Host memory: $(mem)"
if [[ -n "$free_gb" && "$free_gb" -lt 3 ]]; then echo "BUILD FAILED: less than 3 GiB free on disk"; exit 4; fi

ctx="$CCO_ROOT/docker/claude"
log_base="$ctx/build"
parts=(build --progress=plain)
if [[ "$upgrade" -eq 1 ]]; then parts+=(--no-cache --pull); fi
parts+=(-f "$ctx/Dockerfile" -t "$tag" --label com.claude-code-offline.project=cco --build-arg "CLAUDE_VERSION=$ver" "$ctx")

mkdir -p "$ctx"
docker build "${parts[@]}" > "$log_base.out" 2> "$log_base.err"
code=$?
cat "$log_base.out" "$log_base.err" > "$log_base.log" 2>/dev/null || true
rm -f "$log_base.out" "$log_base.err"
echo "Full build log: $log_base.log"
if [[ $code -ne 0 ]]; then
  echo "BUILD FAILED: docker build exit code $code"
  tail -40 "$log_base.log"
  if grep -q 'No space left' "$log_base.log" 2>/dev/null; then echo 'HINT: out of disk space in the Docker VM or on disk.'; fi
  if grep -qE 'curl: \([0-9]+\)' "$log_base.log" 2>/dev/null; then echo 'HINT: a download failed (network, DNS or the installer URL).'; fi
  exit 1
fi

vf=$(docker run --rm "$tag" cat /home/cco/.cco-versions 2>/dev/null)
echo '--- recorded in image (/home/cco/.cco-versions) ---'
echo "$vf"
resolved='unknown'
if [[ "$vf" =~ claude=\D*([0-9]+\.[0-9]+\.[0-9]+) ]]; then resolved="${BASH_REMATCH[1]}"; fi
if [[ "$resolved" != 'unknown' ]]; then
  docker tag "$tag" "${img}:${resolved}" >/dev/null 2>&1
  echo "Snapshot tag: ${img}:${resolved}"
fi
size=$(docker image inspect --format '{{.Size}}' "$tag" 2>/dev/null | tr -d '\n')
size_gb='unknown'
if [[ "$size" =~ ^[0-9]+$ ]]; then size_gb=$(awk -v s="$size" 'BEGIN{printf "%.2f", s/1024/1024/1024}'); fi
echo "BUILD OK image=$tag claude=$resolved size_gb=$size_gb"
exit 0
