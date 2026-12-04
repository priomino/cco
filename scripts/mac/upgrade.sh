#!/usr/bin/env bash
# upgrade.sh - rebuild a component at the latest release, run the gate tests, roll back automatically if they fail.
# Usage: bash scripts/mac/upgrade.sh --component engine|claude [--skip-gate] [--simulate-failure]
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"
source "$SCRIPT_DIR/versions.sh"

component=''
skip_gate=0
simulate_failure=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --component) component="$2"; shift 2 ;;
    --skip-gate) skip_gate=1; shift ;;
    --simulate-failure) simulate_failure=1; shift ;;
    *) echo "Unknown option: $1"; exit 3 ;;
  esac
done
if [[ "$component" != 'engine' && "$component" != 'claude' ]]; then echo 'Usage: upgrade.sh --component engine|claude [--skip-gate] [--simulate-failure]'; exit 3; fi

if ! bash "$SCRIPT_DIR/validate-config.sh" >/dev/null 2>&1; then
  echo 'The configuration check failed; fix the failures above first.'; exit 1
fi

comp=$(get_cco_component "$component")
eval "$comp"
img="$image"
floating="$floating"
snap_prefix="$snap_prefix"
snap_suffix="$snap_suffix"
regex="$regex"
build_script="$build"
pin_key="$pin_key"

env_file="$CCO_ROOT/config/.env"
declare -A cfg=()
if [[ -f "$env_file" ]]; then
  while IFS= read -r line; do
    if [[ "$line" =~ ^[[:space:]]*([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*=[[:space:]]*([^#[:space:]].*) ]]; then
      cfg["${BASH_REMATCH[1]}"]="${BASH_REMATCH[2]}"
    fi
  done < "$env_file"
fi
pinned="${cfg[$pin_key]:-}"
if [[ -n "$pinned" && "$pinned" != 'latest' ]]; then
  echo "Note: $pin_key is pinned to $pinned in config/.env; the rebuild keeps that version. Edit .env to change it."
fi

old=$(get_image_version "$component" "$floating")
if [[ -z "$old" ]]; then echo "Cannot read the current version of $floating; build it first."; exit 1; fi
echo "Current version: $old"

snaps=$(get_cco_snapshots "$component")
old_snap="${snap_prefix}${old}${snap_suffix}"
if ! echo "$snaps" | grep -qx "$old"; then
  echo "No snapshot tag for the current version yet; creating $old_snap so a rollback is possible."
  docker tag "$floating" "$old_snap" >/dev/null 2>&1
fi

echo "=== Build ($build_script --upgrade) ==="
if ! bash "$SCRIPT_DIR/$build_script" --upgrade >/dev/null 2>&1; then
  echo 'The build failed; the previous image is still in place.'; exit 1
fi
new=$(get_image_version "$component" "$floating")
if [[ -z "$new" ]]; then echo 'Cannot read the new version.'; exit 1; fi
echo "New version: $new"
if [[ "$new" == "$old" && "$simulate_failure" -eq 0 ]]; then
  echo 'Already on the latest release; nothing changed.'; exit 0
fi

echo "=== Gate tests ==="
gate_ok=1
gate_note=''
if [[ "$simulate_failure" -eq 1 ]]; then
  echo 'Simulated failure: skipping the tests and treating the gate as failed.'; gate_ok=1; gate_note='simulated failure'
elif [[ "$skip_gate" -eq 1 ]]; then
  echo 'WARNING: --skip-gate given; the new version is accepted without tests.'; gate_ok=0; gate_note='gate skipped'
elif [[ "$component" == 'engine' ]]; then
  bash "$SCRIPT_DIR/conformance.sh" --repeat 2 >/dev/null 2>&1; a=$?
  bash "$SCRIPT_DIR/test-file-creation.sh" --modes bare >/dev/null 2>&1; b=$?
  if [[ $a -eq 0 && $b -eq 0 ]]; then gate_ok=0; fi
  gate_note="conformance exit $a, file-creation exit $b"
else
  bash "$SCRIPT_DIR/test-claude-entry.sh" >/dev/null 2>&1; a=$?
  bash "$SCRIPT_DIR/test-file-creation.sh" --modes bare >/dev/null 2>&1; b=$?
  if [[ $a -eq 0 && $b -eq 0 ]]; then gate_ok=0; fi
  gate_note="entry test exit $a, file-creation exit $b"
fi
echo "Gate: $(if [[ $gate_ok -eq 0 ]]; then echo PASSED; else echo FAILED; fi) ($gate_note)"

if [[ $gate_ok -eq 0 ]]; then
  log="$CCO_ROOT/docs/01-build-log/upgrades.md"
  if [[ ! -f "$log" ]]; then
    mkdir -p "$(dirname "$log")"
    printf '# Upgrade log\n\nOne line per upgrade made with scripts/mac/upgrade.sh.\n\n' > "$log"
  fi
  printf -- '- %s %s: %s -> %s (%s)\n' "$(date '+%Y-%m-%d')" "$component" "$old" "$new" "$gate_note" >> "$log"
  echo "Logged in docs/01-build-log/upgrades.md"
  echo "UPGRADE_RESULT=UPGRADED component=$component old=$old new=$new"; exit 0
fi

echo "=== Rolling back ==="
if set_cco_floating_tag "$component" "$old"; then
  back=$(get_image_version "$component" "$floating")
  echo "Floating tag $floating now holds version $back (expected $old)."
  if [[ "$back" == "$old" ]]; then
    echo "The failed version's snapshot ($snap_prefix$new$snap_suffix) is kept for inspection; remove it with docker image rm when no longer needed."
    echo "UPGRADE_RESULT=ROLLED_BACK component=$component old=$old new=$new"; exit 1
  fi
fi
echo 'Could not restore the previous snapshot.'; echo "UPGRADE_RESULT=ROLLBACK_FAILED component=$component old=$old new=$new"; exit 1
