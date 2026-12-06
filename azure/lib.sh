# Shared functions for sandbox.sh, foundry.sh and clean.sh. Source this file;
# do not run it.
# shellcheck shell=bash

lib_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
config="${AZURE_CONFIG:-$lib_dir/azure.env}"

die() { printf 'error: %s\n' "$*" >&2; exit 1; }
log() { printf '==> %s\n' "$*" >&2; }
warn() { printf 'warning: %s\n' "$*" >&2; }

# Checks for the tools that all scripts use, plus any tools named in "$@".
# shellcheck disable=SC2120  # callers may pass no extra tools
require_tools() {
  local tool
  for tool in az jq awk base64 "$@"; do
    command -v "$tool" >/dev/null || die "$tool not found"
  done
}

# Makes sure that the variable named $1 is a Bash array. An unset variable
# becomes an empty array.
require_array() {
  if ! declare -p "$1" >/dev/null 2>&1; then
    eval "$1=()"
  fi
  [[ "$(declare -p "$1")" == "declare -a"* ]] ||
    die "$1 must be a Bash array, for example $1=(\"value\")"
}

# Reads the config file and sets the values that all scripts use.
load_common_config() {
  [[ -f "$config" ]] || die "config not found: $config (copy azure.env.example to azure.env)"
  # shellcheck source-path=SCRIPTDIR source=azure.env.example
  source "$config"
  MANAGED_BY="${MANAGED_BY:-cloud-azure}"
  build_tags
  if [[ -n "${SUBSCRIPTION:-}" ]]; then
    az account set --subscription "$SUBSCRIPTION"
  fi
}

# Builds the array "tags" from MANAGED_BY and the optional TAGS array in the
# config. Each TAGS entry is "key=value"; values can contain spaces.
build_tags() {
  require_array TAGS
  [[ -n "$MANAGED_BY" ]] || die "MANAGED_BY must not be empty"
  tags=("managed-by=$MANAGED_BY")
  local tag
  for tag in "${TAGS[@]}"; do
    [[ "$tag" == ?*=* ]] || die "tag is not key=value: $tag"
    [[ "${tag%%=*}" != managed-by ]] || die "set the managed-by tag with MANAGED_BY, not in TAGS"
    tags+=("$tag")
  done
}

# Prints the tags as a JSON object, for ARM request bodies.
tags_json() {
  local tag json='{}'
  for tag in "${tags[@]}"; do
    json="$(jq -c --arg k "${tag%%=*}" --arg v "${tag#*=}" '. + {($k): $v}' <<<"$json")"
  done
  printf '%s\n' "$json"
}

# Prints the arguments as a JSON array of strings.
json_array() {
  if (( $# == 0 )); then
    printf '[]\n'
  else
    printf '%s\n' "$@" | jq -R . | jq -cs .
  fi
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
    log "resource group $1 kept: $remaining resource(s) remain; clean.sh removes it"
  fi
}

# Asks the operator to type $1 before a destructive step, unless $2 is --yes.
confirm_word() {
  [[ "${2:-}" == --yes ]] && return 0
  local answer
  read -r -p "Type \"$1\" to continue: " answer
  [[ "$answer" == "$1" ]] || die "aborted"
}

# ── Writing files to a VM through run-command ─────────────────────────────────

# Prints PowerShell lines that write local file $1 to Windows path $2. With
# $3 = private, only Administrators and SYSTEM can read the file.
# shellcheck disable=SC2016  # PowerShell code, expanded on the VM
ps_write_file() {
  local src=$1 dest=$2 mode=${3:-}
  [[ -f "$src" ]] || die "file not found: $src"
  printf 'New-Item -ItemType Directory -Force -Path "%s" | Out-Null\n' "${dest%\\*}"
  printf '[IO.File]::WriteAllBytes("%s", [Convert]::FromBase64String("%s"))\n' "$dest" "$(base64 -w 0 "$src")"
  if [[ "$mode" == private ]]; then
    # Administrators (S-1-5-32-544) and SYSTEM (S-1-5-18) only.
    printf 'icacls "%s" /inheritance:r /grant:r "*S-1-5-32-544:F" "*S-1-5-18:F" | Out-Null\n' "$dest"
  fi
  printf 'Write-Output "wrote %s"\n' "$dest"
}

# Prints shell lines that write local file $1 to path $2, owned by user $3 with
# mode 600, in a directory with mode 700.
sh_write_file() {
  local src=$1 dest=$2 owner=$3
  [[ -f "$src" ]] || die "file not found: $src"
  printf 'install -d -m 700 -o %q -g %q %q\n' "$owner" "$owner" "${dest%/*}"
  printf 'printf %%s %q | base64 -d > %q\n' "$(base64 -w 0 "$src")" "$dest"
  printf 'chown %q:%q %q && chmod 600 %q\n' "$owner" "$owner" "$dest" "$dest"
  printf 'echo "wrote %s"\n' "$dest"
}

# Runs script file $3 on VM $2 in resource group $1. $4 is "windows" or
# "linux". On Windows, the script deletes its own copy after it runs.
# shellcheck disable=SC2016  # PowerShell code, expanded on the VM
vm_run_script() {
  local rg=$1 vm=$2 script=$3 os=$4 command_id
  if [[ "$os" == windows ]]; then
    command_id=RunPowerShellScript
    {
      printf '%s\n' '$ErrorActionPreference = "Stop"'
      cat "$script"
      printf '%s\n' 'if ($PSCommandPath) { Remove-Item -LiteralPath $PSCommandPath -Force -ErrorAction SilentlyContinue }'
    } >"$script.run"
  else
    command_id=RunShellScript
    {
      printf '%s\n' 'set -eu'
      cat "$script"
    } >"$script.run"
  fi
  az vm run-command invoke --resource-group "$rg" --name "$vm" \
    --command-id "$command_id" --scripts @"$script.run" \
    --query 'value[].message' -o tsv
  rm -f "$script.run"
}
