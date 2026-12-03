#!/usr/bin/env bash
# download-model.sh - download the GGUF model into the docker volume cco_models and verify its SHA-256
# Usage: bash scripts/mac/download-model.sh [--force]
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"

force=0
[[ $# -ge 1 && "$1" == '--force' ]] && force=1

# ---- settings ----
declare -A cfg=()
env_file="$ROOT/config/.env"
if [[ -f "$env_file" ]]; then
  while IFS= read -r line; do
    if [[ "$line" =~ ^[[:space:]]*([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*=[[:space:]]*([^#[:space:]].*) ]]; then
      cfg["${BASH_REMATCH[1]}"]="${BASH_REMATCH[2]}"
    fi
  done < "$env_file"
fi
repo="${cfg[CCO_MODEL_REPO]:-bartowski/Qwen2.5-7B-Instruct-GGUF}"
file="${cfg[CCO_MODEL_FILE]:-Qwen2.5-7B-Instruct-Q4_K_M.gguf}"
cfg_sha="${cfg[CCO_MODEL_SHA256]:-}"
engine_img="${cfg[CCO_ENGINE_IMAGE]:-cco-engine}"
image="${engine_img}:cpu"
vol='cco_models'
cn='cco-model-dl'
timeout_sec=3600

if ! [[ "$repo" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]]; then echo "MODEL FAILED: CCO_MODEL_REPO invalid: $repo"; exit 1; fi
if ! [[ "$file" =~ ^[A-Za-z0-9._-]+\.gguf$ ]]; then echo "MODEL FAILED: CCO_MODEL_FILE invalid: $file"; exit 1; fi
echo "Model: $repo / $file"

# ---- docker ----
if ! docker version --format 'server={{.Server.Version}}' >/dev/null 2>&1; then echo "MODEL FAILED: docker daemon not answering"; exit 2; fi
if ! docker image inspect --format '{{.Id}}' "$image" >/dev/null 2>&1; then echo "MODEL FAILED: image $image not found; run build-engine.sh first"; exit 3; fi

# ---- expected size and checksum from Hugging Face ----
tree=$(curl -s --max-time 30 "https://huggingface.co/api/models/$repo/tree/main" 2>/dev/null) || { echo "MODEL FAILED: Hugging Face API query failed for $repo"; exit 5; }
entry_path=$(echo "$tree" | python3 -c "import json,sys; d=json.load(sys.stdin); f='$file'; print(next((e.get('path') for e in d if e.get('path')==f),''))" 2>/dev/null)
if [[ -z "$entry_path" ]]; then echo "MODEL FAILED: file $file not found in $repo"; exit 5; fi
exp_size=$(echo "$tree" | python3 -c "import json,sys; d=json.load(sys.stdin); f='$file'; e=next((e for e in d if e.get('path')==f),{}); print(e.get('lfs',{}).get('size', e.get('size',0)))" 2>/dev/null)
hf_sha=$(echo "$tree" | python3 -c "import json,sys; d=json.load(sys.stdin); f='$file'; e=next((e for e in d if e.get('path')==f),{}); print(e.get('lfs',{}).get('oid',''))" 2>/dev/null | tr 'A-Z' 'a-z')
if [[ -n "$cfg_sha" && -n "$hf_sha" && "${cfg_sha,,}" != "$hf_sha" ]]; then
  echo "MODEL FAILED: CCO_MODEL_SHA256 does not match Hugging Face ($hf_sha)"; exit 5
fi
exp_sha="${cfg_sha,,}"
[[ -z "$exp_sha" ]] && exp_sha="$hf_sha"
if [[ -z "$exp_sha" ]]; then echo 'MODEL FAILED: no checksum available; set CCO_MODEL_SHA256 in config/.env'; exit 5; fi
echo "Expected: $(echo "scale=3; $exp_size / 1024 / 1024 / 1024" | bc) GiB, sha256 $exp_sha"

# ---- volume and existing file ----
docker volume create --label com.claude-code-offline.project=cco "$vol" >/dev/null 2>&1
chk=$(docker run --rm -v "${vol}:/models:ro" "$image" sh -c "stat -c %s /models/$file 2>/dev/null || echo 0" 2>/dev/null)
have=0
[[ "$chk" =~ ^[0-9]+$ ]] && have="$chk"
skip=0
if (( have == exp_size && force == 0 )); then skip=1; fi

if (( skip )); then
  echo "File already in volume with expected size; skipping download (use --force to re-download)."
else
  free_gb=$(df -h / | tail -1 | awk '{print $4}' | tr -d 'G')
  need_gb=$(echo "scale=1; $exp_size / 1024 / 1024 / 1024 + 1" | bc)
  echo "C: free ${free_gb} GiB; need about ${need_gb} GiB (file plus 1 GiB margin)"
  if (( $(echo "$free_gb < $need_gb" | bc -l) )); then
    echo "MODEL FAILED: not enough free disk space (${free_gb} GiB free, ${need_gb} GiB needed)"; exit 4
  fi
  docker rm -f "$cn" 2>/dev/null >/dev/null
  payload="set -e; curl -fL --retry 5 --retry-delay 5 -C - -sS -o /models/$file.part https://huggingface.co/$repo/resolve/main/${file}?download=true; mv /models/$file.part /models/$file; chown 1000:1000 /models /models/$file; echo DL_DONE"
  r=$(docker run -d --name "$cn" --user 0:0 --label com.claude-code-offline.project=cco -v "${vol}:/models" "$image" bash -c "$payload" 2>/dev/null)
  if [[ $? -ne 0 ]]; then echo "MODEL FAILED: could not start download container"; exit 1; fi
  echo "Download started (container $cn). Progress every 20 s; re-running resumes a partial download."
  sw=$(date +%s)
  while true; do
    st=$(docker inspect -f '{{.State.Running}}' "$cn" 2>/dev/null)
    if [[ "$st" != 'true' ]]; then break; fi
    if (( $(date +%s) - sw > timeout_sec )); then
      docker rm -f "$cn" 2>/dev/null >/dev/null
      echo "MODEL FAILED: timed out after ${timeout_sec}s (partial file kept; re-run to resume)"; exit 1
    fi
    sleep 20
    sz_txt=$(docker exec "$cn" sh -c "stat -c %s /models/$file.part 2>/dev/null || echo 0" 2>/dev/null)
    if [[ "$sz_txt" =~ ^[0-9]+$ ]]; then
      pct=$(echo "scale=1; 100 * $sz_txt / $exp_size" | bc)
      echo "[$(($(date +%s) - sw))s] $(echo "scale=2; $sz_txt / 1024 / 1024 / 1024" | bc) GiB of $(echo "scale=2; $exp_size / 1024 / 1024 / 1024" | bc) GiB (${pct}%)"
    fi
  done
  ec=$(docker inspect -f '{{.State.ExitCode}}' "$cn" 2>/dev/null)
  logs=$(docker logs --tail 20 "$cn" 2>/dev/null)
  docker rm -f "$cn" 2>/dev/null >/dev/null
  if [[ "$ec" != '0' ]]; then echo "MODEL FAILED: download container exited with code $ec
$logs"; exit 1; fi
  echo 'Download finished.'
fi

# ---- verify ----
echo 'Verifying SHA-256 (reads the whole file; about a minute)...'
v=$(docker run --rm -v "${vol}:/models:ro" "$image" sha256sum "/models/$file" 900 2>/dev/null)
if [[ $? -ne 0 ]]; then echo "MODEL FAILED: could not hash the file"; exit 1; fi
actual=$(echo "$v" | awk '{print $1}' | tr 'A-Z' 'a-z')
if [[ "$actual" != "$exp_sha" ]]; then echo "MODEL FAILED: SHA-256 mismatch: expected $exp_sha, got $actual"; exit 1; fi
free=$(df -h / | tail -1 | awk '{print $4}' | tr -d 'G')
echo "MODEL OK file=$file bytes=$exp_size sha256=$actual verified=yes volume=$vol c_free_gb=$free"
exit 0
