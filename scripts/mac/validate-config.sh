#!/usr/bin/env bash
# validate-config.sh - check configuration, repository files, Docker state and safety settings.
# Usage: bash scripts/mac/validate-config.sh [--deep]
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"

deep=0
[[ $# -ge 1 && "$1" == '--deep' ]] && deep=1

n_ok=0; n_warn=0; n_fail=0
res() { local level="$1" name="$2" detail="${3:-}"; case "$level" in OK) n_ok=$((n_ok+1));; WARN) n_warn=$((n_warn+1));; *) n_fail=$((n_fail+1));; esac; printf '%-5s %-40s %s\n' "$level" "$name" "$detail"; }

section 'Repository files'
must=('docker/compose.yaml' 'docker/engine/Dockerfile' 'docker/claude/Dockerfile' 'docker/claude/entrypoint.sh'
  'docker/claude/claude.env' 'docker/claude/mode-bare.env' 'docker/claude/mode-lean.env' 'docker/claude/mode-full.env'
  'config/.env.example' 'scripts/mac/common.sh' 'scripts/mac/claude.sh' 'scripts/mac/up.sh' 'scripts/mac/down.sh'
  'scripts/mac/build-engine.sh' 'scripts/mac/build-claude.sh' 'scripts/mac/download-model.sh')
