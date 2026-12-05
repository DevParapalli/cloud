#!/usr/bin/env bash
# Provision and manage one Windows Server VM with the Azure CLI.
# Written for Azure Cloud Shell (bash). See azure/README.md.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source-path=SCRIPTDIR source=lib.sh
source "$here/lib.sh"

usage() {
  cat <<'EOF'
Usage: vm.sh <command> [args]

Commands:
  sizes           Show the sizes that agree with VM_SIZE_PREFIX, smallest first
  up              Create the VM, limit RDP, set auto-shutdown, copy setup.ps1
  stage           Copy setup.ps1 to C:\setup on the VM again
  allow-ip CIDR.. Replace the RDP source address ranges
  tag             Apply MANAGED_BY and TAGS to the resources again
  status          Show the size, the power state and the public IP address
  start           Start the VM
  stop            Stop and deallocate the VM. The compute cost stops
  down [--yes]    Delete the VM and the resources that "up" created

The script reads azure/azure.env. To use a different file, set AZURE_CONFIG.
EOF
}

load_config() {
  load_common_config
  : "${RG:?RG is not set}" "${LOCATION:?LOCATION is not set}" "${VM_NAME:?VM_NAME is not set}"
  : "${ADMIN_USER:?ADMIN_USER is not set}" "${RDP_SOURCE:?RDP_SOURCE is not set}"
  VM_SIZE="${VM_SIZE:-auto}"
  VM_SIZE_PREFIX="${VM_SIZE_PREFIX:-Standard_D}"
  VM_MIN_MEMORY_GB="${VM_MIN_MEMORY_GB:-8}"
  [[ "$VM_MIN_MEMORY_GB" =~ ^[0-9]+([.][0-9]+)?$ ]] || die "VM_MIN_MEMORY_GB is not a number: $VM_MIN_MEMORY_GB"
  IMAGE="${IMAGE:-MicrosoftWindowsServer:WindowsServer:2025-datacenter-azure-edition:latest}"
  OS_DISK_SKU="${OS_DISK_SKU:-StandardSSD_LRS}"
  AUTO_SHUTDOWN_UTC="${AUTO_SHUTDOWN_UTC-1830}"
  (( ${#VM_NAME} <= 15 )) || die "VM_NAME must be 15 characters or fewer (Windows computer name limit)"
  nsg="${VM_NAME}-nsg"
  pip="${VM_NAME}-ip"
  vnet="${VM_NAME}-vnet"
  schedule="shutdown-computevm-${VM_NAME}"
}

# ── Sizes and quota ───────────────────────────────────────────────────────────

# Prints "name<TAB>family<TAB>vcpus<TAB>memory_gb", smallest first. Excludes
# constrained-core sizes (names containing "-"), which cost the same as their
# full-core parent, sizes without Hyper-V generation 2 support, and sizes with
# less than VM_MIN_MEMORY_GB of memory.
list_sizes() {
  az vm list-skus --location "$LOCATION" --resource-type virtualMachines \
    --size "$VM_SIZE_PREFIX" -o json |
    jq -r --arg prefix "$VM_SIZE_PREFIX" --argjson minmem "$VM_MIN_MEMORY_GB" '
      def cap($n): first((.capabilities // [])[] | select(.name == $n) | .value);
      [ .[]
        | select(.name | startswith($prefix))
        | select(.name | contains("-") | not)
        | select([.restrictions[]? | select(.type == "Location")] | length == 0)
        | select((cap("HyperVGenerations") // "") | contains("V2"))
        | { name, family,
            vcpus: (cap("vCPUs") | tonumber),
            mem: (cap("MemoryGB") | tonumber) } ]
      | map(select(.mem >= $minmem))
      | sort_by(.vcpus, .mem, .name)
      | .[]
      | [.name, .family, (.vcpus | tostring), (.mem | tostring)]
      | @tsv'
}

resolve_size() {
  if [[ "$VM_SIZE" != auto ]]; then
    printf '%s\n' "$VM_SIZE"
    return
  fi
  local first
  first="$(list_sizes | head -n 1)"
  [[ -n "$first" ]] || die "no size starting with $VM_SIZE_PREFIX is offered in $LOCATION"
  cut -f 1 <<<"$first"
}

# Prints "family<TAB>vcpus" for an exact size name.
sku_info() {
  az vm list-skus --location "$LOCATION" --resource-type virtualMachines --size "$1" -o json |
    jq -r --arg s "$1" '
      first(.[] | select(.name == $s))
      | [.family, first(.capabilities[] | select(.name == "vCPUs") | .value)]
      | @tsv'
}

# Fails when the quota named $1 cannot fit $2 more vCPUs. A missing quota entry
# is reported and ignored.
check_quota_entry() {
  local name=$1 needed=$2 usage current limit
  usage="$(jq -r --arg n "$name" \
    'first(.[] | select(.name.value == $n)) | "\(.currentValue)\t\(.limit)"' <<<"$usages")"
  if [[ -z "$usage" ]]; then
    log "warning: no quota entry named $name; skipping that check"
    return
  fi
  IFS=$'\t' read -r current limit <<<"$usage"
  if (( current + needed > limit )); then
    die "quota $name: $current of $limit vCPUs in use, $needed more needed; request an increase first"
  fi
}

check_quota() {
  local size=$1 info family vcpus
  info="$(sku_info "$size")"
  [[ -n "$info" ]] || die "size $size is not offered in $LOCATION to this subscription"
  IFS=$'\t' read -r family vcpus <<<"$info"
  usages="$(az vm list-usage --location "$LOCATION" -o json)"
  check_quota_entry "$family" "$vcpus"
  check_quota_entry cores "$vcpus"
}

# ── Network ───────────────────────────────────────────────────────────────────

# Splits a space-separated list into the array named rdp_sources and refuses
# sources that open RDP to the whole internet.
parse_rdp_sources() {
  read -r -a rdp_sources <<<"$*"
  (( ${#rdp_sources[@]} > 0 )) || die "no RDP source given"
  local source
  for source in "${rdp_sources[@]}"; do
    case "$source" in
      '*' | Internet | Any | 0.0.0.0/0)
        [[ "${ALLOW_ANY_RDP:-0}" == 1 ]] ||
          die "refusing to open RDP to $source; set ALLOW_ANY_RDP=1 to override"
        ;;
    esac
  done
}

# ── Commands ──────────────────────────────────────────────────────────────────

cmd_sizes() {
  list_sizes | awk -F '\t' '
    BEGIN { printf "%-26s %-26s %6s %10s\n", "SIZE", "FAMILY", "VCPUS", "MEMORY_GB" }
    { printf "%-26s %-26s %6s %10s\n", $1, $2, $3, $4 }'
}

cmd_up() {
  local -a rdp_sources
  parse_rdp_sources "$RDP_SOURCE"

  local size
  size="$(resolve_size)"
  log "size: $size"
  check_quota "$size"

  local password
  read -r -s -p "Admin password for $ADMIN_USER (12+ characters, 3 of: lower, upper, digit, symbol): " password
  printf '\n' >&2
  (( ${#password} >= 12 )) || die "password is shorter than 12 characters"

  ensure_group "$RG" "$LOCATION"

  log "creating network security group $nsg (RDP from: ${rdp_sources[*]})"
  az network nsg create --resource-group "$RG" --name "$nsg" --location "$LOCATION" \
    --tags "${tags[@]}" -o none
  az network nsg rule create --resource-group "$RG" --nsg-name "$nsg" --name rdp-in \
    --priority 1000 --direction Inbound --access Allow --protocol Tcp \
    --destination-port-ranges 3389 --source-address-prefixes "${rdp_sources[@]}" -o none

  # az has no way to read the password from stdin; it is visible in this
  # shell's process list for the duration of the call.
  log "creating VM $VM_NAME from $IMAGE"
  az vm create --resource-group "$RG" --name "$VM_NAME" --location "$LOCATION" \
    --image "$IMAGE" --size "$size" \
    --admin-username "$ADMIN_USER" --admin-password "$password" \
    --nsg "$nsg" --vnet-name "$vnet" --subnet default \
    --public-ip-address "$pip" --public-ip-sku Standard \
    --storage-sku "$OS_DISK_SKU" \
    --os-disk-delete-option Delete --nic-delete-option Delete \
    --tags "${tags[@]}" -o none
  unset password

  if [[ -n "$AUTO_SHUTDOWN_UTC" ]]; then
    log "auto-shutdown at $AUTO_SHUTDOWN_UTC UTC"
    az vm auto-shutdown --resource-group "$RG" --name "$VM_NAME" --time "$AUTO_SHUTDOWN_UTC" -o none
  fi

  cmd_tag
  cmd_stage
  cmd_status
  log "next: RDP in as $ADMIN_USER, then in an elevated PowerShell run C:\\setup\\setup.ps1"
}

# Writes setup.ps1 to C:\setup on the VM. run-command executes as SYSTEM, where
# winget is unreliable, so the script is staged here and run by the admin user.
cmd_stage() {
  log "staging setup.ps1 on $VM_NAME"
  vm_put_file "$RG" "$VM_NAME" "$here/setup.ps1" 'C:\setup\setup.ps1'
}

# Merges the configured tags into every resource that "up" created. az vm create
# tags only the VM, so the OS disk, NIC, public IP and virtual network get their
# tags here. The resource group is not changed.
cmd_tag() {
  local -a ids=()
  local id
  while IFS= read -r id; do
    [[ -n "$id" ]] && ids+=("$id")
  done < <(
    az vm show --resource-group "$RG" --name "$VM_NAME" \
      --query '[id, storageProfile.osDisk.managedDisk.id, networkProfile.networkInterfaces[0].id]' -o tsv
    az network public-ip show --resource-group "$RG" --name "$pip" --query id -o tsv
    az network vnet show --resource-group "$RG" --name "$vnet" --query id -o tsv
    az network nsg show --resource-group "$RG" --name "$nsg" --query id -o tsv
    az resource show --resource-group "$RG" --name "$schedule" \
      --resource-type Microsoft.DevTestLab/schedules --query id -o tsv 2>/dev/null || true
  )
  (( ${#ids[@]} > 0 )) || die "no resources found for $VM_NAME in $RG"
  log "tagging ${#ids[@]} resources: ${tags[*]}"
  for id in "${ids[@]}"; do
    az tag update --resource-id "$id" --operation Merge --tags "${tags[@]}" -o none
  done
}

cmd_allow_ip() {
  local -a rdp_sources
  parse_rdp_sources "$@"
  az network nsg rule update --resource-group "$RG" --nsg-name "$nsg" --name rdp-in \
    --source-address-prefixes "${rdp_sources[@]}" -o none
  log "RDP now allowed from: ${rdp_sources[*]} (update RDP_SOURCE in azure.env to match)"
}

cmd_status() {
  az vm show --show-details --resource-group "$RG" --name "$VM_NAME" \
    --query '{name: name, size: hardwareProfile.vmSize, power: powerState, publicIp: publicIps}' \
    -o table
}

cmd_start() { az vm start --resource-group "$RG" --name "$VM_NAME" -o none && cmd_status; }
cmd_stop() { az vm deallocate --resource-group "$RG" --name "$VM_NAME" -o none && cmd_status; }

# Deletes only resources this script created, by name. The resource group is
# deleted only when this script created it and it is empty afterwards.
cmd_down() {
  if [[ "$(az group exists --name "$RG")" == false ]]; then
    log "resource group $RG does not exist"
    return
  fi
  log "this deletes VM $VM_NAME, its OS disk and its network resources in $RG"
  confirm_name "$VM_NAME" "${1:-}"

  log "deleting VM $VM_NAME (OS disk and NIC are deleted with it)"
  az vm delete --resource-group "$RG" --name "$VM_NAME" --yes -o none || true
  az resource delete --resource-group "$RG" --name "$schedule" \
    --resource-type Microsoft.DevTestLab/schedules -o none 2>/dev/null || true
  log "deleting $pip, $vnet, $nsg"
  az network public-ip delete --resource-group "$RG" --name "$pip" -o none
  az network vnet delete --resource-group "$RG" --name "$vnet" -o none
  az network nsg delete --resource-group "$RG" --name "$nsg" -o none

  delete_group_if_ours_and_empty "$RG"
}

main() {
  local cmd="${1:-}"
  shift || true
  case "$cmd" in
    sizes | up | stage | tag | allow-ip | status | start | stop | down) ;;
    '' | -h | --help | help) usage; return ;;
    *) usage >&2; die "unknown command: $cmd" ;;
  esac
  require_tools
  load_config
  case "$cmd" in
    sizes) cmd_sizes ;;
    up) cmd_up ;;
    stage) cmd_stage ;;
    tag) cmd_tag ;;
    allow-ip) cmd_allow_ip "$@" ;;
    status) cmd_status ;;
    start) cmd_start ;;
    stop) cmd_stop ;;
    down) cmd_down "$@" ;;
  esac
}

main "$@"
