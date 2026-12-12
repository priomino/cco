#!/usr/bin/env bash
# tune-report.sh (v2) - one table from build/tuning/results.jsonl with the best speeds per candidate and the verdict against config/tune-target.json.
# Usage: bash scripts/mac/tune-report.sh [--since 2026-10-24T00:00:00]
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"

since=''
while [[ $# -gt 0 ]]; do
  case "$1" in
    --since) since="$2"; shift 2 ;;
    *) echo "Unknown option: $1"; exit 3 ;;
  esac
done

f="$CCO_ROOT/build/tuning/results.jsonl"
if [[ ! -f "$f" ]]; then echo 'No results yet.'; exit 0; fi

target=10.0
tf="$CCO_ROOT/config/tune-target.json"
if [[ -f "$tf" ]]; then
  tj=$(python3 -c "import json; d=json.load(open('$tf')); print(d.get('generation_tps',''))" 2>/dev/null)
  if [[ -n "$tj" ]]; then target="$tj"; fi
fi

echo "=== TUNING REPORT (tokens per second; best = highest over the speed variants; target for normal-text generation: $target) ==="
printf '%-42s %-10s %-5s %-6s | %-8s %-10s %-9s | %s\n' 'candidate file' 'status' 'sem%' 'task s' 'gen best' 'prompt best' 'code best' 'target'

declare -a passing=()
declare -a ok=()
while IFS= read -r line; do
  [[ -z "$line" ]] && continue
  r=$(echo "$line" | python3 -c "import json,sys; print(json.load(sys.stdin))" 2>/dev/null) || continue
  if [[ -n "$since" ]]; then
    d=$(echo "$r" | python3 -c "import json,sys; print(json.load(sys.stdin).get('date',''))" 2>/dev/null)
    [[ "$d" < "$since" ]] && continue
  fi
  file=$(echo "$r" | python3 -c "import json,sys; print(json.load(sys.stdin).get('file',''))" 2>/dev/null)
  status=$(echo "$r" | python3 -c "import json,sys; print(json.load(sys.stdin).get('status',''))" 2>/dev/null)
  g=0.0; p=0.0; c=0.0
  while IFS= read -r s; do
    variant=$(echo "$s" | python3 -c "import json,sys; d=json.load(sys.stdin); print(d.get('variant',''))" 2>/dev/null)
    err=$(echo "$s" | python3 -c "import json,sys; d=json.load(sys.stdin); print(d.get('error',''))" 2>/dev/null)
    [[ -z "$variant" || -n "$err" ]] && continue
    sg=$(echo "$s" | python3 -c "import json,sys; d=json.load(sys.stdin); print(d.get('story_gen_tps',0))" 2>/dev/null)
    sp=$(echo "$s" | python3 -c "import json,sys; d=json.load(sys.stdin); print(d.get('story_prompt_tps',0))" 2>/dev/null)
    cg=$(echo "$s" | python3 -c "import json,sys; d=json.load(sys.stdin); print(d.get('copy_gen_tps',0))" 2>/dev/null)
    awk -v g="$g" -v sg="$sg" 'BEGIN{exit !(sg+0 > g)}' 2>/dev/null && g="$sg"
    awk -v p="$p" -v sp="$sp" 'BEGIN{exit !(sp+0 > p)}' 2>/dev/null && p="$sp"
    awk -v c="$c" -v cg="$cg" 'BEGIN{exit !(cg+0 > c)}' 2>/dev/null && c="$cg"
  done < <(echo "$r" | python3 -c "import json,sys; [print(x) for x in json.load(sys.stdin).get('speed',[])]" 2>/dev/null)
  sem=$(echo "$r" | python3 -c "import json,sys; d=json.load(sys.stdin); print(d.get('gate',{}).get('semantic_rate','-'))" 2>/dev/null)
  tsk=$(echo "$r" | python3 -c "import json,sys; d=json.load(sys.stdin); print(d.get('gate',{}).get('file_seconds','-'))" 2>/dev/null)
  meets=$(awk -v g="$g" -v t="$target" 'BEGIN{print (g+0 >= t+0)?1:0}')
  printf '%-42s %-10s %-5s %-6s | %-8s %-10s %-9s | %s\n' "$file" "$status" "$sem" "$tsk" "$(awk -v g="$g" 'BEGIN{printf "%.1f", g}')" "$(awk -v p="$p" 'BEGIN{printf "%.1f", p}')" "$(awk -v c="$c" 'BEGIN{printf "%.1f", c}')" "$(if [[ "$meets" -eq 1 ]]; then echo meets; else echo below; fi)"
  if [[ "$status" == 'PASS' ]]; then passing+=("$file|$g|$meets"); fi
done < "$f"

echo ''
if [[ ${#ok[@]} -gt 0 ]]; then
  echo "Passing the gate and meeting the target of ${target}: $(echo "${ok[*]}" | tr ' ' ', ')"
elif [[ ${#passing[@]} -gt 0 ]]; then
  echo "Target of $target t/s NOT met by any candidate that passes the gate."
else
  echo 'No candidate has passed the gate yet.'
fi
