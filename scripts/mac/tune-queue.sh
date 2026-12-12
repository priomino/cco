#!/usr/bin/env bash
# tune-queue.sh - run the candidates of config/tune-queue.txt one after another (download, speed variants, gate, delete).
# Usage: bash scripts/mac/tune-queue.sh [--max N] [--queue <file>]
# The full output of each candidate goes to build/tuning/log-<file>.txt; only its summary is shown here.
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"

max=0
queue=''
while [[ $# -gt 0 ]]; do
  case "$1" in
    --max) max="$2"; shift 2 ;;
    --queue) queue="$2"; shift 2 ;;
    *) echo "Unknown option: $1"; exit 3 ;;
  esac
done

qf="${queue:-$CCO_ROOT/config/tune-queue.txt}"
if [[ ! -f "$qf" ]]; then echo "Queue file not found: $qf"; exit 3; fi
items=()
while IFS='|' read -r repo file rest; do
  repo="${repo#"${repo%%[![:space:]]*}"}"; repo="${repo%"${repo##*[![:space:]]}"}"
  file="${file#"${file%%[![:space:]]*}"}"; file="${file%"${file##*[![:space:]]}"}"
  if [[ -n "$repo" && -n "$file" ]]; then items+=("$repo|$file"); fi
done < <(grep -vE '^\s*#' "$qf" | grep -E '\S')

if [[ "$max" -gt 0 && ${#items[@]} -gt $max ]]; then items=("${items[@]:0:$max}"); fi
log_dir="$CCO_ROOT/build/tuning"
mkdir -p "$log_dir"
start_all=$(date +%s)
echo "Queue: ${#items[@]} candidate(s), started $(date '+%Y-%m-%d %H:%M'). Free RAM: $(get_cco_free_ram_gib) GiB."
i=0
for it in "${items[@]:-}"; do
  i=$((i+1))
  repo="${it%%|*}"; file="${it##*|}"
  echo ''
  echo "=== Candidate $i of ${#items[@]}: $file  (started $(date '+%H:%M')) ==="
  sw_start=$(date +%s)
  out=$(bash "$SCRIPT_DIR/tune-candidate.sh" --repo "$repo" --file "$file" 2>&1)
  code=$?
  log="$log_dir/log-$file.txt"
  printf '%s\n' "$out" > "$log"
  idx=-1; k=0
  while IFS= read -r line; do
    if [[ "$line" == '=== SUMMARY for '* ]]; then idx=$k; fi
    k=$((k+1))
  done <<< "$out"
  if [[ $idx -ge 0 ]]; then
    echo "$out" | sed -n "${idx},\$p" | grep -E '^=== SUMMARY|^variant|^gate:|^RESULT:' | while read -r l; do echo "  $l"; done
  else
    echo 'No summary found; last lines:'
    echo "$out" | tail -12 | while read -r l; do echo "  $l"; done
  fi
  echo "exit code $code, $(( ($(date +%s) - sw_start) / 60 )) min; full output: $log"
  sleep 20
done

echo ''
echo "Queue finished after $(( ($(date +%s) - start_all) / 60 )) minutes."
bash "$SCRIPT_DIR/tune-report.sh" --since "$(date -u '+%Y-%m-%dT%H:%M:%S')"
