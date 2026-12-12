#!/usr/bin/env bash
# test-profile.sh - the real bare file-creation task with and without the active
# engine profile. Usage: bash scripts/mac/test-profile.sh
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"

p=$(get_cco_profile) || { echo 'There is no active profile; run profile-use.sh -Name <profile> first.'; exit 3; }
cur_name=$(echo "$p" | python3 -c "import json,sys; print(json.load(sys.stdin).get('name',''))" 2>/dev/null)
cur_file=$(echo "$p" | python3 -c "import json,sys; print(json.load(sys.stdin).get('model',{}).get('file',''))" 2>/dev/null)
cur_ctx=$(echo "$p" | python3 -c "import json,sys; print(json.load(sys.stdin).get('context',''))" 2>/dev/null)
echo "Active profile: $cur_name (model $cur_file, context $cur_ctx)"

if ! wait_cco_quiet_host 35 300; then exit 4; fi
echo "host: $(get_cco_host_snapshot)"

declare -A res=()
for mode in 'with profile' 'without profile'; do
  echo ''
  echo "=== Bare file-creation task, $mode ==="
  if [[ "$mode" == 'with profile' ]]; then unset CCO_NO_PROFILE; else export CCO_NO_PROFILE=1; fi
  out=$(bash "$SCRIPT_DIR/test-file-creation.sh" --modes bare 2>&1 | tee /dev/stderr)
  unset CCO_NO_PROFILE
  echo "$out" | grep -E '^(Applying engine profile|PROFILE_APPLIED|The profile could not|Files on Windows|Mode bare|.*prompt eval time)' | while IFS= read -r l; do echo "${l%$'\r'}"; done
  secs=-1
  if echo "$out" | grep -qE 'Mode bare: PASS\([0-9]+s\)'; then
    secs=$(echo "$out" | grep -oE 'Mode bare: PASS\([0-9]+s\)' | grep -oE '[0-9]+')
  fi
  res["$mode"]="$secs"
done

echo ''
echo '=== RESULT (seconds for the same task; the 7B model took 87 to 95 s) ==='
echo "with profile:    ${res['with profile']}"
echo "without profile: ${res['without profile']}"
if [[ "${res['with profile']}" -gt 0 && "${res['without profile']}" -gt 0 ]]; then
  echo 'RESULT: PROFILE_TEST=DONE'; exit 0
else
  echo 'RESULT: PROFILE_TEST=FAILED'; exit 1
fi
