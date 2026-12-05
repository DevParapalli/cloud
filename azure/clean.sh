#!/usr/bin/env bash
# Finds and removes everything that sandbox.sh and foundry.sh can leave behind:
#   1. Resource groups named in the config (RG, FOUNDRY_RG), with all contents
#   2. Resource groups and resources with the tag managed-by=<MANAGED_BY>
#   3. A soft-deleted Foundry resource named FOUNDRY_NAME (purged)
#   4. The exported Foundry files in this shell (FOUNDRY_OUT_DIR)
# Shows the full list first. Deletes only after you type "delete".
# Written for Azure Cloud Shell (bash). See azure/README.md.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source-path=SCRIPTDIR source=lib.sh
source "$here/lib.sh"

usage() {
  cat <<'EOF'
Usage: clean.sh [--dry-run] [--yes]

  --dry-run   Show what would be deleted. Delete nothing
  --yes       Do not ask for confirmation

The script reads azure/azure.env. To use a different file, set AZURE_CONFIG.
EOF
}

dry_run=0
yes=""
for arg in "$@"; do
  case "$arg" in
    --dry-run) dry_run=1 ;;
    --yes) yes=--yes ;;
    -h | --help) usage; exit 0 ;;
    *) usage >&2; die "unknown option: $arg" ;;
  esac
done

require_tools
load_common_config
FOUNDRY_OUT_DIR="${FOUNDRY_OUT_DIR:-${TMPDIR:-/tmp}/foundry-${FOUNDRY_NAME:-}}"

# ── Find ──────────────────────────────────────────────────────────────────────

declare -A group_set=()
groups=()
add_group() {
  [[ -n "$1" && -z "${group_set[${1,,}]:-}" ]] || return 0
  group_set[${1,,}]=1
  groups+=("$1")
}

# 1. Groups named in the config, if they exist.
for name in "${RG:-}" "${FOUNDRY_RG:-}"; do
  [[ -n "$name" ]] || continue
  if [[ "$(az group exists --name "$name")" == true ]]; then
    add_group "$name"
  fi
done

# 2. Groups with the tag.
while IFS= read -r name; do
  add_group "$name"
done < <(az group list --tag "managed-by=$MANAGED_BY" --query '[].name' -o tsv)

# 2. Tagged resources outside those groups.
resources=()
while IFS=$'\t' read -r id group; do
  [[ -n "$id" ]] || continue
  [[ -n "${group_set[${group,,}]:-}" ]] && continue
  resources+=("$id")
done < <(az resource list --tag "managed-by=$MANAGED_BY" --query '[].[id, resourceGroup]' -o tsv)

# 3. Soft-deleted Foundry resource. It is listed now if it exists; it is also
# checked again after the groups are deleted, because deleting a group
# soft-deletes the Foundry resource in it.
find_deleted_foundry() {
  [[ -n "${FOUNDRY_NAME:-}" ]] || return 0
  az cognitiveservices account list-deleted -o json 2>/dev/null |
    jq -r --arg n "$FOUNDRY_NAME" '.[] | select(.name == $n) | [.name, .location, (.id | capture("resourceGroups/(?<g>[^/]+)").g)] | @tsv'
}
deleted_foundry="$(find_deleted_foundry)"

# 4. Local files.
local_files=""
[[ -e "$FOUNDRY_OUT_DIR" ]] && local_files="$FOUNDRY_OUT_DIR"

# ── Show ──────────────────────────────────────────────────────────────────────

total=0
printf 'Subscription: %s\n' "$(az account show --query name -o tsv)"
printf '\nResource groups (deleted with all their contents):\n'
for g in "${groups[@]}"; do
  printf '  %s\n' "$g"
  az resource list --resource-group "$g" --query '[].[type, name]' -o tsv |
    awk -F '\t' '{ printf "      %-50s %s\n", $1, $2 }'
  total=$((total + 1))
done
(( ${#groups[@]} > 0 )) || printf '  (none)\n'

printf '\nTagged resources in other groups:\n'
for id in "${resources[@]}"; do
  printf '  %s\n' "$id"
  total=$((total + 1))
done
(( ${#resources[@]} > 0 )) || printf '  (none)\n'

printf '\nSoft-deleted Foundry resource (purged):\n'
if [[ -n "$deleted_foundry" ]]; then
  printf '  %s\n' "$(cut -f 1 <<<"$deleted_foundry")"
  total=$((total + 1))
elif [[ -n "${FOUNDRY_NAME:-}" ]]; then
  printf '  (none now; checked again after the groups are deleted)\n'
else
  printf '  (none)\n'
fi

printf '\nLocal files:\n'
if [[ -n "$local_files" ]]; then
  printf '  %s\n' "$local_files"
  total=$((total + 1))
else
  printf '  (none)\n'
fi
printf '\n'

if (( dry_run )); then
  log "dry run: nothing deleted"
  exit 0
fi
if (( total == 0 )) && [[ -z "${FOUNDRY_NAME:-}" ]]; then
  log "nothing to delete"
  exit 0
fi

confirm_word delete "$yes"

# ── Delete ────────────────────────────────────────────────────────────────────

if (( ${#resources[@]} > 0 )); then
  log "deleting ${#resources[@]} tagged resource(s)"
  az resource delete --ids "${resources[@]}" -o none || warn "some tagged resources were not deleted"
fi

for g in "${groups[@]}"; do
  log "deleting resource group $g"
  az group delete --name "$g" --yes -o none || warn "resource group $g was not deleted"
done

purge_foundry() {
  local name location group
  while IFS=$'\t' read -r name location group; do
    [[ -n "$name" ]] || continue
    log "purging soft-deleted Foundry resource $name"
    az cognitiveservices account purge --name "$name" --location "$location" \
      --resource-group "$group" -o none || warn "Foundry resource $name was not purged"
  done <<<"$1"
}
purge_foundry "$(find_deleted_foundry)"

if [[ -n "$local_files" ]]; then
  rm -rf "$local_files"
  log "deleted $local_files"
fi
log "clean finished"
