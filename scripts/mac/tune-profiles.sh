#!/usr/bin/env bash
# tune-profiles.sh - measure the REAL bare file-creation task per engine
# profile (same model, no downloads).
# Usage: bash scripts/mac/tune-profiles.sh [--runs 2] [--only x-tb12,none]
# Entries: "none" (no profile) and every config/profiles/experiments/*.json.
# The active profile is saved and restored.
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"
source "$SCRIPT_DIR/versions.sh"

runs=2
only=''
while [[ $# -gt 0 ]]; do
  case "$1" in
    --runs) runs="$2"; shift 2 ;;
    --only) only="$2"; shift 2 ;;
    *) echo "Unknown argument: $1"; exit 3 ;;
  esac
done

# Parse --only into an array
declare -a only_arr=()
if [[ -n "$only" ]]; then
  IFS=', ' read -r -a only_arr <<< "$only"
fi

exp_dir="$CCO_ROOT/config/profiles/experiments"
active="$CCO_ROOT/config/profile.json"

p=$(get_cco_profile) || { echo 'Activate a profile first (profile-use.sh -Name ...): it sets the model in config/.env.'; exit 3; }
cur_file=$(echo "$p" | python3 -c "import json,sys; print(json.load(sys.stdin).get('model',{}).get('file',''))" 2>/dev/null)

saved=$(cat "$active")

entries=('none')
if [[ -d "$exp_dir" ]]; then
  while IFS= read -r f; do
    [[ -f "$f" ]] && entries+=("$(basename "$f" .json)")
  done < <(find "$exp_dir" -maxdepth 1 -name '*.json' | sort)
fi

if (( ${#only_arr[@]} > 0 )); then
  filtered=()
  for e in "${entries[@]}"; do
    for o in "${only_arr[@]}"; do
      [[ "$e" == "$o" ]] && filtered+=("$e")
    done
  done
  entries=("${filtered[@]}")
fi

declare -a rows=()

if ! wait_cco_quiet_host 35 300; then echo 'The host is busy; stopping.'; exit 1; fi
echo "host: $(get_cco_host_snapshot)"

for e in "${entries[@]}"; do
  echo ''
  echo "=== $e ($runs runs) ==="
  if [[ "$e" == 'none' ]]; then
    export CCO_NO_PROFILE=1
  else
    unset CCO_NO_PROFILE
    txt=$(cat "$exp_dir/$e.json")
    if ! echo "$txt" | grep -qF "$cur_file"; then
      echo "WARNING: $e uses a different model than the one in config/.env; skipped."
      continue
    fi
    printf '%s' "$txt" > "$active"
  fi

  times=()
  prefill=()
  for ((r=1; r<=runs; r++)); do
    if ! wait_cco_quiet_host 35 120; then echo 'host busy; run skipped'; continue; fi
    out=$(bash "$SCRIPT_DIR/test-file-creation.sh" --modes bare 2>&1 | tee /dev/stderr)
    secs=-1
    if echo "$out" | grep -qE 'Mode bare: PASS\([0-9]+s\)'; then
      secs=$(echo "$out" | grep -oE 'Mode bare: PASS\([0-9]+s\)' | grep -oE '[0-9]+')
    fi
    ps_val=0
    if echo "$out" | grep -qE 'prompt eval time =[^0-9]*[0-9]+ ms /[[:space:]]*[0-9]+ tokens[^)]*\)'; then
      ps_val=$(echo "$out" | grep -oE 'tokens per second\)?$' | head -1 | grep -oE '[0-9.]+' | head -1)
    fi
    applied=''
    if echo "$out" | grep -q 'PROFILE_APPLIED'; then applied='(profile applied)'; fi
    echo "run $r: ${secs} s, first request ${ps_val} tokens/s ${applied}"
    if (( secs > 0 )); then
      times+=("$secs")
      if (( $(echo "$ps_val > 0" | bc -l) )); then prefill+=("$ps_val"); fi
    fi
  done

  if (( ${#times[@]} > 0 )); then
    sum=0
    for t in "${times[@]}"; do sum=$(echo "$sum + $t" | bc); done
    mean=$(echo "scale=1; $sum / ${#times[@]}" | bc)
  else
    mean=-1
  fi
  pm=0
  if (( ${#prefill[@]} > 0 )); then
    sum=0
    for v in "${prefill[@]}"; do sum=$(echo "$sum + $v" | bc); done
    pm=$(echo "scale=1; $sum / ${#prefill[@]}" | bc)
  fi
  rows+=("$e|$(IFS=' / '; echo "${times[*]}")|$mean|$pm")
done

# Restore active profile
printf '%s' "$saved" > "$active"
unset CCO_NO_PROFILE
bash "$SCRIPT_DIR/down.sh" >/dev/null 2>&1
cur_name=$(echo "$p" | python3 -c "import json,sys; print(json.load(sys.stdin).get('name',''))" 2>/dev/null)
echo "Active profile restored: $cur_name"

echo ''
echo '=== REAL TASK BY PROFILE (bare file-creation task, seconds; first-request prompt speed in tokens/s) ==='
printf '%-20s %-14s %-8s %-10s\n' 'profile' 'runs (s)' 'mean (s)' 'prefill'
for row in "${rows[@]}"; do
  IFS='|' read -r ent tim mn pf <<< "$row"
  printf '%-20s %-14s %-8s %-10s\n' "$ent" "$tim" "$mn" "$pf"
done

log_dir="$CCO_ROOT/build/tuning"
mkdir -p "$log_dir"
date_iso=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
python3 - "$log_dir/profiles.jsonl" "$cur_file" "${rows[@]}" <<'PY'
import json, sys
log_path, model, *rows = sys.argv[1:]
out = []
for r in rows:
    ent, tim, mn, pf = r.split('|')
    times = tim.split(' / ') if tim else []
    out.append({"entry": ent, "times": times, "mean": float(mn) if mn != '-1' else -1, "prefill": float(pf) if pf != '0' else 0})
rec = {"date": date_iso, "model": model, "rows": out}
with open(log_path, "a", encoding="utf-8") as f:
    f.write(json.dumps(rec, separators=(',', ':')) + "\n")
PY

echo "RESULT: PROFILE_EXPERIMENTS=${#rows[@]} EXIT=0"
exit 0
