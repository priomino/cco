#!/usr/bin/env bash
# claude.sh (v4) - one-command entry point: starts the engine if needed, then opens Claude Code on a project folder.
# Usage: bash scripts/mac/claude.sh [project] [--mode bare|lean|full] [--prompt "<text>"] [--keep-engine]
#          [--add-dir <folder> ...] [--add-dir-ro <folder> ...] [--env-var KEY=VALUE ...]
#          [--no-project-config] [--trust-project-config] [--dry-run]
#          [--claude-args "<flags>"] [--claude-args-file <file>]
#   no --prompt : interactive Claude Code in this terminal;  --prompt : non-interactive (claude -p), prints answer and exits
#   Claude Code flags: --claude-args "<flags>" or --claude-args-file <JSON array file>
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"

here="$SCRIPT_DIR"
u8=1  # UTF-8 without BOM is default in bash

# ---- parse arguments ----
project=''
prompt=''
mode=''
keep_engine=0
stop_engine_on_exit=0
add_dirs=()
add_dir_ros=()
env_vars=()
claude_args=''
claude_args_file=''
no_project_config=0
trust_project_config=0
dry_run=0
extra=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --mode) mode="$2"; shift 2 ;;
    --prompt) prompt="$2"; shift 2 ;;
    --keep-engine) keep_engine=1; shift ;;
    --stop-engine-on-exit) stop_engine_on_exit=1; shift ;;
    --add-dir) add_dirs+=("$2"); shift 2 ;;
    --add-dir-ro) add_dir_ros+=("$2"); shift 2 ;;
    --env-var) env_vars+=("$2"); shift 2 ;;
    --claude-args) claude_args="$2"; shift 2 ;;
    --claude-args-file) claude_args_file="$2"; shift 2 ;;
    --no-project-config) no_project_config=1; shift ;;
    --trust-project-config) trust_project_config=1; shift ;;
    --dry-run) dry_run=1; shift ;;
    --) shift; while [[ $# -gt 0 ]]; do extra+=("$1"); shift; done ;;
    -*|--*) echo "Unknown option: $1"; exit 3 ;;
    *) project="$1"; shift ;;
  esac
done

# ---- resolve project folder ----
if [[ -z "$project" ]]; then project="$(pwd)"; fi
if [[ ! -d "$project" ]]; then echo "Folder not found: $project"; exit 3; fi
project=$(cd "$project" && pwd)

