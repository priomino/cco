#!/usr/bin/env bash
# install.sh - from "Docker is running" to a working stack: images, model, validation, end-to-end test.
# Usage: bash scripts/mac/install.sh [--skip-tests] [--no-cache]
# Needs the internet (image builds and the model download, about 6 GiB). Run again safely: finished parts are reused.
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"
source "$SCRIPT_DIR/versions.sh"

skip_tests=0
no_cache=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --skip-tests) skip_tests=1; shift ;;
    --no-cache) no_cache=1; shift ;;
    *) echo "Unknown option: $1"; exit 3 ;;
  esac
done

t0=$(date +%s)
declare -a phases=()
failed_at=''
function Finish() {
  local code="$1"
  local total=$(( $(date +%s) - t0 ))
  echo ''
  echo '=== TIMINGS ==='
  for p in "${phases[@]:-}"; do echo "  $p"; done
  echo "total ${total} s ($(( total / 60 )) minutes)"
  if [[ $code -eq 0 ]]; then
    echo ''
    echo 'Installed. Start Claude Code from your project folder with:'
    echo "  bash $SCRIPT_DIR/claude.sh"
    echo "RESULT: INSTALL_RESULT=OK TOTAL_SECONDS=$total EXIT=0"
  else
    echo "RESULT: INSTALL_RESULT=FAILED FAILED_AT=$failed_at TOTAL_SECONDS=$total EXIT=$code"
  fi
  echo '=== INSTALL COMPLETE ==='
  exit $code
}
function Phase() {
  local name="$1"; local script="$2"; shift 2
  local script_args=("$@")
  echo "=== $name ==="
  local sw_start; sw_start=$(date +%s)
  local out rc
  out=$(bash "$SCRIPT_DIR/$script" "${script_args[@]}" 2>&1); rc=$?
  echo "$out"
  local secs=$(( $(date +%s) - sw_start ))
  phases+=("$(printf '%-36s exit %d  %5d s' "$name" $rc $secs)")
  if [[ $rc -ne 0 ]]; then failed_at="$name"; fi
  return $rc
}

echo '=== Prerequisites ==='
echo "Host memory: $(mem)"
if ! docker version --format 'server={{.Server.Version}}' >/dev/null 2>&1; then
  echo 'Docker is not answering. Install and start Docker Desktop or Rancher Desktop, then run this again.'
  failed_at='Docker not running'; Finish 2
fi
echo "Docker engine: $(docker version --format 'server={{.Server.Version}}' 2>/dev/null)"
free_gb=$(df -g "$CCO_ROOT" 2>/dev/null | awk 'NR==2{print $4}')
echo "Free disk: ${free_gb:-?} GiB (about 12 GiB are needed)"
if [[ -n "$free_gb" && "$free_gb" -lt 12 ]]; then echo 'Not enough free disk space.'; failed_at='disk space'; Finish 4; fi
ram_gb=$(awk '/MemTotal/{printf "%.1f", $2/1024/1024}' /proc/meminfo 2>/dev/null || echo '?')
echo "Installed memory: $ram_gb GiB (16 GiB or more recommended; the engine uses about 7 GiB)"
if [[ "$ram_gb" != '?' ]] && awk -v r="$ram_gb" 'BEGIN{exit !(r < 15)}'; then echo 'WARNING: less than 16 GiB of memory; loading the model may fail or be very slow.' fi
ensure_cco_env >/dev/null 2>&1

build_args=()
if [[ "$no_cache" -eq 1 ]]; then build_args=(--upgrade); fi

if ! Phase 'Build the engine image' 'build-engine.sh' "${build_args[@]:-}"; then Finish 1; fi
if ! Phase 'Build the Claude Code image' 'build-claude.sh' "${build_args[@]:-}"; then Finish 1; fi
if ! Phase 'Download and verify the model' 'download-model.sh'; then Finish 1; fi
if ! Phase 'Validate the configuration' 'validate-config.sh'; then Finish 1; fi
if [[ "$skip_tests" -eq 0 ]]; then
  if ! Phase 'End-to-end test (Claude Code session)' 'test-claude-entry.sh'; then Finish 1; fi
  if ! Phase 'Tool-calling conformance test' 'conformance.sh' --repeat 1; then Finish 1; fi
fi
Finish 0
