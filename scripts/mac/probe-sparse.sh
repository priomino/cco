#!/usr/bin/env bash
# probe-sparse.sh - read-only look for candidates that could reach a higher generation speed (sparse models with few active parameters, MTP files,
# small draft models) and for the speculation options of the engine's llama-server. No downloads; nothing is changed.
# Usage: bash scripts/mac/probe-sparse.sh [--skip-engine] [--only-engine] [--search term1;term2]
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"
source "$SCRIPT_DIR/versions.sh"

skip_engine=0
only_engine=0
search=''
while [[ $# -gt 0 ]]; do
  case "$1" in
    --skip-engine) skip_engine=1; shift ;;
    --only-engine) only_engine=1; shift ;;
    --search) search="$2"; shift 2 ;;
    *) echo "Unknown option: $1"; exit 3 ;;
  esac
done

get_json() { curl -fsS --max-time 40 "$1" 2>/dev/null || true; }

queries=()
if [[ "$only_engine" -eq 1 ]]; then
  queries=()
elif [[ -n "$search" ]]; then
  IFS=';' read -ra queries <<< "$search"
else
  queries=('Granite-4.0-H-Tiny' 'LFM2-8B-A1B' 'SmallThinker-4BA0.6B' 'Qwen3.5-4B-MTP' 'Qwen3-0.6B' 'Qwen3.8')
fi

for q in "${queries[@]:-}"; do
  [[ -z "$q" ]] && continue
  echo ""
  echo "=== search: $q ==="
  u="https://huggingface.co/api/models?search=$(echo -n "$q" | python3 -c 'import urllib.parse,sys; print(urllib.parse.quote(sys.stdin.read()))')&filter=gguf&sort=downloads&direction=-1&limit=5"
  res=$(get_json "$u")
  if [[ -z "$res" ]]; then echo 'no answer from the Hugging Face API'; continue; fi
  top=()
  while IFS= read -r id; do
    [[ -z "$id" ]] && continue
    lic=$(echo "$res" | python3 -c "
import json,sys
d=json.load(sys.stdin)
for m in d:
    if m.get('id')=='$id':
        tags=m.get('tags') or []
        lic=''
        for t in tags:
            if t.startswith('license:'): lic=t[len('license:'):]; break
        cd=m.get('cardData') or {}
        if not lic: lic=cd.get('license','?')
        print(f'{m.get(\"downloads\",0)}|{lic}')
        break
" 2>/dev/null)
    dl="${lic%%|*}"; lic="${lic#*|}"
    printf '%-58s downloads %9s  licence %s\n' "$id" "$dl" "$lic"
    top+=("$id")
  done < <(echo "$res" | python3 -c "import json,sys; [print(m.get('id','')) for m in json.load(sys.stdin)]" 2>/dev/null)
  for id in "${top[@]:0:2}"; do
    [[ -z "$id" ]] && continue
    d=$(get_json "https://huggingface.co/api/models/$id?blobs=true")
    if [[ -z "$d" ]]; then continue; fi
    echo "  files of ${id}:"
    echo "$d" | python3 -c "
import json,sys
d=json.load(sys.stdin)
files=[s for s in (d.get('siblings') or []) if s.get('rfilename','').endswith('.gguf') and s.get('rfilename','').__contains__('mmproj')==False]
import re
pat=re.compile(r'(Q4_K_M|Q4_0|IQ4_XS|Q3_K_M|MXFP4|Q8_0|BF16|F16)')
files=[f for f in files if pat.search(f.get('rfilename',''))]
for f in files[:8]:
    print('    %-62s %7.2f GB' % (f.get('rfilename',''), f.get('size',0)/1e9))
print('  gguf total parameters:', d.get('gguf',{}).get('total'))
" 2>/dev/null
  done
done

if [[ "$skip_engine" -eq 0 ]]; then
  echo ''
  echo '=== speculation options of the engine\'s llama-server ==='
  env_file="$CCO_ROOT/config/.env"
  declare -A cfg=()
  if [[ -f "$env_file" ]]; then
    while IFS= read -r line; do
      if [[ "$line" =~ ^[[:space:]]*([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*=[[:space:]]*([^#[:space:]].*) ]]; then
        cfg["${BASH_REMATCH[1]}"]="${BASH_REMATCH[2]}"
      fi
    done < "$env_file"
  fi
  img="${cfg[CCO_ENGINE_IMAGE]:-cco-engine}"
  sh='bin=$(find / -xdev -name llama-server -type f 2>/dev/null | head -1); echo "BIN=$bin"; "$bin" --version 2>&1 | head -3; "$bin" --help 2>&1 | grep -n -i -E "spec|draft|-md |lookup|ngram|mtp" | head -70'
  r=$(docker run --rm -i --entrypoint sh "${img}:cpu" -s 180 <<< "$sh" 2>/dev/null || true)
  if [[ -z "$r" ]]; then echo 'The engine image did not answer in time.'; else echo "$r"; fi
fi

echo ''
echo 'RESULT: PROBE_SPARSE=DONE'
exit 0
