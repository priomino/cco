#!/usr/bin/env bash
# common.sh - shared helpers for scripts/mac. Source it: source "$(dirname "$0")/common.sh"
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CCO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
CCO_ENV_FILE="$CCO_ROOT/config/.env"
CCO_COMPOSE="$CCO_ROOT/docker/compose.yaml"
CCO_CONTAINER="cco-engine-cpu"

section() {
  echo ""
  echo "=== $1 ==="
}

# Runs docker with retries (docker client may crash on memory errors).
run_docker() {
  local argline="$1"; local sec="$2"; local stdin="${3:-}"; local tries="${4:-4}"
  local i out exit_code crashed
  for ((i=1; i<=tries; i++)); do
    out=$(docker $argline 2>&1); exit_code=$?
    crashed=$(echo "$out" | grep -q 'fatal error' && echo "$out" | grep -qE 'goroutine|runtime\.' && echo yes || echo no)
    if [[ "$crashed" != "yes" || $i -eq $tries ]]; then
      echo "$out"
      return $exit_code
    fi
    echo "  (docker client crashed with a memory error; retry $i in 5 s; $(mem))"
    sleep 5
  done
}

mem() {
  local free_ram free_commit
  free_ram=$(vm_stat | grep 'Pages free' | awk '{print $3}' | tr -d '.')
  free_ram=$((free_ram * 4096 / 1024 / 1024))
  # macOS doesn't expose "commit" like Windows; report RAM pressure instead
  echo "free RAM ${free_ram} GiB (approx)"
}

# On macOS there is no Windows-style commit limit; the engine's ~9 GiB
# loading headroom is checked implicitly by the model load. Keep the
# signature the Windows callers expect (wait_cco_commit MinGiB WaitSec)
# as a no-op so start_cco_engine is not aborted on mac.
wait_cco_commit() { return 0; }

compose() {
  local sub="$1"; local sec="$2"; local tries="${3:-3}"
  run_docker "compose --project-directory \"$CCO_ROOT\" --env-file \"$CCO_ENV_FILE\" -f \"$CCO_COMPOSE\" --profile cpu $sub" "$sec" "" "$tries"
}

stop_cco_engine() {
  # Remove leftover Claude Code containers first (keep network usable).
  local left ids id
  left=$(docker ps -aq --filter name=cco-claude- 2>/dev/null)
  if [[ -n "$left" ]]; then
    for id in $left; do
      echo "Removing leftover Claude Code container $id"
      docker rm -f "$id" 30 2>/dev/null
    done
  fi
  echo "Stopping the stack (compose down)..."
  compose down 120 3
}

# Starts the stack and waits until the model is loaded. Returns 0 or 1.
start_cco_engine() {
  local wait_sec="${1:-300}"
  ensure_cco_env >/dev/null 2>&1
  wait_cco_commit 8.0 300 || return 1
  compose down 120 3 >/dev/null
  compose up -d 180 4
  local sw_start logs st
  sw_start=$(date +%s)
  while true; do
    st=$(docker inspect -f '{{.State.Status}}' "$CCO_CONTAINER" 2>/dev/null)
    if [[ "$st" != "running" ]]; then
      echo "container state: $st"
      break
    fi
    logs=$(docker logs --tail 200 "$CCO_CONTAINER" 2>/dev/null)
    if echo "$logs" | grep -q 'Loaded GGUF model via llama-server'; then
      echo "Model loaded. Engine ready."
      return 0
    fi
    echo "[$(($(date +%s) - sw_start))s] waiting for the model to load..."
    sleep 10
    if (( $(date +%s) - sw_start > wait_sec )); then
      echo 'Model did not load. Last log lines:'
      docker logs --tail 60 "$CCO_CONTAINER" 30
      return 1
    fi
  done
}

# Returns the engine API key (string) or empty. Never prints it.
get_cco_key() {
  local fileList first c
  fileList=$(docker exec "$CCO_CONTAINER" sh -c "find /home/cco -xdev -name '.cli_api_key*' 2>/dev/null" 2>/dev/null)
  first=$(echo "$fileList" | head -1 | tr -d '[:space:]')
  if [[ -z "$first" ]]; then return 1; fi
  c=$(docker exec "$CCO_CONTAINER" cat "$first" 2>/dev/null)
  if echo "$c" | grep -qE 'sk-unsloth-[A-Za-z0-9_-]+'; then
    echo "$c" | grep -oE 'sk-unsloth-[A-Za-z0-9_-]+' | head -1
    return 0
  fi
  return 1
}

