#!/usr/bin/env bash
# tune-candidate.sh (v2) - test ONE candidate main model: download, speed through the API, quality gate, delete.
# Usage: bash scripts/mac/tune-candidate.sh --repo owner/name --file file.gguf [--variants base,tb12,...] [--skip-speed] [--skip-gate] [--keep]
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"
# shellcheck source=versions.sh
source "$SCRIPT_DIR/versions.sh"

repo=''
file=''
variants='base,tb12,kv8_ctx16,ngram_simple'
skip_speed=0
skip_gate=0
keep=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --repo) repo="$2"; shift 2 ;;
    --file) file="$2"; shift 2 ;;
    --variants) variants="$2"; shift 2 ;;
    --skip-speed) skip_speed=1; shift ;;
    --skip-gate) skip_gate=1; shift ;;
    --keep) keep=1; shift ;;
    *) echo "Unknown option: $1"; exit 3 ;;
  esac
done

if [[ -z "$repo" || -z "$file" ]]; then echo 'Usage: tune-candidate.sh --repo owner/name --file file.gguf'; exit 3; fi

if ! docker version --format 'server={{.Server.Version}}' >/dev/null 2>&1; then echo 'Docker is not answering.'; exit 2; fi
if [[ "$file" == "${CCO_MODEL_FILE:-Qwen2.5-7B-Instruct-Q4_K_M.gguf}" ]]; then echo "Refusing: $file is the configured main model."; exit 3; fi

