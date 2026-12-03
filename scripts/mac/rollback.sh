#!/usr/bin/env bash
# rollback.sh - list or switch the kept snapshot versions of the engine or Claude Code image.
# Usage: bash scripts/mac/rollback.sh --component engine|claude [--list | --version <version>]
# The floating tag (cco-engine:cpu / cco-claude:cli) is pointed at the snapshot of that version; nothing is rebuilt.
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"
source "$SCRIPT_DIR/versions.sh"

component=''
version=''
list=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --component) component="$2"; shift 2 ;;
    --version) version="$2"; shift 2 ;;
    --list) list=1; shift ;;
    *) echo "Unknown option: $1"; exit 3 ;;
  esac
done
if [[ "$component" != 'engine' && "$component" != 'claude' ]]; then echo 'Usage: rollback.sh --component engine|claude [--list | --version <version>]'; exit 3; fi

if ! docker version --format 'server={{.Server.Version}}' >/dev/null 2>&1; then echo 'Docker is not answering.'; exit 2; fi

comp=$(get_cco_component "$component")
eval "$comp"
floating="$floating"
snap_prefix="$snap_prefix"
snap_suffix="$snap_suffix"

cur=$(get_image_version "$component" "$floating")
echo "Component: $component. The floating tag $floating currently holds version: $(if [[ -n "$cur" ]]; then echo "$cur"; else echo 'unknown (image missing?)'; fi)"
snaps=$(get_cco_snapshots "$component")
if [[ -n "$snaps" ]]; then echo "Snapshots kept: $snaps"; else echo 'Snapshots kept: (none)'; fi

if [[ $list -eq 1 || -z "$version" ]]; then
  if [[ $list -eq 0 ]]; then echo 'Give --version <one of the snapshots> to switch.'; fi
  exit 0
fi
if [[ ! "$version" =~ ^[0-9A-Za-z._+-]+$ ]]; then echo 'Invalid version text.'; exit 3; fi
if ! echo "$snaps" | grep -qx "$version"; then echo "No snapshot for version $version."; exit 3; fi

if [[ "$component" == 'engine' ]]; then
  st=$(docker inspect -f '{{.State.Status}}' "$CCO_CONTAINER" 2>/dev/null | tr -d '\n')
  if [[ "$st" == 'running' ]]; then echo 'Note: the engine is running; the change takes effect at its next start (run down.sh first).'; fi
fi
if ! set_cco_floating_tag "$component" "$version"; then echo 'Could not retag the image.'; exit 1; fi
now=$(get_image_version "$component" "$floating")
echo "Now: $floating holds version $now"
if [[ "$now" == "$version" ]]; then echo 'ROLLBACK_OK'; exit 0; else echo 'ROLLBACK_VERIFY_FAILED'; exit 1; fi
