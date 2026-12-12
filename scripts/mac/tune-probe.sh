#!/usr/bin/env bash
# tune-probe.sh (v2) - reload the model through Unsloth's API with different settings and measure speed.
# Usage: bash scripts/mac/tune-probe.sh [--variants base,tb12,...]
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"
source "$SCRIPT_DIR/versions.sh"

variants='base,tb12,tb12_ub1024,tb12_ub256,base_check,ngram_simple,ngram_map_k,ngram_mod'
while [[ $# -gt 0 ]]; do
  case "$1" in
    --variants) variants="$2"; shift 2 ;;
    *) echo "Unknown option: $1"; exit 3 ;;
  esac
done

IFS=',' read -ra variant_list <<< "$variants"
variant_list=("${variant_list[@]// /}")

env_file="$CCO_ROOT/config/.env"
declare -A cfg=()
if [[ -f "$env_file" ]]; then
  while IFS= read -r line; do
    if [[ "$line" =~ ^[[:space:]]*([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*=[[:space:]]*([^#[:space:]].*) ]]; then
      cfg["${BASH_REMATCH[1]}"]="${BASH_REMATCH[2]}"
    fi
  done < "$env_file"
fi
file="${cfg[CCO_MODEL_FILE]:-Qwen2.5-7B-Instruct-Q4_K_M.gguf}"
ctx="${cfg[CCO_ENGINE_CONTEXT]:-32768}"

echo '=== Engine ==='
bash "$SCRIPT_DIR/up.sh" >/dev/null
up_rc=$?
if [[ $up_rc -ne 0 && $up_rc -ne 4 ]]; then echo 'The engine did not start.'; exit 1; fi
py='/home/cco/.unsloth/studio/unsloth_studio/bin/python'
bench=$(cat "$CCO_ROOT/tests/tuning/bench_api.py" | tr -d '\r')

echo ''
echo '=== SUMMARY (tokens per second; story = normal text, copy = code rewrite) ==='
printf '%-13s %-8s %-6s %-12s %-10s %-10s %-8s %s\n' 'variant' 'threads' 'ubatch' 'story-prompt' 'story-gen' 'copy-gen' 'load s' 'check'
ok_count=0
for v in "${variant_list[@]}"; do
  echo ""
  echo "=== Variant $v (about 2.5 minutes) ==="
  r=$(docker exec -i -e "CCO_MODEL_PATH=/models/$file" -e "CCO_CTX=$ctx" "$CCO_CONTAINER" "$py" - "$v" 1800 <<< "$bench" 2>/dev/null)
  txt=$(echo "$r" | sed 's/sk-unsloth-[A-Za-z0-9_-]*/<key>/g')
  echo "$txt" | grep -v '^RESULT_JSON '
  variant_json=''
  while IFS= read -r line; do
    if [[ "$line" =~ ^RESULT_JSON\ (.+)$ ]]; then variant_json="${BASH_REMATCH[1]}"; fi
  done <<< "$txt"
  echo "Host memory: $(mem)"
  if [[ -n "$variant_json" ]]; then
    threads=$(echo "$variant_json" | python3 -c "import json,sys; d=json.load(sys.stdin); print(d.get('applied',{}).get('threads','?'))" 2>/dev/null)
    tbatch=$(echo "$variant_json" | python3 -c "import json,sys; d=json.load(sys.stdin); print(d.get('applied',{}).get('threads_batch','?'))" 2>/dev/null)
    ubatch=$(echo "$variant_json" | python3 -c "import json,sys; d=json.load(sys.stdin); print(d.get('applied',{}).get('n_ubatch','?'))" 2>/dev/null)
    sp=$(echo "$variant_json" | python3 -c "import json,sys; d=json.load(sys.stdin); print(d.get('story_prompt_tps',0))" 2>/dev/null)
    sg=$(echo "$variant_json" | python3 -c "import json,sys; d=json.load(sys.stdin); print(d.get('story_gen_tps',0))" 2>/dev/null)
    cg=$(echo "$variant_json" | python3 -c "import json,sys; d=json.load(sys.stdin); print(d.get('copy_gen_tps',0))" 2>/dev/null)
    ls=$(echo "$variant_json" | python3 -c "import json,sys; d=json.load(sys.stdin); print(d.get('load_s','?'))" 2>/dev/null)
    chk=$(echo "$variant_json" | python3 -c "import json,sys; d=json.load(sys.stdin); print(d.get('check',''))" 2>/dev/null)
    printf '%-13s %-8s %-6s %-12s %-10s %-10s %-8s %s\n' "$v" "$threads/$tbatch" "$ubatch" "$sp" "$sg" "$cg" "$ls" "$chk"
    ok_count=$((ok_count+1))
  else
    echo "$v ERROR: no RESULT_JSON line"
  fi
  sleep 10
done
bash "$SCRIPT_DIR/down.sh" >/dev/null 2>&1
echo ""
echo "RESULT: TUNE_PROBE_VARIANTS_OK=$ok_count EXIT=0"
echo '=== TUNE-PROBE COMPLETE ==='
exit 0
