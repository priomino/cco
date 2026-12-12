#!/usr/bin/env bash
# uninstall.sh - remove this project's containers, network, volumes and images. Nothing else is touched (no prune).
# Usage: bash scripts/mac/uninstall.sh [--yes] [--remove-model] [--remove-config]
#   --remove-model  also deletes the model volume cco_models (a multi-GB download to get back)
#   --remove-config also deletes config/.env (including the generated engine password)
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"

yes=0
remove_model=0
remove_config=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --yes) yes=1; shift ;;
    --remove-model) remove_model=1; shift ;;
    --remove-config) remove_config=1; shift ;;
    *) echo "Unknown option: $1"; exit 3 ;;
  esac
done

if ! docker version --format 'server={{.Server.Version}}' >/dev/null 2>&1; then echo 'Docker is not answering; nothing was changed.'; echo "RESULT: UNINSTALL_RESULT=DOCKER_DOWN EXIT=2"; exit 2; fi

env_file="$CCO_ROOT/config/.env"
declare -A cfg=()
if [[ -f "$env_file" ]]; then
  while IFS= read -r line; do
    if [[ "$line" =~ ^[[:space:]]*([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*=[[:space:]]*([^#[:space:]].*) ]]; then
      cfg["${BASH_REMATCH[1]}"]="${BASH_REMATCH[2]}"
    fi
  done < "$env_file"
fi
eimg="${cfg[CCO_ENGINE_IMAGE]:-cco-engine}"
cimg="${cfg[CCO_CLAUDE_IMAGE]:-cco-claude}"

echo '=== What will be removed ==='
containers=$(docker ps -a --format '{{.Names}}' 2>/dev/null | grep '^cco-' || true)
networks=$(docker network ls --format '{{.Name}}' 2>/dev/null | grep '^cco_net$' || true)
want_vols='cco_claude_home cco_workspace'
if [[ $remove_model -eq 1 ]]; then want_vols="$want_vols cco_models"; fi
volumes=$(docker volume ls -q 2>/dev/null | while read -r v; do for w in $want_vols; do if [[ "$v" == "$w" ]]; then echo "$v"; break; fi; done; done || true)
imgs=$(docker images --format '{{.Repository}}:{{.Tag}}' 2>/dev/null | grep -E "^${eimg}:|^${cimg}:" || true)
image_ids=$(echo "$imgs" | awk '{print $3}' | sort -u)
echo "Containers : $(if [[ -n "$containers" ]]; then echo "$containers"; else echo '(none)'; fi)"
echo "Network    : $(if [[ -n "$networks" ]]; then echo "$networks"; else echo '(none)'; fi)"
echo "Volumes    : $(if [[ -n "$volumes" ]]; then echo "$volumes"; else echo '(none)'; fi)$([[ $remove_model -eq 0 ]] && echo '   (cco_models is kept; add --remove-model to delete it)')"
echo "Images     : $(if [[ -n "$imgs" ]]; then echo "$imgs" | awk '{print $1}' | tr '\n' ' '; else echo '(none)'; fi)"
echo "Config     : $([[ $remove_config -eq 1 ]] && echo 'config/.env will be deleted' || echo 'config/.env is kept')"
if [[ $yes -eq 0 ]]; then
  read -r -p 'Type YES to remove these items: ' ans
  if [[ "$ans" != 'YES' ]]; then echo 'Cancelled; nothing was changed.'; echo "RESULT: UNINSTALL_RESULT=CANCELLED EXIT=1"; exit 1; fi
fi

echo '=== Removing ==='
for c in $containers; do echo "container $c"; docker rm -f "$c" >/dev/null 2>&1; done
for n in $networks; do echo "network $n"; docker network rm "$n" >/dev/null 2>&1; done
for v in $volumes; do echo "volume $v"; docker volume rm "$v" >/dev/null 2>&1; done
for i in $image_ids; do echo "image $i"; docker rmi -f "$i" >/dev/null 2>&1; done
if [[ $remove_config -eq 1 && -f "$env_file" ]]; then rm -f "$env_file"; echo 'config/.env deleted'; fi

echo '=== Check ==='
left_c=$(docker ps -a --format '{{.Names}}' 2>/dev/null | grep -c '^cco-' || true)
left_v=$(docker volume ls -q 2>/dev/null | while read -r v; do for w in $want_vols; do if [[ "$v" == "$w" ]]; then echo "$v"; break; fi; done; done | wc -l)
left_i=$(docker images --format '{{.Repository}}' 2>/dev/null | grep -E "^${eimg}$|^${cimg}$" | wc -l)
echo "Left over: containers=$left_c volumes=$left_v images=$left_i"
free_gb=$(df -g "$CCO_ROOT" 2>/dev/null | awk 'NR==2{print $4}')
echo "Free disk: ${free_gb:-?} GiB (Docker's disk image does not shrink by itself)"
if [[ "$left_c" -eq 0 && "$left_v" -eq 0 && "$left_i" -eq 0 ]]; then echo "RESULT: UNINSTALL_RESULT=OK EXIT=0"; exit 0; else echo "RESULT: UNINSTALL_RESULT=INCOMPLETE EXIT=1"; exit 1; fi
