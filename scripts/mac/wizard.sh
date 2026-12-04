#!/usr/bin/env bash
# wizard.sh - interactive shell wizard: guides through install, start, stop,
# Claude Code sessions, tests, tuning, upgrade/rollback, session viewing and uninstall
# without running individual scripts by instruction.
# Interactive:   bash scripts/mac/wizard.sh
# Non-interactive:
#   wizard.sh --auto                    # install (if needed) -> start engine -> exit
#   wizard.sh --tests                   # run validate + conformance + file-creation -> exit
#   wizard.sh --upgrade --component engine   # upgrade engine + gate -> exit
#   wizard.sh --upgrade --component claude   # upgrade Claude Code + gate -> exit
#   wizard.sh --rollback-list engine       # list engine snapshots -> exit
#   wizard.sh --rollback-list claude       # list Claude Code snapshots -> exit
#   wizard.sh --session                   # show last Claude Code session -> exit
#   wizard.sh --tune                      # run full tuning queue -> exit (CI/CD)
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"
source "$SCRIPT_DIR/versions.sh"

auto=0
tests=0
upgrade=0
component=''
rollback_list=0
session=0
tune=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --auto) auto=1; shift ;;
    --tests) tests=1; shift ;;
    --upgrade) upgrade=1; shift ;;
    --component) component="$2"; shift 2 ;;
    --rollback-list) rollback_list=1; shift ;;
    --session) session=1; shift ;;
    --tune) tune=1; shift ;;
    *) echo "Unknown option: $1"; exit 3 ;;
  esac
done

# Runs one of the project scripts, printing only result/significant lines unless --show-output.
run_script() {
  local name="$1"; shift
  local show=0
  if [[ "$1" == '--show-output' ]]; then show=1; shift; fi
  local script_args=("$@")
  local full="$SCRIPT_DIR/$name"
  if [[ ! -f "$full" ]]; then echo "Script not found: $full"; return 3; fi
  local out code
  out=$(bash "$full" "${script_args[@]}" 2>&1); code=$?
  if [[ $show -eq 1 ]]; then
    echo "$out"
  else
    echo "$out" | grep -E 'RESULT:|FAIL|ERROR|Summary|SUMMARY|gate:' || true
  fi
  return $code
}