missing=()
for m in "${must[@]}"; do [[ -f "$CCO_ROOT/$m" ]] || missing+=("$m"); done
if (( ${#missing[@]} == 0 )); then res OK 'repository files' "${#must[@]} present"; else for m in "${missing[@]}"; do res FAIL "file $m" 'missing'; done; fi

section 'Configuration (config/.env)'
if [[ ! -f "$CCO_ENV_FILE" ]]; then res WARN 'config/.env' 'missing; build scripts create it from .env.example'; fi
declare -A cfg=()
if [[ -f "$CCO_ENV_FILE" ]]; then
  while IFS= read -r line; do
    if [[ "$line" =~ ^[[:space:]]*([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*=[[:space:]]*([^#[:space:]].*) ]]; then
      cfg["${BASH_REMATCH[1]}"]="${BASH_REMATCH[2]}"
    fi
  done < "$CCO_ENV_FILE"
fi
known=('COMPOSE_PROJECT_NAME' 'CCO_ENGINE_PROFILE' 'CCO_DIAG_PORT' 'CCO_UNSLOTH_VERSION' 'CCO_UNSLOTH_INSTALLER_SHA256'
  'CCO_ENGINE_PYTHON' 'CCO_ENGINE_IMAGE' 'CCO_MODEL_REPO' 'CCO_MODEL_FILE' 'CCO_MODEL_SHA256' 'CCO_ENGINE_CONTEXT'
  'CCO_ENGINE_TEMPERATURE' 'CCO_CLAUDE_VERSION' 'CCO_CLAUDE_IMAGE' 'CCO_CLAUDE_MODE' 'CCO_STUDIO_PASSWORD')
for k in "${!cfg[@]}"; do
  found=0
  for kn in "${known[@]}"; do [[ "$k" == "$kn" ]] && found=1; done
  (( found )) || res WARN "$k" 'unknown key (typo?)'
done

rules=(
  'COMPOSE_PROJECT_NAME ^[a-z0-9][a-z0-9_-]*$ lowercase letters, digits, - and _'
  'CCO_ENGINE_PROFILE ^(cpu|igpu)$ cpu or igpu'
  'CCO_UNSLOTH_VERSION ^(latest|[0-9]{4}\.[0-9]+\.[0-9]+)$ latest or a release such as 2026.9.14'
  'CCO_UNSLOTH_INSTALLER_SHA256 ^([0-9a-fA-F]{64})?$ empty or 64 hex characters'
  'CCO_ENGINE_PYTHON ^3\.[0-9]+$ a Python version such as 3.12'
  'CCO_ENGINE_IMAGE ^[a-z0-9][a-z0-9._/-]*$ a lowercase image name'
  'CCO_MODEL_REPO ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ owner/repository on Hugging Face'
  'CCO_MODEL_FILE ^[A-Za-z0-9._-]+\.gguf$ a .gguf file name'
  'CCO_MODEL_SHA256 ^([0-9a-fA-F]{64})?$ empty or 64 hex characters'
  'CCO_CLAUDE_VERSION ^(latest|[0-9]+\.[0-9]+\.[0-9]+)$ latest or a version such as 2.1.295'
  'CCO_CLAUDE_IMAGE ^[a-z0-9][a-z0-9._/-]*$ a lowercase image name'
  'CCO_CLAUDE_MODE ^(bare|lean|full)$ bare, lean or full'
)
for rule in "${rules[@]}"; do
  k="${rule%% *}"; rest="${rule#* }"; re="${rest%% *}"; hint="${rest#* }"
  if [[ -z "${cfg[$k]:-}" ]]; then res OK "$k" '(not set; default applies)'; continue; fi
  if [[ "${cfg[$k]}" =~ $re ]]; then res OK "$k" "${cfg[$k]}"; else res FAIL "$k" "'${cfg[$k]}' is invalid: $hint"; fi
done

if [[ "${cfg[CCO_ENGINE_PROFILE]:-}" == 'igpu' ]]; then res WARN 'CCO_ENGINE_PROFILE=igpu' 'the igpu profile is not available in this version'; fi
if [[ -n "${cfg[CCO_ENGINE_CONTEXT]:-}" ]]; then
  v="${cfg[CCO_ENGINE_CONTEXT]}"
  if ! [[ "$v" =~ ^[0-9]+$ ]] || (( v < 2048 )); then res FAIL 'CCO_ENGINE_CONTEXT' "'$v' must be a number of at least 2048"
  elif (( v > 32768 )); then res WARN 'CCO_ENGINE_CONTEXT' "$v is above the model's native 32768 window"
  else res OK 'CCO_ENGINE_CONTEXT' "$v"; fi
fi
if [[ -n "${cfg[CCO_ENGINE_TEMPERATURE]:-}" ]]; then
  v="${cfg[CCO_ENGINE_TEMPERATURE]}"
  if ! [[ "$v" =~ ^[0-9]+(\.[0-9]+)?$ ]] || (( $(echo "$v < 0" | bc -l) )) || (( $(echo "$v > 2" | bc -l) )); then
    res FAIL 'CCO_ENGINE_TEMPERATURE' "'$v' must be between 0 and 2"
  else res OK 'CCO_ENGINE_TEMPERATURE' "$v"; fi
fi
if [[ -n "${cfg[CCO_DIAG_PORT]:-}" ]]; then
  v="${cfg[CCO_DIAG_PORT]}"
  if ! [[ "$v" =~ ^[0-9]+$ ]] || (( v < 1 || v > 65535 )); then res FAIL 'CCO_DIAG_PORT' 'must be a port number'
  else res OK 'CCO_DIAG_PORT' "$v"; fi
fi
if [[ -n "${cfg[CCO_STUDIO_PASSWORD]:-}" ]]; then res OK 'CCO_STUDIO_PASSWORD' 'set (not shown)'; else res FAIL 'CCO_STUDIO_PASSWORD' 'missing; compose needs it'; fi

section 'Safety settings'
gi="$CCO_ROOT/.gitignore"
if [[ -f "$gi" ]] && grep -qE '^\s*(\.env|config/\.env)\s*$' "$gi"; then res OK '.env is git-ignored' ''; else res FAIL '.env is git-ignored' 'add ".env" to .gitignore'; fi
if [[ -f "$gi" ]] && grep -qE '^\s*models/\s*$' "$gi"; then res OK 'models/ is git-ignored' ''; else res WARN 'models/ is git-ignored' 'add "models/" and "*.gguf" to .gitignore'; fi
cy="$CCO_ROOT/docker/compose.yaml"
if [[ -f "$cy" ]]; then
  ct=$(cat "$cy")
  if echo "$ct" | grep -qE '^\s+internal:\s*true'; then res OK 'network cco_net is internal' ''; else res FAIL 'network cco_net is internal' 'internal: true missing in compose.yaml'; fi
  if echo "$ct" | grep -qE '^\s+ports:'; then res FAIL 'no published ports' 'compose.yaml publishes a port'; else res OK 'no published ports' ''; fi
  if echo "$ct" | grep -q 'healthcheck:'; then res OK 'engine health check present' ''; else res WARN 'engine health check present' 'missing'; fi
  if echo "$ct" | grep -q '--disable-tools'; then res OK 'server-side tools disabled' ''; else res FAIL 'server-side tools disabled' '--disable-tools missing in compose.yaml'; fi
fi

section 'Docker, images and model'
docker_ok=0
if docker version --format 'server={{.Server.Version}}' >/dev/null 2>&1; then
  dv=$(docker version --format 'server={{.Server.Version}}' 2>/dev/null)
  res OK 'Docker daemon' "$dv"; docker_ok=1
else
  res FAIL 'Docker daemon' 'not answering (start Docker Desktop)'; docker_ok=0
fi
if (( docker_ok )); then
  eimg="${cfg[CCO_ENGINE_IMAGE]:-cco-engine}"
  cimg="${cfg[CCO_CLAUDE_IMAGE]:-cco-claude}"
  file="${cfg[CCO_MODEL_FILE]:-Qwen2.5-7B-Instruct-Q4_K_M.gguf}"
  engine_ok=0
  if docker image inspect --format '{{.Id}}' "${eimg}:cpu" >/dev/null 2>&1; then res OK "image ${eimg}:cpu" ''; engine_ok=1; else res WARN "image ${eimg}:cpu" 'missing; run build-engine.sh'; fi
  if docker image inspect --format '{{.Id}}' "${cimg}:cli" >/dev/null 2>&1; then res OK "image ${cimg}:cli" ''; else res WARN "image ${cimg}:cli" 'missing; run build-claude.sh'; fi
  if (( engine_ok )); then
    sz=$(docker run --rm -v cco_models:/models:ro "${eimg}:cpu" stat -c '%s' "/models/$file" 2>/dev/null)
    if [[ "$sz" =~ ^[0-9]{9,}$ ]]; then res OK 'model file in volume cco_models' "$file, $((sz / 1024 / 1024 / 1024)) GiB"; else res WARN 'model file in volume cco_models' "$file not found; run download-model.sh"; fi
  fi
  x=$(compose config -q 60)
  if [[ $? -eq 0 ]]; then res OK 'compose configuration' 'valid'; else res FAIL 'compose configuration' 'invalid'; fi
fi

section 'Resources'
free_c=$(df -h / | tail -1 | awk '{print $4}' | tr -d 'G')
free_commit=$(get_cco_free_ram_gib)
if (( $(echo "$free_c < 5" | bc -l) )); then res FAIL 'free disk on /' "${free_c} GiB (a rebuild or model download needs more)"
elif (( $(echo "$free_c < 10" | bc -l) )); then res WARN 'free disk on /' "${free_c} GiB (upgrades keep old images)"
else res OK 'free disk on /' "${free_c} GiB"; fi
if (( $(echo "$free_commit < 9" | bc -l) )); then res WARN 'free RAM' "${free_commit} GiB (the engine needs about 9 GiB while loading)"
else res OK 'free RAM' "${free_commit} GiB"; fi

if (( deep )); then
  section 'Deep: model checksum'
  repo="${cfg[CCO_MODEL_REPO]:-bartowski/Qwen2.5-7B-Instruct-GGUF}"
  file="${cfg[CCO_MODEL_FILE]:-Qwen2.5-7B-Instruct-Q4_K_M.gguf}"
  eimg="${cfg[CCO_ENGINE_IMAGE]:-cco-engine}"
  exp=''
  if tree=$(curl -s --max-time 30 "https://huggingface.co/api/models/$repo/tree/main" 2>/dev/null); then
    entry=$(echo "$tree" | python3 -c "import json,sys; d=json.load(sys.stdin); f='$file'; print(next((e.get('lfs',{}).get('oid','') for e in d if e.get('path')==f),''))" 2>/dev/null)
    exp="${entry,,}"
  fi
  if [[ -n "${cfg[CCO_MODEL_SHA256]:-}" ]]; then exp="${cfg[CCO_MODEL_SHA256],,}"; fi
  if [[ -z "$exp" ]]; then res WARN 'model checksum' 'no expected checksum available (offline?); skipped'
  else
    x=$(docker run --rm -v cco_models:/models:ro "${eimg}:cpu" sha256sum "/models/$file" 900 2>/dev/null)
    act=$(echo "$x" | awk '{print $1}')
    if [[ "$act" == "$exp" ]]; then res OK 'model checksum' 'matches'; else res FAIL 'model checksum' "expected $exp, got $act"; fi
  fi
fi

echo ""
echo "SUMMARY: ok=$n_ok warnings=$n_warn failures=$n_fail"
if (( n_fail == 0 )); then echo 'RESULT: CONFIG_VALID=YES'; exit 0; else echo 'RESULT: CONFIG_VALID=NO'; exit 1; fi
