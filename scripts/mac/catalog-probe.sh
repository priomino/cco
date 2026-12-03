#!/usr/bin/env bash
# catalog-probe.sh - read model metadata from the Hugging Face API for the seed list (no downloads).
# Usage: bash scripts/mac/catalog-probe.sh [--seed <file>] [--no-discovery] [--bandwidth-gbs 26] [--terms term1,term2]
# The "ceiling" is an upper bound for generation speed: memory bandwidth / bytes read per token (file size x active share for MoE models).
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"

seed=''
no_discovery=0
bandwidth_gbs=26
terms='Qwen3.5,Qwen3.6,granite-4,SmolLM3,Devstral'
while [[ $# -gt 0 ]]; do
  case "$1" in
    --seed) seed="$2"; shift 2 ;;
    --no-discovery) no_discovery=1; shift ;;
    --bandwidth-gbs) bandwidth_gbs="$2"; shift 2 ;;
    --terms) terms="$2"; shift 2 ;;
    *) echo "Unknown option: $1"; exit 3 ;;
  esac
done

seed_file="${seed:-$CCO_ROOT/config/catalog-seed.txt}"
if [[ ! -f "$seed_file" ]]; then echo "Seed file not found: $seed_file"; exit 3; fi

echo "Memory bandwidth assumed: $bandwidth_gbs GB/s (measured on this machine: about 26)"
quant_re='(Q4_K_M|Q4_K_S|Q4_0|Q4_1|IQ4_XS|IQ4_NL|MXFP4|Q3_K_M|Q3_K_L|Q5_K_M|Q6_K|Q8_0)'
found=0

while IFS='|' read -r repo active rest; do
  repo="${repo#"${repo%%[![:space:]]*}"}"; repo="${repo%"${repo##*[![:space:]]}"}"
  [[ -z "$repo" || "$repo" == '#'* ]] && continue
  active="${active#"${active%%[![:space:]]*}"}"; active="${active%"${active##*[![:space:]]}"}"
  found=$((found+1))
  echo ""
  info=$(curl -fsS --max-time 40 "https://huggingface.co/api/models/$repo" 2>/dev/null || true)
  if [[ -z "$info" ]]; then echo "$repo : NOT FOUND (wrong name?)"; continue; fi
  license=$(echo "$info" | python3 -c "
import json,sys
try: d=json.load(sys.stdin)
except: d={}
tags=d.get('tags') or []
lic=next((t for t in tags if t.startswith('license:')), lic if 'lic' in dir() else None) if False else ''
lic=''
for t in tags:
    if t.startswith('license:'): lic=t[len('license:'):]; break
if not lic:
    cd=d.get('cardData') or {}
    lic=cd.get('license','?')
print(lic)
" 2>/dev/null)
  total_b=$(echo "$info" | python3 -c "import json,sys; d=json.load(sys.stdin); g=d.get('gguf') or {}; print(g.get('total',0)/1e9)" 2>/dev/null)
  arch=$(echo "$info" | python3 -c "import json,sys; d=json.load(sys.stdin); g=d.get('gguf') or {}; print(g.get('architecture','?'))" 2>/dev/null)
  ctx=$(echo "$info" | python3 -c "import json,sys; d=json.load(sys.stdin); g=d.get('gguf') or {}; print(g.get('context_length','?'))" 2>/dev/null)
  downloads=$(echo "$info" | python3 -c "import json,sys; d=json.load(sys.stdin); print(d.get('downloads',0))" 2>/dev/null)
  printf '%s  license=%s  arch=%s  params=%.2fB  context=%s  downloads=%s\n' "$repo" "$license" "$arch" "$total_b" "$ctx" "$downloads"
  share=1.0
  if awk -v a="$active" -v t="$total_b" 'BEGIN{exit !(a+0>0 && t+0>0)}' 2>/dev/null; then
    share=$(awk -v a="$active" -v t="$total_b" 'BEGIN{s=a/t; if(s>1) s=1; printf "%.6f", s}')
    echo "   mixture of experts: about ${active}B of ${total_b}B parameters active per token (share $(awk -v s="$share" 'BEGIN{printf "%.0f%%", s*100}'))"
  fi
  tree=$(curl -fsS --max-time 40 "https://huggingface.co/api/models/$repo/tree/main" 2>/dev/null || true)
  files=$(echo "$tree" | python3 -c "
import json,sys
try: d=json.load(sys.stdin)
except: d=[]
files=[f for f in d if f.get('path','').endswith('.gguf') and f.get('lfs')]
for f in sorted(files, key=lambda f: f['lfs'].get('size',0)):
    print(f['path'],'|',f['lfs'].get('size',0)/1e9)
" 2>/dev/null)
  if [[ -z "$files" ]]; then echo '   no GGUF files at the repository root (sharded into folders?)'; continue; fi
  show=$(echo "$files" | grep -E "$quant_re" | sort -t'|' -k2 -n | head -6)
  if [[ -z "$show" ]]; then show=$(echo "$files" | sort -t'|' -k2 -n | head -4); fi
  while IFS='|' read -r name gb; do
    [[ -z "$name" ]] && continue
    ceil=$(awk -v g="$gb" -v b="$bandwidth_gbs" -v s="$share" 'BEGIN{printf "%.1f", b/(g*s)}')
    printf '   %-52s %6.2f GB   ceiling ~%5.1f t/s\n' "$name" "$gb" "$ceil"
  done <<< "$show"
done < "$seed_file"

if [[ $no_discovery -eq 0 ]]; then
  echo ''
  echo '=== Discovery searches (most downloaded GGUF repositories) ==='
  IFS=',' read -ra term_list <<< "$terms"
  for term in "${term_list[@]}"; do
    term="${term#"${term%%[![:space:]]*}"}"; term="${term%"${term##*[![:space:]]}"}"
    [[ -z "$term" ]] && continue
    res=$(curl -fsS --max-time 40 "https://huggingface.co/api/models?search=$(echo -n "$term" | python3 -c 'import urllib.parse,sys; print(urllib.parse.quote(sys.stdin.read()))')&filter=gguf&sort=downloads&direction=-1&limit=6" 2>/dev/null || true)
    echo "[$term]"
    echo "$res" | python3 -c "
import json,sys
try: d=json.load(sys.stdin)
except: d=[]
for m in d:
    tags=m.get('tags') or []
    lic=''
    for t in tags:
        if t.startswith('license:'): lic=t[len('license:'):]; break
    cd=m.get('cardData') or {}
    if not lic: lic=cd.get('license','?')
    print('   %-62s downloads=%-9s license=%s' % (m.get('id',''), m.get('downloads',0), lic))
" 2>/dev/null
  done
fi

if [[ $found -ge 5 ]]; then echo "RESULT: CATALOG_REPOS_FOUND=$found EXIT=0"; exit 0; else echo "RESULT: CATALOG_REPOS_FOUND=$found EXIT=1"; exit 1; fi