# Starts the engine only if not already running with model loaded.
ensure_cco_engine() {
  local wait_sec="${1:-300}" st sw logs
  st=$(docker inspect -f '{{.State.Status}}' "$CCO_CONTAINER" 2>/dev/null)
  if [[ "$st" == "running" ]]; then
    sw=$(date +%s)
    while true; do
      logs=$(docker logs --tail 5000 "$CCO_CONTAINER" 90 2>/dev/null)
      if echo "$logs" | grep -q 'Loaded GGUF model via llama-server'; then
        echo 'Engine is running with the model loaded.'
        return 0
      fi
      echo "[$(($(date +%s) - sw))s] engine is running, waiting for the model to load..."
      sleep 10
      if (( $(date +%s) - sw > wait_sec )); then
        echo 'Engine is running but the model did not finish loading.'
        return 1
      fi
    done
  fi
  start_cco_engine "$wait_sec"
}

# Free RAM in GiB (macOS approximation).
get_cco_free_ram_gib() {
  vm_stat | grep 'Pages free' | awk '{printf "%.1f", $3 * 4096 / 1024 / 1024}'
}

# Host state snapshot for benchmark validity.
get_cco_host_snapshot() {
  local load plan top
  load=$(uptime | awk -F'load averages:' '{print $2}' | awk '{print $1}' | tr -d ',')
  top=$(ps -arcwwwxo "pcpu,comm" | head -5 | awk '{printf "%s %s; ", $2, $1}')
  echo "CPU load $load%; busiest: $top"
}

# Waits until host is quiet enough for valid speed measurement.
wait_cco_quiet_host() {
  local max_load="${1:-35}" wait_sec="${2:-300}" i vals sum avg sw
  sw=$(date +%s)
  while true; do
    vals=()
    for ((i=0; i<6; i++)); do
      vals+=$(uptime | awk -F'load averages:' '{print $2}' | awk '{print $1}' | tr -d ',')
      sleep 2
    done
    sum=0
    for v in "${vals[@]}"; do sum=$(echo "$sum + $v" | bc); done
    avg=$(echo "scale=0; $sum / 6" | bc)
    echo "host is busy: average CPU load $avg% (limit $max_load%): $(get_cco_host_snapshot)"
    if (( $(echo "$avg <= $max_load" | bc -l) )); then
      echo "host is quiet: average CPU load $avg% (limit $max_load%)"
      return 0
    fi
    if (( $(date +%s) - sw >= wait_sec )); then
      echo 'Close busy applications and run again.'
      return 1
    fi
    sleep 30
  done
}

# Best effort: drops the Linux page cache inside Docker Desktop's VM so the next model load reuses that memory.
drop_cco_vm_cache() {
  docker run --rm --user 0:0 -v cco_models:/models "${CCO_ENGINE_IMAGE:-cco-engine}:cpu" \
    sh -c "sync; echo 3 > /proc/sys/vm/drop_caches" 2>/dev/null
  return 0
}
get_cco_profile() {
  local f="$CCO_ROOT/config/profile.json"
  [[ -f "$f" ]] || return 1
  cat "$f"
}

# Context size of active profile (0 if none).
get_cco_profile_context() {
  local p ctx
  p=$(get_cco_profile) || return 0
  ctx=$(echo "$p" | grep -o '"context"[[:space:]]*:[[:space:]]*[0-9]*' | grep -o '[0-9]*')
  echo "${ctx:-0}"
}

ensure_cco_env() {
  local changed=0 raw
  if [[ ! -f "$CCO_ENV_FILE" ]]; then
    if [[ -f "$CCO_ROOT/config/.env.example" ]]; then
      cp "$CCO_ROOT/config/.env.example" "$CCO_ENV_FILE"
      echo "Created config/.env from .env.example"
      changed=1
    else
      echo 'config/.env.example is missing.'
      return 1
    fi
  fi
  raw=$(cat "$CCO_ENV_FILE")
  if ! echo "$raw" | grep -qE '^\s*CCO_STUDIO_PASSWORD\s*=\s*\S+'; then
    local pw prefix
    pw=$(openssl rand -base64 24 | tr -d '+/' | head -c 24)
    prefix=$([[ -z "$raw" || "$raw" == *$'\n' ]] && echo '' || echo $'\n')
    echo "${prefix}CCO_STUDIO_PASSWORD=$pw" >> "$CCO_ENV_FILE"
    echo 'Generated CCO_STUDIO_PASSWORD in config/.env (value not shown; file is git-ignored).'
    changed=1
  fi
  return $changed
}

load_cco_cfg() {
  local cfg_file="$CCO_ENV_FILE" line k v
  declare -A cfg
  if [[ -f "$cfg_file" ]]; then
    while IFS= read -r line; do
      if [[ "$line" =~ ^[[:space:]]*([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*=[[:space:]]*([^#[:space:]].*) ]]; then
        k="${BASH_REMATCH[1]}"; v="${BASH_REMATCH[2]}"
        echo "$k=$v"
      fi
    done < "$cfg_file"
  fi
}
