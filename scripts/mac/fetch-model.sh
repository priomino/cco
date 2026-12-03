#!/usr/bin/env bash
# fetch-model.sh - download one GGUF file from Hugging Face into the cco_models volume and verify its SHA-256.
# Usage: bash scripts/mac/fetch-model.sh --repo owner/name --file file.gguf [--sha256 <hex>] [--force]
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"
source "$SCRIPT_DIR/versions.sh"

repo=''
file=''
sha256=''
force=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --repo) repo="$2"; shift 2 ;;
    --file) file="$2"; shift 2 ;;
    --sha256) sha256="$2"; shift 2 ;;
    --force) force=1; shift ;;
    *) echo "Invalid argument: $1"; exit 3 ;;
  esac
done

if ! [[ "$repo" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]]; then echo 'Invalid --repo (expected owner/name).'; exit 3; fi
if ! [[ "$file" =~ ^[A-Za-z0-9._-]+\.gguf$ ]]; then echo 'Invalid --file (expected a plain .gguf file name).'; exit 3; fi

cfg=$(load_cco_cfg)
declare -A ccfg=()
while IFS='=' read -r k v; do ccfg["$k"]="$v"; done < <(echo "$cfg")
img="${ccfg[CCO_ENGINE_IMAGE]:-cco-engine}"

if ! docker version --format 'server={{.Server.Version}}' >/dev/null 2>&1; then echo 'Docker is not answering.'; exit 2; fi
if ! docker image inspect --format '{{.Id}}' "${img}:cpu" >/dev/null 2>&1; then echo "Image ${img}:cpu not found; run build-engine.sh first."; exit 3; fi
docker volume create --label com.claude-code-offline.project=cco cco_models >/dev/null 2>&1

expected="${sha256,,}"
exp_size=0
if [[ -z "$expected" ]]; then
  entry=$(curl -s --max-time 30 "https://huggingface.co/api/models/$repo/tree/main" 2>/dev/null | python3 -c "
import json,sys
d=json.load(sys.stdin)
e=next((e for e in d if e.get('path')=='$file'),None)
print(e.get('lfs',{}).get('oid','') if e else '')
print(e.get('lfs',{}).get('size',0) if e else '')
" 2>/dev/null)
  expected=$(echo "$entry" | head -1 | tr 'A-Z' 'a-z')
  exp_size=$(echo "$entry" | tail -1)
fi
if [[ -n "$expected" ]]; then
  echo "expected sha256: $expected$( [[ -n "$exp_size" && "$exp_size" != "0" ]] && echo ", $(echo "scale=1; $exp_size / 1024 / 1024" | bc) MB" )"
else
  echo 'No expected checksum available; the computed one will be printed.'
fi

section 'Download'
have=$(docker run --rm -v cco_models:/models:ro "${img}:cpu" sh -c "stat -c %s /models/$file 2>/dev/null || echo 0" 2>/dev/null)
have_size=0
[[ "$have" =~ ^[0-9]+$ ]] && have_size="$have"
if (( have_size > 0 && force == 0 && ( -z "$exp_size" || have_size == exp_size ) )); then
  echo "Already in the volume ($(echo "scale=1; $have_size / 1024 / 1024" | bc) MB); verifying only."
else
  cmd="curl -sS -L --fail --retry 3 --retry-delay 5 -C - -o /models/$file.part https://huggingface.co/$repo/resolve/main/$file && mv /models/$file.part /models/$file && chmod 644 /models/$file"
  d=$(docker run --rm --user 0:0 -v cco_models:/models "${img}:cpu" sh -c "$cmd" 3600 2>/dev/null)
  if [[ $? -ne 0 ]]; then echo "Download failed: $d"; exit 1; fi
  echo 'Download finished.'
fi

section 'Verify'
h=$(docker run --rm -v cco_models:/models:ro "${img}:cpu" sha256sum "/models/$file" 900 2>/dev/null)
actual=$(echo "$h" | awk '{print $1}' | tr 'A-Z' 'a-z')
sz=$(docker run --rm -v cco_models:/models:ro "${img}:cpu" stat -c %s "/models/$file" 60 2>/dev/null)
echo "file: $file, $sz bytes, sha256 $actual"
if [[ -n "$expected" && "$actual" != "$expected" ]]; then echo 'CHECKSUM MISMATCH.'; exit 1; fi
script_result='OK_VERIFIED'
[[ -z "$expected" ]] && script_result='OK_UNVERIFIED'
echo "MODEL OK file=$file bytes=$sz verified=$([[ -n "$expected" ]] && echo yes || echo no) volume=cco_models"
exit 0
