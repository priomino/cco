#!/usr/bin/env bash
# profile-use.sh - activate an engine profile: download its model if needed,
# point config/.env at it, copy it to config/profile.json.
# Usage: bash scripts/mac/profile-use.sh -List
#        bash scripts/mac/profile-use.sh -Name fast-4b-32k [--remove-old]
#        bash scripts/mac/profile-use.sh -Clear
# --remove-old deletes the previously configured model file from the model
# volume (only when it differs from the profile's model).
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"
source "$SCRIPT_DIR/versions.sh"

name=''
list=0
clear=0
remove_old=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    -List) list=1; shift ;;
    -Name) name="$2"; shift 2 ;;
    -Clear) clear=1; shift ;;
    --remove-old) remove_old=1; shift ;;
    *) echo "Unknown argument: $1"; exit 3 ;;
  esac
done

dir="$CCO_ROOT/config/profiles"
active="$CCO_ROOT/config/profile.json"

set_env_key() {
  local key="$1" value="$2" raw line
  if [[ -f "$CCO_ENV_FILE" ]]; then raw=$(cat "$CCO_ENV_FILE"); else raw=''; fi
  line="$key=$value"
  # Remove any existing line for this key (grep -v returns 1 when no match, which is fine)
  if [[ -n "$raw" ]]; then
    raw=$(echo "$raw" | grep -vE "^[[:space:]]*${key}[[:space:]]*=" || true)
  fi
  # Append the new line at the end
  {
    if [[ -n "$raw" ]]; then echo "$raw"; fi
    echo "$line"
  } > "$CCO_ENV_FILE"
}

if (( clear )); then
  if [[ -f "$active" ]]; then rm -f "$active"; echo 'Active profile removed: the engine runs with its default settings.'; else echo 'No active profile.'; fi
  exit 0
fi

if (( list )) || [[ -z "$name" ]]; then
  cur=$(get_cco_profile) || true
  cur_name=''
  if [[ -n "$cur" ]]; then cur_name=$(echo "$cur" | python3 -c "import json,sys; print(json.load(sys.stdin).get('name',''))" 2>/dev/null); fi
  echo "Active profile: ${cur_name:-(none)}"
  for f in "$dir"/*.json; do
    [[ -f "$f" ]] || continue
    p=$(python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print(d.get('name',''), d.get('description',''))" "$f" 2>/dev/null)
    printf '  %-14s %s\n' "$(basename "$f" .json)" "$p"
  done
  exit 0
fi

if ! [[ "$name" =~ ^[A-Za-z0-9._-]+$ ]]; then echo 'Invalid profile name.'; exit 3; fi
src="$dir/$name.json"
if [[ ! -f "$src" ]]; then echo "No such profile: $src (use -List)"; exit 3; fi

file=$(python3 -c "import json,sys; print(json.load(open(sys.argv[1]))['model']['file'])" "$src")
repo=$(python3 -c "import json,sys; print(json.load(open(sys.argv[1]))['model']['repo'])" "$src")
ctx=$(python3 -c "import json,sys; print(json.load(open(sys.argv[1]))['context'])" "$src")

if ! [[ "$file" =~ ^[A-Za-z0-9._-]+\.gguf$ ]] || ! [[ "$repo" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || (( ctx < 2048 )); then
  echo 'The profile is invalid (model file, repository or context).'; exit 3
fi

cfg=$(load_cco_cfg)
declare -A ccfg=()
while IFS='=' read -r k v; do ccfg["$k"]="$v"; done < <(echo "$cfg")
img="${ccfg[CCO_ENGINE_IMAGE]:-cco-engine}"
old_file="${ccfg[CCO_MODEL_FILE]:-Qwen2.5-7B-Instruct-Q4_K_M.gguf}"

if ! docker version --format 'server={{.Server.Version}}' >/dev/null 2>&1; then echo 'Docker is not answering.'; exit 2; fi

section "Model $file"
have=$(docker run --rm -v cco_models:/models:ro "${img}:cpu" sh -c "stat -c %s /models/$file 2>/dev/null || echo 0" 2>/dev/null)
sz=0
[[ "$have" =~ ^[0-9]+$ ]] && sz="$have"
if (( sz > 104857600 )); then
  echo "Already in the model volume ($(echo "scale=2; $sz / 1024 / 1024" | bc) GB)."
else
  echo "Downloading $file ..."
  bash "$SCRIPT_DIR/fetch-model.sh" --repo "$repo" --file "$file"
  if (( $? != 0 )); then echo 'The model download failed; nothing was changed.'; exit 1; fi
fi

section 'Configuration'
set_env_key CCO_MODEL_REPO "$repo"
set_env_key CCO_MODEL_FILE "$file"
set_env_key CCO_MODEL_SHA256 ''
set_env_key CCO_ENGINE_CONTEXT "$ctx"
cp "$src" "$active"
echo "config/.env: CCO_MODEL_FILE=$file, CCO_ENGINE_CONTEXT=$ctx; active profile: $name"

if (( remove_old )) && [[ "$old_file" != "$file" ]]; then
  docker run --rm --user 0:0 -v cco_models:/models "${img}:cpu" rm -f "/models/$old_file" >/dev/null 2>&1
  ls_out=$(docker run --rm -v cco_models:/models:ro "${img}:cpu" ls /models 2>/dev/null | tr '\n' ' ')
  echo "Old model removal: done. Files in the volume: $ls_out"
elif [[ "$old_file" != "$file" ]]; then
  echo "The previous model ($old_file) is still in the volume; add --remove-old to delete it."
fi
echo "Done. Start the engine with up.sh or claude.sh; the profile is applied after it starts."
exit 0
