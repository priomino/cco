#!/usr/bin/env bash
# build-engine.sh - build the engine image (Unsloth, GGUF-only).
# Usage: bash scripts/mac/build-engine.sh [--profile cpu|igpu] [--upgrade] [--show-installer-sha]
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"
source "$SCRIPT_DIR/versions.sh"

profile=''
upgrade=0
show_sha=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --profile) profile="$2"; shift 2 ;;
    --upgrade) upgrade=1; shift ;;
    --show-installer-sha) show_sha=1; shift ;;
    *) echo "Unknown option: $1"; exit 3 ;;
  esac
done

if [[ "$show_sha" -eq 1 ]]; then
  tmp="$(mktemp)"
  curl -fsSL --max-time 60 -o "$tmp" 'https://unsloth.ai/install.sh' || { echo 'Could not fetch installer.'; rm -f "$tmp"; exit 1; }
  echo "Installer SHA-256: $(shasum -a 256 "$tmp" | awk '{print $1}')"
  echo 'Optional: set CCO_UNSLOTH_INSTALLER_SHA256 in config/.env to this value to make builds fail if the installer changes.'
  rm -f "$tmp"
  exit 0
fi

env_file="$CCO_ROOT/config/.env"
if [[ ! -f "$env_file" ]]; then
  cp "$CCO_ROOT/config/.env.example" "$env_file"
  echo "Created config/.env from .env.example"
fi
declare -A cfg=()
if [[ -f "$env_file" ]]; then
  while IFS= read -r line; do
    if [[ "$line" =~ ^[[:space:]]*([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*=[[:space:]]*([^#[:space:]].*) ]]; then
      cfg["${BASH_REMATCH[1]}"]="${BASH_REMATCH[2]}"
    fi
  done < "$env_file"
fi
for k in CCO_ENGINE_PYTHON CCO_ENGINE_IMAGE CCO_ENGINE_PROFILE; do
  if [[ -z "${cfg[$k]:-}" ]]; then echo "BUILD FAILED: missing in config/.env: $k (see config/.env.example)"; exit 1; fi
done
ver="${cfg[CCO_UNSLOTH_VERSION]:-latest}"
sha="${cfg[CCO_UNSLOTH_INSTALLER_SHA256]:-}"
if [[ -z "$profile" ]]; then profile="${cfg[CCO_ENGINE_PROFILE]}"; fi
if [[ "$profile" != 'cpu' && "$profile" != 'igpu' ]]; then echo "BUILD FAILED: CCO_ENGINE_PROFILE must be cpu or igpu"; exit 1 fi
variant='cpu'
if [[ "$profile" == 'igpu' ]]; then variant='vulkan'; fi
tag="${cfg[CCO_ENGINE_IMAGE]}:$variant"

echo "Building $tag (profile=$profile, llama.cpp backend=$variant)"
if [[ "$ver" == 'latest' ]]; then
  if [[ "$upgrade" -eq 1 ]]; then echo 'Unsloth: tracking latest (--upgrade: rebuilding without cache)'
  else echo 'Unsloth: tracking latest (cached layers reused; use --upgrade to pick up newer releases)'; fi
else echo "Unsloth: version requested = $ver"; fi
if [[ -n "$sha" ]]; then echo 'Installer hash check: on'; else echo 'Installer hash check: off'; fi

if ! docker version --format 'server={{.Server.Version}}' >/dev/null 2>&1; then echo "BUILD FAILED: docker daemon not answering"; exit 2; fi
echo 'Daemon OK.'

ctx="$CCO_ROOT/docker/engine"
log_base="$ctx/build-$variant"
parts=(build --progress=plain)
if [[ "$upgrade" -eq 1 ]]; then parts+=(--no-cache --pull); fi
parts+=(-f "$ctx/Dockerfile" -t "$tag" --label com.claude-code-offline.project=cco \
  --build-arg "UNSLOTH_VERSION=$ver" --build-arg "UNSLOTH_INSTALLER_SHA256=$sha" \
  --build-arg "ENGINE_PYTHON=${cfg[CCO_ENGINE_PYTHON]}" --build-arg "LLAMA_BACKEND=$variant" "$ctx")

mkdir -p "$ctx"
docker build "${parts[@]}" > "$log_base.out" 2> "$log_base.err"
code=$?
cat "$log_base.out" "$log_base.err" > "$log_base.log" 2>/dev/null || true
rm -f "$log_base.out" "$log_base.err"
echo "Full build log: $log_base.log"
if [[ $code -ne 0 ]]; then
  echo "BUILD FAILED: docker build exit code $code"
  tail -40 "$log_base.log"
  if grep -q 'did NOT match' "$log_base.log" 2>/dev/null; then
    echo 'HINT: the installer no longer matches CCO_UNSLOTH_INSTALLER_SHA256. Run build-engine.sh --show-installer-sha.'
  fi
  if grep -q 'No space left' "$log_base.log" 2>/dev/null; then echo 'HINT: out of disk space in the Docker VM or on disk.'; fi
  exit 1
fi

vf=$(docker run --rm "$tag" cat /home/cco/.cco-versions 2>/dev/null)
resolved='unknown'
if [[ "$vf" =~ unsloth-([0-9][0-9A-Za-z._+-]*?)\.dist-info ]]; then resolved="${BASH_REMATCH[1]}"; fi
echo '--- recorded in image (/home/cco/.cco-versions) ---'
echo "$vf"
if [[ "$resolved" != 'unknown' ]]; then
  snap="${cfg[CCO_ENGINE_IMAGE]}:${resolved}-${variant}"
  docker tag "$tag" "$snap" >/dev/null 2>&1
  echo "Snapshot tag: $snap"
fi
size=$(docker image inspect --format '{{.Size}}' "$tag" 2>/dev/null | tr -d '\n')
size_gb='unknown'
if [[ "$size" =~ ^[0-9]+$ ]]; then size_gb=$(awk -v s="$size" 'BEGIN{printf "%.2f", s/1024/1024/1024}'); fi
echo "BUILD OK image=$tag unsloth=$resolved size_gb=$size_gb"
exit 0
