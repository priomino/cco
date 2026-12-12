#!/usr/bin/env bash
# versions.sh - helpers for upgrade.sh and rollback.sh. Source after common.sh.
set -u

load_cco_cfg() {
  local cfg_file="$CCO_ENV_FILE" line k v
  declare -A cfg=()
  if [[ -f "$cfg_file" ]]; then
    while IFS= read -r line; do
      if [[ "$line" =~ ^[[:space:]]*([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*=[[:space:]]*([^#[:space:]].*) ]]; then
        k="${BASH_REMATCH[1]}"; v="${BASH_REMATCH[2]}"
        echo "$k=$v"
      fi
    done < "$cfg_file"
  fi
}

# Describes an upgradable component.
get_cco_component() {
  local name="$1"
  local cfg
  cfg=$(load_cco_cfg)
  declare -A ccfg=()
  while IFS='=' read -r k v; do ccfg["$k"]="$v"; done < <(echo "$cfg")

  if [[ "$name" == 'engine' ]]; then
    local img="${ccfg[CCO_ENGINE_IMAGE]:-cco-engine}"
    echo "name=engine"
    echo "image=$img"
    echo "floating=${img}:cpu"
    echo "snap_prefix=${img}:"
    echo "snap_suffix=-cpu"
    echo "regex=unsloth-([0-9][0-9A-Za-z._+-]*?)\.dist-info"
    echo "build=build-engine.sh"
    echo "pin_key=CCO_UNSLOTH_VERSION"
  else
    local img="${ccfg[CCO_CLAUDE_IMAGE]:-cco-claude}"
    echo "name=claude"
    echo "image=$img"
    echo "floating=${img}:cli"
    echo "snap_prefix=${img}:"
    echo "snap_suffix="
    echo "regex=claude=\D*([0-9]+\.[0-9]+\.[0-9]+)"
    echo "build=build-claude.sh"
    echo "pin_key=CCO_CLAUDE_VERSION"
  fi
}

# Reads the version recorded inside an image.
get_image_version() {
  local comp_name="$1"; local tag="$2"
  local r out
  r=$(docker run --rm "$tag" cat /home/cco/.cco-versions 2>/dev/null)
  if [[ $? -eq 0 && -n "$r" ]]; then
    # Need the regex for this component - re-fetch
    local comp
    comp=$(get_cco_component "$comp_name")
    local regex
    regex=$(echo "$comp" | grep '^regex=' | cut -d= -f2-)
    out=$(echo "$r" | grep -oE "$regex" | head -1 | sed -E "s/$regex/\1/")
    if [[ -n "$out" ]]; then echo "$out"; return 0; fi
  fi
  return 1
}

# Versions for which a snapshot tag exists.
get_cco_snapshots() {
  local comp_name="$1"
  local comp
  comp=$(get_cco_component "$comp_name")
  local img snap_prefix snap_suffix
  img=$(echo "$comp" | grep '^image=' | cut -d= -f2-)
  snap_prefix=$(echo "$comp" | grep '^snap_prefix=' | cut -d= -f2-)
  snap_suffix=$(echo "$comp" | grep '^snap_suffix=' | cut -d= -f2-)
  local min_len
  min_len=$(( ${#snap_prefix} + ${#snap_suffix} ))
  local r out=()
  r=$(docker images --format '{{.Repository}}:{{.Tag}}' "$img" 2>/dev/null)
  while IFS= read -r t; do
    t="${t// /}"
    [[ -z "$t" ]] && continue
    [[ "$t" == "$snap_prefix"* && "$t" == *"$snap_suffix" && ${#t} -gt $min_len ]] || continue
    local v="${t#$snap_prefix}"
    v="${v%$snap_suffix}"
    [[ "$v" =~ ^[0-9] ]] && out+=("$v")
  done <<< "$r"
  printf '%s\n' "${out[@]}" | sort -u
}

# Points the floating tag at the snapshot of a version. Returns 0 or 1.
set_cco_floating_tag() {
  local comp_name="$1"; local version="$2"
  local comp
  comp=$(get_cco_component "$comp_name")
  local snap_prefix snap_suffix floating
  snap_prefix=$(echo "$comp" | grep '^snap_prefix=' | cut -d= -f2-)
  snap_suffix=$(echo "$comp" | grep '^snap_suffix=' | cut -d= -f2-)
  floating=$(echo "$comp" | grep '^floating=' | cut -d= -f2-)
  local snap="${snap_prefix}${version}${snap_suffix}"
  if ! docker image inspect --format '{{.Id}}' "$snap" >/dev/null 2>&1; then return 1; fi
  docker tag "$snap" "$floating" >/dev/null 2>&1
}
