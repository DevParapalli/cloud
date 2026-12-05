# Shared functions for vm.sh and foundry.sh. Source this file; do not run it.
# shellcheck shell=bash

lib_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
config="${AZURE_CONFIG:-$lib_dir/azure.env}"

die() { printf 'error: %s\n' "$*" >&2; exit 1; }
log() { printf '==> %s\n' "$*" >&2; }

# Checks for the tools that both scripts use, plus any tools named in "$@".
# shellcheck disable=SC2120  # callers may pass no extra tools
require_tools() {
  local tool
  for tool in az jq awk base64 "$@"; do
    command -v "$tool" >/dev/null || die "$tool not found"
  done
}

# Reads the config file and sets the values that both scripts use.
load_common_config() {
  [[ -f "$config" ]] || die "config not found: $config (copy azure.env.example to azure.env)"
  # shellcheck source-path=SCRIPTDIR source=azure.env.example
  source "$config"
  MANAGED_BY="${MANAGED_BY:-cloud-azure-vm}"
  build_tags
  if [[ -n "${SUBSCRIPTION:-}" ]]; then
    az account set --subscription "$SUBSCRIPTION"
  fi
}

# Builds the array "tags" from MANAGED_BY and the optional TAGS array in the
# config. Each TAGS entry is "key=value"; values can contain spaces.
build_tags() {
  if ! declare -p TAGS >/dev/null 2>&1; then
    TAGS=()
  fi
  [[ "$(declare -p TAGS)" == "declare -a"* ]] ||
    die 'TAGS must be a Bash array, for example TAGS=("owner=jane")'
  [[ -n "$MANAGED_BY" ]] || die "MANAGED_BY must not be empty"
  tags=("managed-by=$MANAGED_BY")
  local tag
  for tag in "${TAGS[@]}"; do
    [[ "$tag" == ?*=* ]] || die "tag is not key=value: $tag"
    [[ "${tag%%=*}" != managed-by ]] || die "set the managed-by tag with MANAGED_BY, not in TAGS"
    tags+=("$tag")
  done
}

# Creates resource group $1 in location $2 with the configured tags, unless it
# exists. An existing group is not changed.
ensure_group() {
  if [[ "$(az group exists --name "$1")" == false ]]; then
    log "creating resource group $1"
    az group create --name "$1" --location "$2" --tags "${tags[@]}" -o none
  fi
}

# Deletes resource group $1 if its managed-by tag equals MANAGED_BY and it holds
# no resources.
delete_group_if_ours_and_empty() {
  local tag remaining
  [[ "$(az group exists --name "$1")" == true ]] || return 0
  tag="$(az group show --name "$1" --query 'tags."managed-by"' -o tsv)"
  remaining="$(az resource list --resource-group "$1" --query 'length(@)' -o tsv)"
  if [[ "$tag" == "$MANAGED_BY" && "$remaining" == 0 ]]; then
    log "deleting empty resource group $1"
    az group delete --name "$1" --yes -o none
  elif [[ "$remaining" != 0 ]]; then
    log "resource group $1 kept: $remaining resource(s) remain"
  fi
}

# Asks the operator to type $1 before a destructive step, unless $2 is --yes.
confirm_name() {
  [[ "${2:-}" == --yes ]] && return 0
  local answer
  read -r -p "Type \"$1\" to continue: " answer
  [[ "$answer" == "$1" ]] || die "aborted"
}

# Writes local file $3 to Windows path $4 on VM $2 in resource group $1, through
# run-command (as SYSTEM). With $5 = private, only Administrators and SYSTEM
# can read the file, and the wrapper script deletes its own copy after it runs.
# shellcheck disable=SC2016  # PowerShell code, expanded on the VM, not here
vm_put_file() {
  local rg=$1 vm=$2 src=$3 dest=$4 mode=${5:-}
  local wrapper dir
  [[ -f "$src" ]] || die "file not found: $src"
  dir="${dest%\\*}"
  wrapper="$(mktemp --suffix=.ps1)"
  {
    printf '%s\n' '$ErrorActionPreference = "Stop"'
    printf 'New-Item -ItemType Directory -Force -Path "%s" | Out-Null\n' "$dir"
    printf '$bytes = [Convert]::FromBase64String("%s")\n' "$(base64 -w 0 "$src")"
    printf '[IO.File]::WriteAllBytes("%s", $bytes)\n' "$dest"
    if [[ "$mode" == private ]]; then
      # Administrators (S-1-5-32-544) and SYSTEM (S-1-5-18) only.
      printf 'icacls "%s" /inheritance:r /grant:r "*S-1-5-32-544:F" "*S-1-5-18:F" | Out-Null\n' "$dest"
      printf '%s\n' 'if ($PSCommandPath) { Remove-Item -LiteralPath $PSCommandPath -Force -ErrorAction SilentlyContinue }'
    fi
    printf 'Write-Output "wrote %s"\n' "$dest"
  } >"$wrapper"
  az vm run-command invoke --resource-group "$rg" --name "$vm" \
    --command-id RunPowerShellScript --scripts @"$wrapper" \
    --query 'value[0].message' -o tsv
  rm -f "$wrapper"
}