ensure_cco_env >/dev/null 2>&1
declare -A cfg=()
if [[ -f "$CCO_ENV_FILE" ]]; then
  while IFS= read -r line; do
    if [[ "$line" =~ ^[[:space:]]*([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*=[[:space:]]*([^#[:space:]].*) ]]; then
      cfg["${BASH_REMATCH[1]}"]="${BASH_REMATCH[2]}"
    fi
  done < "$CCO_ENV_FILE"
fi
orig_file="${cfg[CCO_MODEL_FILE]:-Qwen2.5-7B-Instruct-Q4_K_M.gguf}"
ctx="${cfg[CCO_ENGINE_CONTEXT]:-32768}"
img="${cfg[CCO_ENGINE_IMAGE]:-cco-engine}"
py='/home/cco/.unsloth/studio/unsloth_studio/bin/python'

status='NOT RUN'
declare -a speed=()
declare -A gate=([conformance_exit]='' [semantic_rate]='' [file_exit]='' [file_seconds]='')
sw_start=$(date +%s)
deleted=0
downloaded=0
env_backup=''

docker_ok() {
  docker version --format 'server={{.Server.Version}}' >/dev/null 2>&1
}

section 'Checks'
if ! docker_ok; then echo 'Docker is not answering.'; status='DOCKER_DOWN'; fi
echo "candidate: $repo / $file   main model (untouched): $orig_file   free commit: $(get_cco_free_ram_gib) GiB"
if [[ "$status" != 'DOCKER_DOWN' ]]; then
  wait_cco_quiet_host 35 300 || status='HOST_BUSY'
fi

if [[ "$status" == 'NOT RUN' ]]; then
  section "Download $file"
  downloaded=1
  bash "$SCRIPT_DIR/fetch-model.sh" --repo "$repo" --file "$file"
  if [[ $? -ne 0 ]]; then status='DOWNLOAD_FAILED'; fi
  echo "VM page cache dropped: $(drop_cco_vm_cache 2>/dev/null && echo true || echo false)"
fi

# switch env to candidate
if [[ "$status" == 'NOT RUN' ]]; then
  env_backup=$(cat "$CCO_ENV_FILE")
  if echo "$env_backup" | grep -qE '^\s*CCO_MODEL_FILE\s*='; then
    new_env=$(echo "$env_backup" | sed -E "s/(^\s*CCO_MODEL_FILE\s*=\s*).*/\1$file/")
  else
    new_env="${env_backup%$'\n'}CCO_MODEL_FILE=$file"$'\n'
  fi
  echo "$new_env" > "$CCO_ENV_FILE"
  echo 'config/.env now points at the candidate (restored at the end).'
fi

if [[ "$status" == 'NOT RUN' && $skip_speed -eq 0 ]]; then
  section "Speed through the API: $variants"
  bash "$SCRIPT_DIR/up.sh" >/dev/null
  up_rc=$?
  if (( up_rc != 0 && up_rc != 4 )); then echo 'The engine did not start.'; status='ENGINE_FAILED'; fi
  bench=$(cat "$CCO_ROOT/tests/tuning/bench_api.py" | tr -d '\r')
  IFS=',' read -ra variant_list <<< "$variants"
  for v in "${variant_list[@]}"; do
    v="${v// /}"
    [[ -z "$v" ]] && continue
    if ! docker_ok; then echo 'Docker stopped answering.'; status='DOCKER_DOWN'; break; fi
    echo "--- variant $v --- (free commit before: $(get_cco_free_ram_gib) GiB)"
    echo "host before: $(get_cco_host_snapshot)"
    r=$(docker exec -i -e "CCO_MODEL_PATH=/models/$file" -e "CCO_CTX=$ctx" "$CCO_CONTAINER" "$py" - "$v" 1800 <<< "$bench" 2>/dev/null)
    txt=$(echo "$r" | sed 's/sk-unsloth-[A-Za-z0-9_-]*/<key>/g')
    echo "$txt" | grep -v '^RESULT_JSON '
    while IFS= read -r line; do
      if [[ "$line" =~ ^RESULT_JSON\ (.+)$ ]]; then
        speed_json="${BASH_REMATCH[1]}"
        speed+=("$speed_json")
      fi
    done <<< "$txt"
    echo "free commit with this variant loaded: $(get_cco_free_ram_gib) GiB"
    echo "host after:  $(get_cco_host_snapshot)"
    sleep 10
  done
  bash "$SCRIPT_DIR/down.sh" >/dev/null 2>&1
fi

if [[ "$status" == 'NOT RUN' && $skip_gate -eq 0 ]]; then
  section 'Quality gate'
  c=$(bash "$SCRIPT_DIR/conformance.sh" --repeat 2 2>/dev/null)
  gate[conformance_exit]=$?
  echo "$c" | grep -E '^(CASE |CONFORMANCE_SUMMARY|RESULT:)'
  if echo "$c" | grep -qE 'semantic_rate=([0-9]+)%'; then gate[semantic_rate]=$(echo "$c" | grep -oE 'semantic_rate=[0-9]+%' | grep -oE '[0-9]+'); fi
  f=$(bash "$SCRIPT_DIR/test-file-creation.sh" --modes bare 2>/dev/null)
  gate[file_exit]=$?
  echo "$f" | grep -E '^(Files on Windows|Mode bare|RESULT:)'
  if echo "$f" | grep -qE 'Mode bare: PASS\([0-9]+s\)'; then gate[file_seconds]=$(echo "$f" | grep -oE 'Mode bare: PASS\([0-9]+s\)' | grep -oE '[0-9]+'); fi
  if [[ "${gate[conformance_exit]}" == '0' && "${gate[file_exit]}" == '0' ]]; then status='PASS'; else status='FAIL_GATE'; fi
elif [[ "$status" == 'NOT RUN' ]]; then
  status='SPEED_ONLY'
fi

# restore env and cleanup
if [[ -n "$env_backup" ]]; then
  echo "$env_backup" > "$CCO_ENV_FILE"
  echo 'config/.env restored.'
fi
if docker_ok; then bash "$SCRIPT_DIR/down.sh" >/dev/null 2>&1; fi
if [[ $keep -eq 0 && $downloaded -eq 1 ]]; then
  rm=$(docker run --rm --user 0:0 -v cco_models:/models "$img:cpu" rm -f "/models/$file" "/models/$file.part" 120 2>/dev/null)
  ls_out=$(docker run --rm -v cco_models:/models:ro "$img:cpu" ls /models 60 2>/dev/null)
  if [[ -z "$rm" || -z "$ls_out" ]]; then
    deleted=0
    echo "NOT DELETED: Docker did not answer. The file may still be in the model volume."
    echo "  docker run --rm --user 0:0 -v cco_models:/models $img:cpu rm -f /models/$file /models/$file.part"
  else
    if echo "$ls_out" | grep -q "$file"; then deleted=0; else deleted=1; fi
    echo "Candidate deleted from the model volume: $deleted. Files now in the volume: $(echo "$ls_out" | tr '\n' ' ')"
  fi
elif [[ $keep -eq 1 ]]; then echo 'Candidate kept (--keep).'; fi

# --- between-candidate cleanup: reclaim WSL memory and Docker disk ---
if docker_ok; then
  drop_cco_vm_cache >/dev/null 2>&1
  echo "VM page cache dropped after stop."
  echo "Pruning unused Docker objects to reclaim disk space..."
  docker system prune -f >/dev/null 2>&1
  echo "Letting WSL reclaim memory before next candidate..."
  sleep 20
fi

dir="$CCO_ROOT/build/tuning"
mkdir -p "$dir"
# build JSON record
python3 - "$status" "$repo" "$file" "$sw_start" "$deleted" "${gate[*]}" "${speed[*]}" <<'PYEOF' > "$dir/last-candidate.json"
import json, sys, time
status, repo, file, sw_start, deleted = sys.argv[1:6]
gate_keys = ['conformance_exit','semantic_rate','file_exit','file_seconds']
gate_vals = sys.argv[6:10]
gate = {k: (int(v) if v and v.isdigit() else v) for k, v in zip(gate_keys, gate_vals)}
speed = sys.argv[10:]
rec = {
  'date': time.strftime('%Y-%m-%dT%H:%M:%S'),
  'repo': repo, 'file': file, 'status': status,
  'seconds': int(time.time() - float(sw_start)),
  'gate': gate, 'speed': [json.loads(s) for s in speed if s],
  'deleted': bool(deleted),
}
print(json.dumps(rec))
PYEOF
cat "$dir/last-candidate.json" >> "$dir/results.jsonl"

echo ""
echo "=== SUMMARY for $file ==="
if [[ ${#speed[@]} -gt 0 ]]; then
  echo '{0,-13} {1,-8} {2,12} {3,10} {4,10}  {5}' | awk '{print "variant   threads  story-prompt  story-gen   copy-gen  check"}'
  for s in "${speed[@]}"; do
    err=$(echo "$s" | python3 -c "import json,sys; d=json.load(sys.stdin); print(d.get('error',''))" 2>/dev/null)
    vn=$(echo "$s" | python3 -c "import json,sys; d=json.load(sys.stdin); print(d.get('variant','?'))" 2>/dev/null)
    if [[ -n "$err" ]]; then echo "$vn ERROR: $err"; else
      th=$(echo "$s" | python3 -c "import json,sys; d=json.load(sys.stdin); a=d.get('applied',{}); print(f\"{a.get('threads','?')}/{a.get('threads_batch','?')}\")" 2>/dev/null)
      sp=$(echo "$s" | python3 -c "import json,sys; d=json.load(sys.stdin); print(d.get('story_prompt_tps',0))" 2>/dev/null)
      sg=$(echo "$s" | python3 -c "import json,sys; d=json.load(sys.stdin); print(d.get('story_gen_tps',0))" 2>/dev/null)
      cg=$(echo "$s" | python3 -c "import json,sys; d=json.load(sys.stdin); print(d.get('copy_gen_tps',0))" 2>/dev/null)
      chk=$(echo "$s" | python3 -c "import json,sys; d=json.load(sys.stdin); print(d.get('check',''))" 2>/dev/null)
      printf '%-13s %-8s %12s %10s %10s  %s\n' "$vn" "$th" "$sp" "$sg" "$cg" "$chk"
    fi
  done
fi
echo "gate: conformance exit ${gate[conformance_exit]}, semantic rate ${gate[semantic_rate]}%, file-creation exit ${gate[file_exit]}, bare task ${gate[file_seconds]} s"
echo "RESULT: CANDIDATE_RESULT=$status DELETED=$deleted TOTAL_SECONDS=$(( $(date +%s) - sw_start ))"
echo '=== TUNE-CANDIDATE COMPLETE ==='
[[ "$status" == 'PASS' || "$status" == 'SPEED_ONLY' ]] && exit 0 || exit 1