# ---- load config/.env ----
declare -A cfg=()
if [[ -f "$CCO_ENV_FILE" ]]; then
  while IFS= read -r line; do
    if [[ "$line" =~ ^[[:space:]]*([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*=[[:space:]]*([^#[:space:]].*) ]]; then
      cfg["${BASH_REMATCH[1]}"]="${BASH_REMATCH[2]}"
    fi
  done < "$CCO_ENV_FILE"
fi
img="${cfg[CCO_CLAUDE_IMAGE]:-cco-claude}"
file="${cfg[CCO_MODEL_FILE]:-Qwen2.5-7B-Instruct-Q4_K_M.gguf}"
model="${file%.gguf}"

# ---- project file .cco.json ----
pc=''
pc_file="$project/.cco.json"
allow_risky=1
if [[ $no_project_config -eq 0 && -f "$pc_file" ]]; then
  if ! pc=$(python3 -c "import json,sys; print(json.load(open('$pc_file')))" 2>/dev/null); then
    echo ".cco.json is not valid JSON and is ignored."
    pc=''
  fi
fi

# Parse .cco.json keys with python
pc_mode=''
pc_claude_args=''
pc_append=''
pc_dirs=''
pc_vol='shared'
declare -A env_map=()
pc_unknown=()
pc_risky_keys=()

if [[ -n "$pc" ]]; then
  # Extract keys via python
  pc_keys=$(python3 -c "
import json
d=json.load(open('$pc_file'))
for k in d:
    print(k)
" 2>/dev/null)
  for k in $pc_keys; do
    case "$k" in
      mode|claude_args|env|add_dirs|append_system_prompt|config_volume) ;;
      *) pc_unknown+=("$k") ;;
    esac
    case "$k" in
      claude_args|env|add_dirs|append_system_prompt) pc_risky_keys+=("$k") ;;
    esac
  done

  if [[ ${#pc_unknown[@]} -gt 0 ]]; then
    echo ".cco.json: unknown key(s) (ignored): ${pc_unknown[*]}"
  fi

  if [[ ${#pc_risky_keys[@]} -gt 0 ]]; then
    # compute sha256 of file for approval
    pc_hash=$(shasum -a 256 "$pc_file" | awk '{print $1}')
    apf="$CCO_ROOT/config/approved-projects.json"
    # load approved projects
    declare -A approved=()
    if [[ -f "$apf" ]]; then
      while IFS='=' read -r k v; do approved["$k"]="$v"; done < <(python3 -c "
import json
try:
    d=json.load(open('$apf'))
    for k,v in d.items(): print(f'{k}={v}')
except: pass
" 2>/dev/null)
    fi

    proj_lower=$(echo "$project" | tr 'A-Z' 'a-z')
    if [[ "${approved[$proj_lower]}" != "$pc_hash" ]]; then
      echo "The project file $pc_file asks for: ${pc_risky_keys[*]}"
      if [[ -n "${pc_claude_args:-}" ]]; then echo "  Claude Code arguments: $pc_claude_args"; fi
      if [[ -n "${pc_dirs:-}" ]]; then echo "  extra folders from your PC: $pc_dirs"; fi
      if [[ $dry_run -eq 1 ]]; then
        echo '(dry run: a real run would ask for your approval here)'
      elif [[ $trust_project_config -eq 1 ]]; then
        approved["$proj_lower"]="$pc_hash"
        python3 -c "
import json
d=json.load(open('$apf')) if __import__('os').path.exists('$apf') else {}
d['$proj_lower']='$pc_hash'
json.dump(d, open('$apf','w'))
" 2>/dev/null
      elif [[ -n "$prompt" ]]; then
        echo 'Non-interactive run: these settings are ignored (use --trust-project-config to accept them).'
        allow_risky=0
      else
        read -r -p "Use these settings for this project? Type YES to approve (remembered until the file changes): " ans
        if [[ "$ans" == "YES" ]]; then
          approved["$proj_lower"]="$pc_hash"
          python3 -c "
import json
d=json.load(open('$apf')) if __import__('os').path.exists('$apf') else {}
d['$proj_lower']='$pc_hash'
json.dump(d, open('$apf','w'))
" 2>/dev/null
        else
          echo 'Ignored.'
          allow_risky=0
        fi
      fi
    fi
  fi

  if [[ -n "$pc" ]]; then
    pc_mode=$(python3 -c "import json; d=json.load(open('$pc_file')); print(d.get('mode',''))" 2>/dev/null)
    if [[ $allow_risky -eq 1 ]]; then
      pc_claude_args=$(python3 -c "import json; d=json.load(open('$pc_file')); print(' '.join(d.get('claude_args',[])))" 2>/dev/null)
      pc_append=$(python3 -c "import json; d=json.load(open('$pc_file')); print(d.get('append_system_prompt',''))" 2>/dev/null)
      pc_vol=$(python3 -c "import json; d=json.load(open('$pc_file')); print(d.get('config_volume','shared'))" 2>/dev/null)
      if [[ -n "$pc_append" ]]; then pc_append="$pc_append"; fi
      # parse add_dirs
      pc_dirs_json=$(python3 -c "import json; d=json.load(open('$pc_file')); print(json.dumps(d.get('add_dirs',[])))" 2>/dev/null)
      pc_env_json=$(python3 -c "import json; d=json.load(open('$pc_file')); print(json.dumps(d.get('env',{})))" 2>/dev/null)
      # parse env vars from json
      while IFS='=' read -r ek ev; do env_map["$ek"]="$ev"; done < <(python3 -c "
import json
d=json.load(open('$pc_file'))
for k,v in d.get('env',{}).items(): print(f'{k}={v}')
" 2>/dev/null)
    fi
  fi
fi

# ---- mode ----
if [[ -z "$mode" ]]; then
  if [[ -n "$pc_mode" ]]; then mode="$pc_mode"
  elif [[ -n "${cfg[CCO_CLAUDE_MODE]:-}" ]]; then mode="${cfg[CCO_CLAUDE_MODE]}"
  else mode='bare'; fi
fi
if [[ "$mode" != 'bare' && "$mode" != 'lean' && "$mode" != 'full' ]]; then
  echo "Unknown mode '$mode' (use bare, lean or full)."; exit 3
fi

env_file="$CCO_ROOT/docker/claude/claude.env"
mode_file="$CCO_ROOT/docker/claude/mode-$mode.env"
if [[ ! -f "$mode_file" ]]; then echo "Mode file not found: $mode_file"; exit 3; fi

# context from profile
pctx=$(get_cco_profile_context)
ctx_arg="-e CLAUDE_CODE_MAX_CONTEXT_TOKENS=$([[ $pctx -gt 0 ]] && echo "$pctx" || echo 32768) "

append_bare="You work in /workspace. Create new files with the Bash tool (for example cat > name <<'EOF' ... EOF) and change existing files with the Edit tool. Never only print file contents in your answer: save them, then tell the user the file path."
append_lean="You work in /workspace. To create a new file you MUST call the Write tool, and to change an existing file you MUST call the Edit tool. Never only print file contents in your answer. After saving, tell the user the file path."
case "$mode" in
  bare) mode_append="$append_bare"; first_msg='about a minute' ;;
  lean) mode_append="$append_lean"; first_msg='about two minutes' ;;
  *) mode_append=''; first_msg='many minutes' ;;
esac

append_text="$(echo -e "${mode_append} ${pc_append}")"
append_text="${append_text#"${append_text%%[![:space:]]*}"}"; append_text="${append_text%"${append_text##*[![:space:]]}"}"

# ---- environment variables ----
protected='ANTHROPIC_BASE_URL ANTHROPIC_AUTH_TOKEN ANTHROPIC_API_KEY CLAUDE_CONFIG_DIR CLAUDE_CODE_SIMPLE CLAUDE_CODE_MAX_CONTEXT_TOKENS'
for kv in "${env_vars[@]}"; do
  i=${kv%%*=}; v=${kv#*=}
  if [[ ${#i} -lt 1 ]]; then echo "Invalid -EnvVar '$kv' (use KEY=VALUE)."; exit 3; fi
  env_map["$i"]="$v"
done
for k in "${!env_map[@]}"; do
  if ! [[ "$k" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then echo "Invalid environment variable name '$k'."; exit 3; fi
  for p in $protected; do [[ "$k" == "$p" ]] && { echo "The environment variable $k is protected and cannot be overridden."; exit 3; }; done
  if [[ "${env_map[$k]}" == *$'\n'* ]]; then echo "The value of $k contains a line break."; exit 3; fi
done

# ---- extra folders ----
dirs=()
for d in "${pc_dirs[@]:-}"; do
  [[ -z "$d" ]] && continue
  ro=0
  # pc_dirs elements may be strings or JSON objects; handle simply here
  dirs+=("$d:0")
done
for d in "${add_dirs[@]}"; do dirs+=("$d:0"); done
for d in "${add_dir_ros[@]}"; do dirs+=("$d:1"); done

mounts=''
claude_dir_args=()
idx=0
for dentry in "${dirs[@]}"; do
  dpath="${dentry%:*}"; dro="${dentry##*:}"
  rp=$(cd "$dpath" 2>/dev/null && pwd || echo '')
  if [[ -z "$rp" ]]; then echo "Folder not found: $dpath"; exit 3; fi
  idx=$((idx+1))
  ro_flag=''
  [[ "$dro" == "1" ]] && ro_flag=',readonly'
  mounts+="--mount type=bind,source=$rp,target=/mnt/add/$idx$ro_flag "
  claude_dir_args+=(--add-dir "/mnt/add/$idx")
done

# ---- Claude Code arguments ----
ca=()
[[ -n "$prompt" ]] && ca+=(-p "$prompt")
if [[ "$mode" == 'lean' ]]; then ca+=(--tools Bash,Read,Edit,Write); fi
if [[ -n "$append_text" ]]; then ca+=(--append-system-prompt "$append_text"); fi
for x in "${claude_dir_args[@]}"; do ca+=("$x"); done
[[ -n "$prompt" ]] && ca+=(--permission-mode acceptEdits --max-turns 12)
for x in $pc_claude_args; do ca+=("$x"); done
for x in "${extra[@]}"; do ca+=("$x"); done

# warnings about flags
help_file="$CCO_ROOT/build/params/claude.help"
declare -A known=()
if [[ -f "$help_file" ]]; then
  while IFS= read -r flag; do known["$flag"]=1; done < <(grep -oE '--[A-Za-z][A-Za-z0-9-]*' "$help_file" | tr 'A-Z' 'a-z' | sort -u)
fi
needs_net='--chrome --cloud --desktop --ide --remote-control --teleport --plugin-url --from-pr'
for x in "${pc_claude_args[@]:-}" "${extra[@]}"; do
  if [[ "$x" == --* ]]; then
    name="${x%%=*}"; name=$(echo "$name" | tr 'A-Z' 'a-z')
    net=0
    for n in $needs_net; do [[ "$name" == "$n" ]] && net=1; done
    if (( net )); then echo "Note: $name needs the internet or your desktop; it is expected not to work in the offline container."
    elif [[ ${#known[@]} -gt 0 && -z "${known[$name]:-}" ]]; then echo "Note: $name does not appear in 'claude --help' (inventory in build/params); it is passed on anyway."; fi
  fi
done

# ---- config directory from host project ----
# Claude Code config (settings, MCP servers, permissions) lives on the host
# project folder so changes take effect immediately - no image rebuild needed.
if [[ ! -d "$project/.claude" ]]; then
  mkdir -p "$project/.claude"
  echo "Created $project/.claude for Claude Code config."
fi
claude_cfg_mount="--mount \"type=bind,source=$project/.claude,target=/home/cco/.claude-cfg\" "

# ---- dry run ----
if [[ $dry_run -eq 1 ]]; then
  echo "PROJECT=$project"
  echo "MODE=$mode"
  echo "CONFIG_VOLUME=$project/.claude"
  echo "MOUNTS=$mounts"
  echo "ENV_KEYS=${!env_map[*]}"
  echo "CONTEXT_ARG=$ctx_arg"
  python3 -c "import json; print('CLAUDE_ARGS_JSON=' + json.dumps(${ca[@]:-[]}))" 2>/dev/null || echo 'CLAUDE_ARGS_JSON=[]'
  exit 0
fi

# ---- engine, key, container ----
echo "Project folder: $project   Mode: $mode"
if ! docker version --format 'server={{.Server.Version}}' >/dev/null 2>&1; then
  echo 'Docker is not answering. Start Docker Desktop and try again.'; exit 2
fi
if ! docker image inspect --format '{{.Id}}' "${img}:cli" >/dev/null 2>&1; then
  echo "Image ${img}:cli not found; run build-claude.sh first."; exit 3
fi
echo "Host memory: $(mem)"
if ! ensure_cco_engine 300; then
  echo 'The engine is not ready; see the messages above.'; exit 1
fi
key=$(get_cco_key)
if [[ -z "$key" ]]; then echo 'Could not read the engine API key.'; exit 1; fi
if [[ -n "$prompt" ]]; then echo "Running non-interactively (mode $mode)."
else echo "Starting Claude Code (mode $mode). The first message of a session needs $first_msg of prompt processing when the engine was just started; later ones reuse the cache."
fi

# Start the MCP bridge (on cco_net + cco_bridge) so Claude Code inside cco_net
# can reach the host agent on the Windows host via http://mcp-bridge:8765/mcp.
bridge='cco-mcp-bridge'
existing=$(docker ps -aq --filter "name=^${bridge}$" 2>/dev/null)
if [[ -n "$existing" ]]; then docker rm -f "$existing" >/dev/null 2>&1; fi
if ! docker create -it --name "$bridge" --network cco_net --network cco_bridge --add-host host.docker.internal:host-gateway "${img}:cli" \
  python3 /home/cco/.local/bin/mcp_bridge.py --listen :8765 --upstream host.docker.internal:8765 >/dev/null 2>&1; then
  echo "Could not create the MCP bridge container."; exit 1
fi
if ! docker start "$bridge" >/dev/null 2>&1; then
  echo "Could not start the MCP bridge container."; exit 1
fi
echo "MCP bridge started on cco_net."

name="cco-claude-$(openssl rand -hex 4)"
tty=''
[[ -z "$prompt" ]] && tty='-it'

user_env_arg=''
uef=''
if [[ ${#env_map[@]} -gt 0 ]]; then
  uef=$(mktemp -t cco-env.XXXXXX)
  for k in "${!env_map[@]}"; do echo "$k=${env_map[$k]}"; done > "$uef"
  user_env_arg="--env-file \"$uef\""
fi

create_args="create $tty --name $name --network cco_net --workdir /workspace "
create_args+="--mount \"type=bind,source=$project,target=/workspace\" "
create_args+="$claude_cfg_mount"
create_args+="$mounts "
create_args+="--mount \"type=bind,source=$project/.claude.json,target=/workspace/.claude.json\" "
create_args+="--add-host host.docker.internal:host-gateway "
create_args+="--env-file \"$env_file\" --env-file \"$mode_file\" $user_env_arg "
create_args+="-e ANTHROPIC_BASE_URL=http://engine:8888 $ctx_arg "
create_args+="-e ANTHROPIC_MODEL=$model -e ANTHROPIC_DEFAULT_HAIKU_MODEL=$model -e ANTHROPIC_DEFAULT_SONNET_MODEL=$model -e ANTHROPIC_DEFAULT_OPUS_MODEL=$model -e CLAUDE_CODE_SUBAGENT_MODEL=$model "
create_args+="--mcp-config /workspace/.claude.json "
create_args+="--label com.claude-code-offline.project=cco ${img}:cli cco-claude-entry"

if ! docker $create_args >/dev/null 2>&1; then
  echo "Could not create the Claude Code container."; exit 1
fi

kf=$(mktemp -t cco-key.XXXXXX)
af=$(mktemp -t cco-args.XXXXXX)
echo -n "$key" > "$kf"
printf '%s\0' "${ca[@]}" > "$af"
if ! docker cp "$kf" "${name}:/tmp/cco-engine-key" >/dev/null 2>&1; then
  echo "Could not copy the key into the container."; docker rm -f "$name" 2>/dev/null; exit 1
fi
if ! docker cp "$af" "${name}:/tmp/cco-claude-args" >/dev/null 2>&1; then
  echo "Could not copy the arguments into the container."; docker rm -f "$name" 2>/dev/null; exit 1
fi
rm -f "$kf" "$af"

rc=1
if [[ -n "$prompt" ]]; then
  docker start -a "$name" 2>&1 | grep -v 'unrecognized_model' || true
  rc=$?
else
  docker start -ai "$name"
  rc=$?
fi

docker rm -f "$name" 2>/dev/null >/dev/null
if [[ $keep_engine -eq 1 ]]; then
  echo 'Engine kept running (--keep-engine, about 7 GiB of memory). Stop it with down.sh.'
else
  others=$(docker ps -q --filter name=cco-claude- 2>/dev/null)
  if [[ -n "$others" ]]; then
    echo 'Another Claude Code session is still running, so the engine is left running.'
  else
    echo 'Claude Code has exited; stopping the engine (use --keep-engine to keep it warm next time).'
    stop_cco_engine
  fi
fi
exit $rc