# Snapshot of host/stack state.
test_state() {
  local state_docker=0 state_env=0 state_engine_img=0 state_claude_img=0 state_model=0 state_engine_running=0 state_claude_containers=0
  if docker version --format 'server={{.Server.Version}}' >/dev/null 2>&1; then
    state_docker=1
    state_env=0
    if [[ -f "$CCO_ENV_FILE" ]]; then state_env=1; fi
    declare -A cfg=()
    if [[ -f "$CCO_ENV_FILE" ]]; then
      while IFS= read -r line; do
        if [[ "$line" =~ ^[[:space:]]*([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*=[[:space:]]*([^#[:space:]].*) ]]; then
          cfg["${BASH_REMATCH[1]}"]="${BASH_REMATCH[2]}"
        fi
      done < "$CCO_ENV_FILE"
    fi
    local eimg="${cfg[CCO_ENGINE_IMAGE]:-cco-engine}"
    local cimg="${cfg[CCO_CLAUDE_IMAGE]:-cco-claude}"
    local file="${cfg[CCO_MODEL_FILE]:-Qwen2.5-7B-Instruct-Q4_K_M.gguf}"
    if docker image inspect --format '{{.Id}}' "${eimg}:cpu" >/dev/null 2>&1; then state_engine_img=1; fi
    if docker image inspect --format '{{.Id}}' "${cimg}:cli" >/dev/null 2>&1; then state_claude_img=1; fi
    local sz
    sz=$(docker run --rm -v cco_models:/models:ro "${eimg}:cpu" sh -c "stat -c %s /models/$file 2>/dev/null || echo 0" 2>/dev/null | tr -d '\n')
    if [[ "$sz" =~ ^[0-9]{9,}$ ]]; then state_model=1; fi
    local st
    st=$(docker inspect -f '{{.State.Status}}' "$CCO_CONTAINER" 2>/dev/null | tr -d '\n')
    if [[ "$st" == 'running' ]]; then state_engine_running=1; fi
    local left
    left=$(docker ps -aq --filter name=cco-claude- 2>/dev/null || true)
    if [[ -n "$left" ]]; then state_claude_containers=$(echo "$left" | grep -c .); fi
  fi
  echo "docker=$state_docker env=$state_env engine_img=$state_engine_img claude_img=$state_claude_img model=$state_model engine_running=$state_engine_running claude_containers=$state_claude_containers"
}

show_state() {
  local state="$1"
  local docker env engine_img claude_img model engine_running claude_containers
  docker=$(echo "$state" | sed 's/.*docker=\([0-9]\).*/\1/')
  env=$(echo "$state" | sed 's/.*env=\([0-9]\).*/\1/')
  engine_img=$(echo "$state" | sed 's/.*engine_img=\([0-9]\).*/\1/')
  claude_img=$(echo "$state" | sed 's/.*claude_img=\([0-9]\).*/\1/')
  model=$(echo "$state" | sed 's/.*model=\([0-9]\).*/\1/')
  engine_running=$(echo "$state" | sed 's/.*engine_running=\([0-9]\).*/\1/')
  claude_containers=$(echo "$state" | sed 's/.*claude_containers=\([0-9]\).*/\1/')
  echo ''
  echo '=== Current state ==='
  if [[ $docker -eq 1 ]]; then echo 'Docker          : running'; else echo 'Docker          : NOT running - start Docker Desktop / Rancher Desktop first'; fi
  if [[ $env -eq 1 ]]; then echo "config/.env     : present"; else echo "config/.env     : missing - run Install first"; fi
  if [[ $docker -eq 1 ]]; then
    if [[ $engine_img -eq 1 ]]; then echo 'Engine image    : built'; else echo 'Engine image    : missing - run Install first'; fi
    if [[ $claude_img -eq 1 ]]; then echo 'Claude image    : built'; else echo 'Claude image    : missing - run Install first'; fi
    if [[ $model -eq 1 ]]; then echo 'Model in volume : present'; else echo 'Model in volume : missing - run Install first'; fi
    if [[ $engine_running -eq 1 ]]; then echo 'Engine running  : yes'; else echo 'Engine running  : no'; fi
    if [[ $claude_containers -gt 0 ]]; then echo "Claude sessions : $claude_containers still open"; fi
  fi
  echo '==================='
}

read_mode() {
  local default="$1"
  local m
  while true; do
    read -r -p "Mode (bare / lean / full) [$default]: " m
    if [[ -z "$m" ]]; then echo "$default"; return 0; fi
    m="${m,,}"
    if [[ "$m" == 'bare' || "$m" == 'lean' || "$m" == 'full' ]]; then echo "$m"; return 0; fi
    echo "Unknown mode '$m'. Use bare, lean or full."
  done
}

read_yn() {
  local question="$1"; local default_yes="$2"; local suffix ans
  if [[ "$default_yes" -eq 1 ]]; then suffix=' [Y/n]'; else suffix=' [y/N]'; fi
  while true; do
    read -r -p "$question$suffix: " ans
    if [[ -z "$ans" ]]; then
      if [[ "$default_yes" -eq 1 ]]; then echo 1; else echo 0; fi
      return 0
    fi
    ans="${ans,,}"
    if [[ "$ans" == 'y' || "$ans" == 'yes' ]]; then echo 1; return 0; fi
    if [[ "$ans" == 'n' || "$ans" == 'no' ]]; then echo 0; return 0; fi
    echo 'Please answer yes or no.'
  done
}

menu_install() {
  local state="$1"
  if [[ $(echo "$state" | sed 's/.*docker=\([0-9]\).*/\1/') -eq 1 && $(echo "$state" | sed 's/.*env=\([0-9]\).*/\1/') -eq 0 ]]; then
    echo 'config/.env is missing; it will be created from config/.env.example.'
  fi
  local skip_tests no_cache args=()
  skip_tests=$(read_yn 'Run the end-to-end and conformance tests after install?' 1)
  no_cache=$(read_yn 'Rebuild images without Docker'"'"'s layer cache (slower, clean rebuild)?' 0)
  if [[ $skip_tests -eq 1 ]]; then args+=(--skip-tests); fi
  if [[ $no_cache -eq 1 ]]; then args+=(--no-cache); fi
  echo ''
  echo '=== Install ==='
  run_script 'install.sh' --show-output "${args[@]}"
  read -r -p 'Press Enter to return to the menu.' _
}

menu_start() {
  local state="$1"
  if [[ $(echo "$state" | sed 's/.*engine_img=\([0-9]\).*/\1/') -eq 0 ]]; then
    echo 'Engine image is not built. Run option 1 (Install) first.'; return 0
  fi
  if [[ $(echo "$state" | sed 's/.*model=\([0-9]\).*/\1/') -eq 0 ]]; then
    echo 'Model is not downloaded. Run option 1 (Install) first.'; return 0
  fi
  echo ''
  echo '=== Start the engine ==='
  run_script 'up.sh' --show-output
  read -r -p 'Press Enter to return to the menu.' _
}

menu_stop() {
  local state="$1"
  if [[ $(echo "$state" | sed 's/.*engine_running=\([0-9]\).*/\1/') -eq 0 ]]; then
    echo 'The engine is not running (or Docker is not answering).'; return 0
  fi
  echo ''
  echo '=== Stop the engine ==='
  run_script 'down.sh' --show-output
  read -r -p 'Press Enter to return to the menu.' _
}

menu_claude() {
  local state="$1"
  if [[ $(echo "$state" | sed 's/.*docker=\([0-9]\).*/\1/') -eq 0 ]]; then echo 'Docker is not running.'; return 0; fi
  if [[ $(echo "$state" | sed 's/.*claude_img=\([0-9]\).*/\1/') -eq 0 ]]; then echo 'Claude image is not built. Run option 1 (Install) first.'; return 0; fi
  if [[ $(echo "$state" | sed 's/.*model=\([0-9]\).*/\1/') -eq 0 ]]; then echo 'Model is not downloaded. Run option 1 (Install) first.'; return 0; fi
  if [[ $(echo "$state" | sed 's/.*engine_running=\([0-9]\).*/\1/') -eq 0 ]]; then
    local start
    start=$(read_yn 'The engine is not running. Start it first?' 1)
    if [[ $start -eq 1 ]]; then menu_start "$state"; state=$(test_state); fi
    if [[ $(echo "$state" | sed 's/.*engine_running=\([0-9]\).*/\1/') -eq 0 ]]; then echo 'Engine is not running; cannot start Claude Code.'; return 0; fi
  fi
  local proj mode keep prompt args=()
  read -r -p 'Project folder (default: current folder): ' proj
  if [[ -z "$proj" ]]; then proj="$(pwd)"; fi
  proj="${proj#\"}"; proj="${proj%\"}"
  mode=$(read_mode 'bare')
  keep=$(read_yn 'Keep the engine running after Claude Code exits?' 0)
  read -r -p 'Optional one-shot prompt (leave blank for an interactive session): ' prompt
  args=(--mode "$mode")
  if [[ $keep -eq 1 ]]; then args+=(--keep-engine); fi
  if [[ -n "$prompt" ]]; then args+=(--prompt "$prompt"); fi
  echo ''
  echo "=== Claude Code on '$proj' (mode $mode) ==="
  run_script 'claude.sh' --show-output "$proj" "${args[@]}"
  read -r -p 'Press Enter to return to the menu.' _
}

menu_tests() {
  local choices_names=('validate-config.sh' 'conformance.sh' 'test-file-creation.sh' 'test-claude-entry.sh' 'verify-offline.sh')
  local choices_labels=('Validate configuration' 'Tool-calling conformance test' 'File-creation test' 'End-to-end Claude Code entry test' 'Offline verification')
  local c idx
  while true; do
    echo ''
    echo '=== Tests ==='
    local i=0
    while [[ $i -lt ${#choices_names[@]} ]]; do echo " $((i+1))) ${choices_labels[$i]}"; i=$((i+1)); done
    echo ' 0) Back to main menu'
    read -r -p 'Choose a test: ' c
    if [[ "$c" == '0' ]]; then return 0; fi
    if [[ ! "$c" =~ ^[0-9]+$ ]] || [[ $c -lt 1 || $c -gt ${#choices_names[@]} ]]; then echo 'Invalid choice.'; continue; fi
    idx=$((c-1))
    echo ''
    echo "=== ${choices_labels[$idx]} ==="
    run_script "${choices_names[$idx]}" --show-output
    read -r -p 'Press Enter to return to the tests menu.' _
  done
}

menu_tuning() {
  local choices_names=('tune-report.sh' 'probe-sparse.sh' 'catalog-probe.sh' 'tune-queue.sh' 'tune-candidate.sh')
  local choices_labels=('Show the tuning report' 'Probe sparse / small candidate models' 'Probe the Hugging Face catalogue' 'Run the tuning queue' 'Test one candidate model')
  local c idx extra_args=()
  while true; do
    echo ''
    echo '=== Model tuning ==='
    local i=0
    while [[ $i -lt ${#choices_names[@]} ]]; do echo " $((i+1))) ${choices_labels[$i]}"; i=$((i+1)); done
    echo ' 0) Back to main menu'
    read -r -p 'Choose a tuning task: ' c
    if [[ "$c" == '0' ]]; then return 0; fi
    if [[ ! "$c" =~ ^[0-9]+$ ]] || [[ $c -lt 1 || $c -gt ${#choices_names[@]} ]]; then echo 'Invalid choice.'; continue; fi
    idx=$((c-1))
    extra_args=()
    if [[ "${choices_names[$idx]}" == 'tune-queue.sh' ]]; then
      local q m
      read -r -p 'Queue file (default: config/tune-queue.txt): ' q
      if [[ -n "$q" ]]; then extra_args+=(--queue "$q"); fi
      read -r -p 'Max candidates to test (0 = all, default 0): ' m
      if [[ "$m" =~ ^[0-9]+$ && $m -gt 0 ]]; then extra_args+=(--max "$m"); fi
    elif [[ "${choices_names[$idx]}" == 'tune-candidate.sh' ]]; then
      local repo file v
      read -r -p 'Repository (owner/name on Hugging Face): ' repo
      read -r -p 'GGUF file name: ' file
      if [[ -z "$repo" || -z "$file" ]]; then echo 'Repository and file are required.'; continue; fi
      extra_args+=(--repo "$repo" --file "$file")
      read -r -p 'Variants (comma separated, default base,tb12,kv8_ctx16,ngram_simple): ' v
      if [[ -n "$v" ]]; then extra_args+=(--variants "$v"); fi
    elif [[ "${choices_names[$idx]}" == 'catalog-probe.sh' ]]; then
      local seed
      read -r -p 'Seed file (default: config/catalog-seed.txt): ' seed
      if [[ -n "$seed" ]]; then extra_args+=(--seed "$seed"); fi
    elif [[ "${choices_names[$idx]}" == 'probe-sparse.sh' ]]; then
      local search
      read -r -p 'Search terms (semicolon separated, default built-in list): ' search
      if [[ -n "$search" ]]; then extra_args+=(--search "$search"); fi
    fi
    echo ''
    echo "=== ${choices_labels[$idx]} ==="
    run_script "${choices_names[$idx]}" --show-output "${extra_args[@]}"
    read -r -p 'Press Enter to return to the tuning menu.' _
  done
}

menu_upgrade() {
  local choices_names=('engine' 'claude' 'engine-list' 'claude-list')
  local choices_labels=('Upgrade the engine' 'Upgrade Claude Code' 'List engine snapshot versions' 'List Claude Code snapshot versions')
  local c idx
  while true; do
    echo ''
    echo '=== Upgrade / rollback ==='
    local i=0
    while [[ $i -lt ${#choices_names[@]} ]]; do echo " $((i+1))) ${choices_labels[$i]}"; i=$((i+1)); done
    echo ' 0) Back to main menu'
    read -r -p 'Choose an upgrade task: ' c
    if [[ "$c" == '0' ]]; then return 0; fi
    if [[ ! "$c" =~ ^[0-9]+$ ]] || [[ $c -lt 1 || $c -gt ${#choices_names[@]} ]]; then echo 'Invalid choice.'; continue; fi
    idx=$((c-1))
    if [[ "${choices_names[$idx]}" == *-list ]]; then
      local comp
      if [[ "${choices_names[$idx]}" == engine-list ]]; then comp='engine'; else comp='claude'; fi
      echo ''
      run_script 'rollback.sh' --show-output --component "$comp" --list
    else
      local comp skip sim args=()
      if [[ "${choices_names[$idx]}" == 'engine' ]]; then comp='engine'; else comp='claude'; fi
      skip=$(read_yn 'Skip the gate tests?' 0)
      sim=$(read_yn 'Simulate a failure (to exercise rollback)?' 0)
      args+=(--component "$comp")
      if [[ $skip -eq 1 ]]; then args+=(--skip-gate); fi
      if [[ $sim -eq 1 ]]; then args+=(--simulate-failure); fi
      echo ''
      echo "=== Upgrade $comp ==="
      run_script 'upgrade.sh' --show-output "${args[@]}"
    fi
    read -r -p 'Press Enter to return to the upgrade menu.' _
  done
}

menu_automatic() {
  echo ''
  echo '=== Automatic mode (install -> start -> ready) ==='
  local state
  state=$(test_state)
  show_state "$state"
  if [[ $(echo "$state" | sed 's/.*docker=\([0-9]\).*/\1/') -eq 0 ]]; then
    echo 'Docker is not running. Start Docker Desktop / Rancher Desktop, then re-run automatic mode.'
    read -r -p 'Press Enter to return to the menu.' _
    return 0
  fi
  local need_install=0
  if [[ $(echo "$state" | sed 's/.*env=\([0-9]\).*/\1/') -eq 0 || $(echo "$state" | sed 's/.*engine_img=\([0-9]\).*/\1/') -eq 0 || $(echo "$state" | sed 's/.*claude_img=\([0-9]\).*/\1/') -eq 0 || $(echo "$state" | sed 's/.*model=\([0-9]\).*/\1/') -eq 0 ]]; then need_install=1; fi
  if [[ $need_install -eq 1 ]]; then
    echo 'Missing pieces detected; running install (tests skipped, cache kept).'
    run_script 'install.sh' --show-output --skip-tests
    if [[ $? -ne 0 ]]; then echo 'Install failed; automatic mode stopped.'; read -r -p 'Press Enter to return to the menu.' _; return 0; fi
    state=$(test_state)
  else
    echo 'Stack already installed; skipping install.'
  fi
  if [[ $(echo "$state" | sed 's/.*engine_running=\([0-9]\).*/\1/') -eq 0 ]]; then
    echo 'Starting the engine...'
    run_script 'up.sh' --show-output
    if [[ $? -ne 0 && $? -ne 4 ]]; then echo 'Engine did not become healthy; automatic mode stopped.'; read -r -p 'Press Enter to return to the menu.' _; return 0; fi
    state=$(test_state)
  else
    echo 'Engine is already running; skipping start.'
  fi
  show_state "$state"
  if [[ $(echo "$state" | sed 's/.*engine_running=\([0-9]\).*/\1/') -eq 1 ]]; then
    echo 'Automatic setup complete. The engine is running and ready.'
    echo 'To start Claude Code on a project, choose option 4 (Run Claude Code on a project).'
  else
    echo 'Automatic setup finished but the engine is not running.'
  fi
  read -r -p 'Press Enter to return to the menu.' _
}

menu_auto_tune() {
  echo ''
  echo '=== Automatic tuning queue (runs config/tune-queue.txt end-to-end) ==='
  local state
  state=$(test_state)
  show_state "$state"
  if [[ $(echo "$state" | sed 's/.*docker=\([0-9]\).*/\1/') -eq 0 ]]; then
    echo 'Docker is not running. Start Docker Desktop / Rancher Desktop first.'; read -r -p 'Press Enter to return.' _; return 0
  fi
  if [[ $(echo "$state" | sed 's/.*env=\([0-9]\).*/\1/') -eq 0 ]]; then echo 'config/.env missing; run option 1 (Install) first.'; read -r -p 'Press Enter to return.' _; return 0; fi
  if [[ $(echo "$state" | sed 's/.*engine_img=\([0-9]\).*/\1/') -eq 0 ]]; then echo 'Engine image not built; run option 1 (Install) first.'; read -r -p 'Press Enter to return.' _; return 0; fi
  if [[ $(echo "$state" | sed 's/.*model=\([0-9]\).*/\1/') -eq 0 ]]; then echo 'Model not downloaded; run option 1 (Install) first.'; read -r -p 'Press Enter to return.' _; return 0; fi
  echo 'Running full tuning queue (may take an hour or more). Engine will restart between candidates.'
  run_script 'tune-queue.sh' --show-output
  read -r -p 'Press Enter to return to the menu.' _
}

menu_session() {
  echo ''
  echo '=== Show last Claude Code session ==='
  local sessions max args=()
  read -r -p 'How many sessions to show (default 1): ' sessions
  read -r -p 'Max lines per session (default 80): ' max
  if [[ "$sessions" =~ ^[0-9]+$ ]]; then args+=(--sessions "$sessions"); fi
  if [[ "$max" =~ ^[0-9]+$ ]]; then args+=(--max-lines "$max"); fi
  run_script 'show-last-session.sh' --show-output "${args[@]}"
  read -r -p 'Press Enter to return to the menu.' _
}

menu_uninstall() {
  echo ''
  echo '=== Uninstall ==='
  echo 'This removes containers, network and volumes created by this project.'
  echo 'Other containers and images are left alone.'
  local rm_model rm_config args=()
  rm_model=$(read_yn 'Also remove the model volume (multi-GB to re-download)?' 0)
  rm_config=$(read_yn 'Also delete config/.env (including the engine password)?' 0)
  if [[ $rm_model -eq 1 ]]; then args+=(--remove-model); fi
  if [[ $rm_config -eq 1 ]]; then args+=(--remove-config); fi
  echo ''
  run_script 'uninstall.sh' --show-output "${args[@]}"
  read -r -p 'Press Enter to return to the menu.' _
}

# Non-interactive dispatch (CI/CD and testing). Prints RESULT lines and exits.
if [[ $auto -eq 1 || $tests -eq 1 || $upgrade -eq 1 || $rollback_list -eq 1 || $session -eq 1 || $tune -eq 1 ]]; then
  state=$(test_state)
  show_state "$state"
  if [[ $auto -eq 1 ]]; then
    need_install=0
    if [[ $(echo "$state" | sed 's/.*env=\([0-9]\).*/\1/') -eq 0 || $(echo "$state" | sed 's/.*engine_img=\([0-9]\).*/\1/') -eq 0 || $(echo "$state" | sed 's/.*claude_img=\([0-9]\).*/\1/') -eq 0 || $(echo "$state" | sed 's/.*model=\([0-9]\).*/\1/') -eq 0 ]]; then need_install=1; fi
    if [[ $need_install -eq 1 ]]; then
      echo 'Missing pieces detected; running install (tests skipped, cache kept).'
      run_script 'install.sh' --skip-tests
      if [[ $? -ne 0 ]]; then echo 'RESULT: WIZARD_AUTO=FAILED STEP=install'; exit 1; fi
      state=$(test_state)
    else
      echo 'Stack already installed; skipping install.'
    fi
    if [[ $(echo "$state" | sed 's/.*engine_running=\([0-9]\).*/\1/') -eq 0 ]]; then
      echo 'Starting the engine...'
      run_script 'up.sh'
      if [[ $? -ne 0 && $? -ne 4 ]]; then echo 'RESULT: WIZARD_AUTO=FAILED STEP=start'; exit 1; fi
      state=$(test_state)
    else
      echo 'Engine is already running; skipping start.'
    fi
    if [[ $(echo "$state" | sed 's/.*engine_running=\([0-9]\).*/\1/') -eq 1 ]]; then echo 'RESULT: WIZARD_AUTO=OK'; exit 0; fi
    echo 'RESULT: WIZARD_AUTO=FAILED STEP=start'; exit 1
  fi
  if [[ $tests -eq 1 ]]; then
    rc=0
    fails=()
    for t in validate-config.sh conformance.sh test-file-creation.sh; do
      run_script "$t"; rc=$?
      if [[ $rc -ne 0 ]]; then fails+=("$t($rc)"); fi
    done
    if [[ ${#fails[@]} -gt 0 ]]; then echo "RESULT: WIZARD_TESTS=FAILED $(echo "${fails[*]}" | tr ' ' ',')"; exit 1; fi
    echo 'RESULT: WIZARD_TESTS=OK'; exit 0
  fi
  if [[ $upgrade -eq 1 ]]; then
    if [[ -z "$component" ]]; then echo 'RESULT: WIZARD_UPGRADE=FAILED REASON=component required'; exit 2; fi
    echo "Upgrading $component with gate tests..."
    run_script 'upgrade.sh' --component "$component"
    if [[ $? -eq 0 ]]; then echo "RESULT: WIZARD_UPGRADE=OK COMPONENT=$component"; exit 0; fi
    echo "RESULT: WIZARD_UPGRADE=FAILED COMPONENT=$component EXIT=$?"; exit 1
  fi
  if [[ $rollback_list -eq 1 ]]; then
    if [[ -z "$component" ]]; then echo 'RESULT: WIZARD_ROLLBACK_LIST=FAILED REASON=component required'; exit 2; fi
    run_script 'rollback.sh' --component "$component" --list
    if [[ $? -eq 0 ]]; then echo 'RESULT: WIZARD_ROLLBACK_LIST=OK'; exit 0; fi
    echo "RESULT: WIZARD_ROLLBACK_LIST=FAILED COMPONENT=$component EXIT=$?"; exit 1
  fi
  if [[ $session -eq 1 ]]; then
    run_script 'show-last-session.sh'
    if [[ $? -eq 0 ]]; then echo 'RESULT: WIZARD_SESSION=OK'; exit 0; fi
    echo "RESULT: WIZARD_SESSION=FAILED EXIT=$?"; exit 1
  fi
  if [[ $tune -eq 1 ]]; then
    if ! docker version --format 'server={{.Server.Version}}' >/dev/null 2>&1; then
      echo 'Docker is not running. Start Docker Desktop / Rancher Desktop, then run --tune again.'
      echo 'RESULT: WIZARD_TUNE=FAILED REASON=docker_down'; exit 2
    fi
    echo 'Running full tuning queue (may take several hours). Engine will restart between candidates.'
    run_script 'tune-queue.sh'
    if [[ $? -eq 0 ]]; then echo 'RESULT: WIZARD_TUNE=OK'; exit 0; fi
    echo "RESULT: WIZARD_TUNE=FAILED EXIT=$?"; exit 1
  fi
fi

# ---------------- main loop ----------------
while true; do
  state=$(test_state)
  show_state "$state"
  echo ''
  echo '=== Claude Code Offline - wizard ==='
  echo ' 1) Install / set up the stack'
  echo ' 2) Start the engine'
  echo ' 3) Stop the engine'
  echo ' 4) Run Claude Code on a project'
  echo ' 5) Tests (validate, conformance, file creation, entry, offline)'
  echo ' 6) Model tuning (report, probe, queue, candidate)'
  echo ' 7) Upgrade / rollback engine or Claude Code'
  echo ' 8) Automatic setup (install -> start -> ready)'
  echo ' 9) Show last Claude Code session'
  echo ' 10) Uninstall'
  echo ' 11) Tune all candidates (automatic)'
  echo ' 0) Exit'
  read -r -p 'Choose an option: ' choice
  case "$choice" in
    1) menu_install "$state" ;;
    2) menu_start "$state" ;;
    3) menu_stop "$state" ;;
    4) menu_claude "$state" ;;
    5) menu_tests ;;
    6) menu_tuning ;;
    7) menu_upgrade ;;
    8) menu_automatic ;;
    9) menu_session ;;
    10) menu_uninstall ;;
    11) menu_auto_tune ;;
    0) echo 'Goodbye.'; exit 0 ;;
    *) echo "Invalid option '$choice'. Choose 0-11." ;;
  esac
done
