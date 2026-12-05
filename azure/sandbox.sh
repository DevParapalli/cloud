#!/usr/bin/env bash
# Create, configure and remove one development VM (Windows Server or Ubuntu
# Server) with the Azure CLI. The VM has no public IP address; connect through
# Azure Bastion. Written for Azure Cloud Shell (bash). See azure/README.md.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source-path=SCRIPTDIR source=lib.sh
source "$here/lib.sh"

bastion_api="2024-05-01"
windows_image="MicrosoftWindowsServer:WindowsServer:2025-datacenter-azure-edition:latest"
linux_image="Canonical:ubuntu-24_04-lts:server:latest"

usage() {
  cat <<'EOF'
Usage: sandbox.sh <command> [args]

Commands:
  sizes           Show the sizes that agree with VM_SIZE_PREFIX, smallest first
  up              Create the network, the VM and Bastion; start the dev setup
  stage           Send the dev setup to the VM again
                  Windows: runs again at the next sign-in. Ubuntu: runs now
  connect         Show the Azure portal link that opens a Bastion session
  tag             Apply MANAGED_BY and TAGS to the resources again
  status          Show the OS, size, power state and private IP address
  start           Start the VM
  stop            Stop and deallocate the VM. The compute cost stops
  down [--yes]    Delete the VM, Bastion and the network that "up" created

The script reads azure/azure.env. To use a different file, set AZURE_CONFIG.
EOF
}

load_config() {
  load_common_config
  : "${RG:?RG is not set}" "${LOCATION:?LOCATION is not set}" "${VM_NAME:?VM_NAME is not set}"
  : "${ADMIN_USER:?ADMIN_USER is not set}"
  SANDBOX_OS="${SANDBOX_OS:-windows}"
  case "$SANDBOX_OS" in
    windows) IMAGE="${IMAGE:-$windows_image}" ;;
    linux) IMAGE="${IMAGE:-$linux_image}" ;;
    *) die "SANDBOX_OS must be windows or linux, not: $SANDBOX_OS" ;;
  esac
  VM_SIZE="${VM_SIZE:-auto}"
  VM_SIZE_PREFIX="${VM_SIZE_PREFIX:-Standard_D}"
  VM_MIN_MEMORY_GB="${VM_MIN_MEMORY_GB:-8}"
  [[ "$VM_MIN_MEMORY_GB" =~ ^[0-9]+([.][0-9]+)?$ ]] || die "VM_MIN_MEMORY_GB is not a number: $VM_MIN_MEMORY_GB"
  OS_DISK_SKU="${OS_DISK_SKU:-StandardSSD_LRS}"
  AUTO_SHUTDOWN_UTC="${AUTO_SHUTDOWN_UTC-1830}"
  VNET_ADDRESS_PREFIX="${VNET_ADDRESS_PREFIX:-10.42.0.0/16}"
  SUBNET_PREFIX="${SUBNET_PREFIX:-10.42.0.0/24}"
  BASTION="${BASTION:-1}"
  (( ${#VM_NAME} <= 15 )) || die "VM_NAME must be 15 characters or fewer (Windows computer name limit)"
  [[ "$VM_NAME" =~ ^[A-Za-z][A-Za-z0-9-]*$ ]] || die "VM_NAME must start with a letter and use only letters, digits and hyphens"
  [[ "$ADMIN_USER" =~ ^[a-z_][a-z0-9_-]{0,19}$ ]] || die "ADMIN_USER must be 1-20 lowercase letters, digits, '_' or '-'"

  # Dev setup, shared by Windows and Ubuntu.
  GIT_AUTHOR_NAME="${GIT_AUTHOR_NAME-}"
  GIT_AUTHOR_EMAIL="${GIT_AUTHOR_EMAIL-}"
  GIT_USERNAME="${GIT_USERNAME-}"
  GIT_TOKEN="${GIT_TOKEN-}"
  require_array GIT_REPOS
  WINDOWS_SETUP_HOOK="${WINDOWS_SETUP_HOOK-}"
  LINUX_SETUP_HOOK="${LINUX_SETUP_HOOK-}"
  # Windows.
  if ! declare -p WINDOWS_WINGET_PACKAGES >/dev/null 2>&1; then
    WINDOWS_WINGET_PACKAGES=("Git.Git" "Microsoft.VisualStudioCode" "Typst.Typst" "astral-sh.uv" "pnpm.pnpm" "Starship.Starship")
  fi
  if ! declare -p WINDOWS_VSCODE_EXTENSIONS >/dev/null 2>&1; then
    WINDOWS_VSCODE_EXTENSIONS=("GitHub.copilot-chat" "ms-vscode.powershell" "myriad-dreamin.tinymist" "ms-python.python" "charliermarsh.ruff" "tamasfe.even-better-toml" "redhat.vscode-yaml" "timonwong.shellcheck" "EditorConfig.EditorConfig")
  fi
  require_array WINDOWS_WINGET_PACKAGES
  require_array WINDOWS_VSCODE_EXTENSIONS
  WINDOWS_TIME_ZONE="${WINDOWS_TIME_ZONE:-India Standard Time}"
  WINDOWS_NERD_FONT="${WINDOWS_NERD_FONT-FiraCode}"
  WINDOWS_STARSHIP="${WINDOWS_STARSHIP:-1}"
  WINDOWS_STARSHIP_PRESET="${WINDOWS_STARSHIP_PRESET-catppuccin-powerline}"
  # Ubuntu.
  if ! declare -p LINUX_APT_PACKAGES >/dev/null 2>&1; then
    LINUX_APT_PACKAGES=("git" "tmux" "curl" "ca-certificates" "xz-utils" "unzip" "build-essential" "ripgrep" "fd-find")
  fi
  require_array LINUX_APT_PACKAGES
  local pkg
  for pkg in "${LINUX_APT_PACKAGES[@]}"; do
    [[ "$pkg" =~ ^[a-z0-9][a-z0-9.+-]*$ ]] || die "not an apt package name: $pkg"
  done
  LINUX_TIME_ZONE="${LINUX_TIME_ZONE:-Asia/Kolkata}"
  LINUX_NEOVIM="${LINUX_NEOVIM:-1}"
  LINUX_NEOVIM_VERSION="${LINUX_NEOVIM_VERSION:-latest}"
  LINUX_LAZYVIM="${LINUX_LAZYVIM:-1}"
  LINUX_UV="${LINUX_UV:-1}"
  LINUX_UV_VERSION="${LINUX_UV_VERSION-}"
  LINUX_PNPM="${LINUX_PNPM:-1}"
  LINUX_PNPM_VERSION="${LINUX_PNPM_VERSION-}"
  LINUX_COPILOT_CLI="${LINUX_COPILOT_CLI:-1}"
  LINUX_COPILOT_CLI_VERSION="${LINUX_COPILOT_CLI_VERSION-}"
  LINUX_TMUX_AUTOATTACH="${LINUX_TMUX_AUTOATTACH:-1}"
  LINUX_TMUX_CATPPUCCIN="${LINUX_TMUX_CATPPUCCIN:-1}"
  LINUX_NERD_FONT="${LINUX_NERD_FONT-FiraCode}"
  LINUX_STARSHIP="${LINUX_STARSHIP:-1}"
  LINUX_STARSHIP_PRESET="${LINUX_STARSHIP_PRESET-no-nerd-font}"

  nsg="${VM_NAME}-nsg"
  vnet="${VM_NAME}-vnet"
  bastion="${VM_NAME}-bastion"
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
  [[ -n "$first" ]] || die "no size starting with $VM_SIZE_PREFIX with ${VM_MIN_MEMORY_GB} GB or more is offered in $LOCATION"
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
    warn "no quota entry named $name; skipping that check"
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

# A virtual network with one subnet. Subnets in new virtual networks are private
# by default and have no route to the internet; default outbound access is
# turned on here so that the VM can download packages. The VM gets no public IP.
create_network() {
  log "creating virtual network $vnet ($VNET_ADDRESS_PREFIX)"
  az network vnet create --resource-group "$RG" --name "$vnet" --location "$LOCATION" \
    --address-prefixes "$VNET_ADDRESS_PREFIX" --tags "${tags[@]}" -o none
  az network vnet subnet create --resource-group "$RG" --vnet-name "$vnet" --name default \
    --address-prefixes "$SUBNET_PREFIX" --default-outbound true -o none

  # The VM has no public IP address, so only the virtual network and Bastion
  # can reach its private address. The rule therefore does not limit the source:
  # Bastion Developer connects from shared infrastructure outside the network.
  local port=3389
  [[ "$SANDBOX_OS" == linux ]] && port=22
  log "creating network security group $nsg (inbound $port to the private address only)"
  az network nsg create --resource-group "$RG" --name "$nsg" --location "$LOCATION" \
    --tags "${tags[@]}" -o none
  az network nsg rule create --resource-group "$RG" --nsg-name "$nsg" --name bastion-in \
    --priority 1000 --direction Inbound --access Allow --protocol Tcp \
    --source-address-prefixes '*' --destination-port-ranges "$port" -o none
}

# Bastion Developer: free, shared infrastructure, no subnet or public IP of its
# own. It is not offered in all regions. If creation fails, the rest of "up"
# continues; add a Bastion host in the portal instead.
create_bastion() {
  [[ "$BASTION" == 1 ]] || { log "BASTION=0: no Bastion host"; return 0; }
  local vnet_id body
  vnet_id="$(az network vnet show --resource-group "$RG" --name "$vnet" --query id -o tsv)"
  body="$(mktemp --suffix=.json)"
  jq -n --arg loc "$LOCATION" --arg vnet "$vnet_id" --argjson tags "$(tags_json)" \
    '{ location: $loc, tags: $tags, sku: { name: "Developer" },
       properties: { virtualNetwork: { id: $vnet } } }' >"$body"
  log "creating Bastion Developer host $bastion"
  if ! az rest --method put \
    --url "https://management.azure.com${vnet_id%/providers/*}/providers/Microsoft.Network/bastionHosts/${bastion}?api-version=${bastion_api}" \
    --headers "Content-Type=application/json" --body @"$body" -o none; then
    warn "Bastion Developer is not available for $LOCATION or this subscription."
    warn "The VM is ready. Add a Bastion host to $vnet in the Azure portal to connect."
  fi
  rm -f "$body"
}

# ── Dev setup ─────────────────────────────────────────────────────────────────

# Writes the Windows setup configuration as JSON to file $1.
write_windows_config() {
  jq -n \
    --argjson packages "$(json_array "${WINDOWS_WINGET_PACKAGES[@]}")" \
    --argjson extensions "$(json_array "${WINDOWS_VSCODE_EXTENSIONS[@]}")" \
    --argjson repos "$(json_array "${GIT_REPOS[@]}")" \
    --arg timeZone "$WINDOWS_TIME_ZONE" \
    --arg gitName "$GIT_AUTHOR_NAME" --arg gitEmail "$GIT_AUTHOR_EMAIL" \
    --arg gitUsername "$GIT_USERNAME" --arg gitToken "$GIT_TOKEN" \
    --arg hook "$WINDOWS_SETUP_HOOK" \
    --arg nerdFont "$WINDOWS_NERD_FONT" --arg starshipPreset "$WINDOWS_STARSHIP_PRESET" --argjson starship "$([[ "$WINDOWS_STARSHIP" == 1 ]] && echo true || echo false)" \
    '{ packages: $packages, extensions: $extensions, repos: $repos, timeZone: $timeZone,
       gitName: $gitName, gitEmail: $gitEmail, gitUsername: $gitUsername, gitToken: $gitToken,
       hook: $hook, nerdFont: $nerdFont, starship: $starship, starshipPreset: $starshipPreset }' >"$1"
}

# Writes the Ubuntu setup values as Bash assignments to file $1.
write_linux_env() {
  {
    printf 'ADMIN_USER=%q\n' "$ADMIN_USER"
    printf 'TIME_ZONE=%q\n' "$LINUX_TIME_ZONE"
    printf 'NEOVIM=%q\nNEOVIM_VERSION=%q\nLAZYVIM=%q\n' "$LINUX_NEOVIM" "$LINUX_NEOVIM_VERSION" "$LINUX_LAZYVIM"
    printf 'UV=%q\nUV_VERSION=%q\n' "$LINUX_UV" "$LINUX_UV_VERSION"
    printf 'PNPM=%q\nPNPM_VERSION=%q\n' "$LINUX_PNPM" "$LINUX_PNPM_VERSION"
    printf 'COPILOT_CLI=%q\nCOPILOT_CLI_VERSION=%q\n' "$LINUX_COPILOT_CLI" "$LINUX_COPILOT_CLI_VERSION"
    printf 'TMUX_AUTOATTACH=%q\nTMUX_CATPPUCCIN=%q\n' "$LINUX_TMUX_AUTOATTACH" "$LINUX_TMUX_CATPPUCCIN"
    printf 'NERD_FONT=%q\nSTARSHIP=%q\nSTARSHIP_PRESET=%q\n' "$LINUX_NERD_FONT" "$LINUX_STARSHIP" "$LINUX_STARSHIP_PRESET"
    printf 'GIT_AUTHOR_NAME=%q\nGIT_AUTHOR_EMAIL=%q\n' "$GIT_AUTHOR_NAME" "$GIT_AUTHOR_EMAIL"
    printf 'GIT_USERNAME=%q\nGIT_TOKEN=%q\n' "$GIT_USERNAME" "$GIT_TOKEN"
    printf 'GIT_REPOS=('
    if (( ${#GIT_REPOS[@]} > 0 )); then printf '%q ' "${GIT_REPOS[@]}"; fi
    printf ')\n'
    printf 'SETUP_HOOK=%q\n' "$LINUX_SETUP_HOOK"
  } >"$1"
}

# Writes the cloud-init file for Ubuntu to file $1. The values and the setup
# script travel Base64-encoded, so no YAML quoting is necessary.
write_cloud_init() {
  local out=$1 env_file
  env_file="$(mktemp)"
  write_linux_env "$env_file"
  {
    printf '#cloud-config\n'
    printf 'package_update: true\n'
    printf 'packages:\n'
    printf '  - %s\n' "${LINUX_APT_PACKAGES[@]}"
    printf 'write_files:\n'
    printf '  - path: /opt/sandbox/setup.env\n    permissions: "0600"\n    encoding: b64\n    content: %s\n' \
      "$(base64 -w 0 "$env_file")"
    printf '  - path: /opt/sandbox/setup-linux.sh\n    permissions: "0700"\n    encoding: b64\n    content: %s\n' \
      "$(base64 -w 0 "$here/setup-linux.sh")"
    printf 'runcmd:\n'
    printf '  - [bash, /opt/sandbox/setup-linux.sh]\n'
  } >"$out"
  rm -f "$env_file"
}

# Windows: copies the setup script and its configuration to C:\setup and
# registers a task that runs the setup at the next sign-in of ADMIN_USER, as
# that user, with administrator rights. winget does not operate reliably as
# SYSTEM, which is the account that run-command uses.
# shellcheck disable=SC2016  # PowerShell code, expanded on the VM
stage_windows() {
  local dir script
  dir="$(mktemp -d)"
  (umask 077 && write_windows_config "$dir/setup-config.json")
  script="$dir/stage.ps1"
  {
    ps_write_file "$here/setup-windows.ps1" 'C:\setup\setup-windows.ps1'
    ps_write_file "$dir/setup-config.json" 'C:\setup\setup-config.json' private
    printf '$user = "$env:COMPUTERNAME\\%s"\n' "$ADMIN_USER"
    printf '%s\n' '$action = New-ScheduledTaskAction -Execute "powershell.exe" -Argument "-NoProfile -ExecutionPolicy Bypass -File C:\setup\setup-windows.ps1 -FromTask"'
    printf '%s\n' '$trigger = New-ScheduledTaskTrigger -AtLogOn -User $user'
    printf '%s\n' '$principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Highest'
    printf '%s\n' 'Register-ScheduledTask -TaskName "sandbox-setup" -Action $action -Trigger $trigger -Principal $principal -Force | Out-Null'
    printf '%s\n' 'Write-Output "registered task sandbox-setup for the next sign-in"'
  } >"$script"
  log "sending the dev setup to $VM_NAME"
  vm_run_script "$RG" "$VM_NAME" "$script" windows
  rm -rf "$dir"
}

# Ubuntu: runs the setup script now, through run-command. "up" does not use
# this; cloud-init runs the same script at first boot.
stage_linux() {
  local dir script
  dir="$(mktemp -d)"
  (umask 077 && write_linux_env "$dir/setup.env")
  script="$dir/stage.sh"
  {
    printf 'install -d -m 700 /opt/sandbox\n'
    printf 'printf %%s %q | base64 -d > /opt/sandbox/setup.env\n' "$(base64 -w 0 "$dir/setup.env")"
    printf 'chmod 600 /opt/sandbox/setup.env\n'
    printf 'printf %%s %q | base64 -d > /opt/sandbox/setup-linux.sh\n' "$(base64 -w 0 "$here/setup-linux.sh")"
    printf 'chmod 700 /opt/sandbox/setup-linux.sh\n'
    printf 'apt-get update -q && DEBIAN_FRONTEND=noninteractive apt-get install -y -q'
    printf ' %q' "${LINUX_APT_PACKAGES[@]}"
    printf '\n'
    printf 'bash /opt/sandbox/setup-linux.sh\n'
  } >"$script"
  log "running the dev setup on $VM_NAME"
  vm_run_script "$RG" "$VM_NAME" "$script" linux
  rm -rf "$dir"
}

# ── Commands ──────────────────────────────────────────────────────────────────

cmd_sizes() {
  list_sizes | awk -F '\t' '
    BEGIN { printf "%-26s %-26s %6s %10s\n", "SIZE", "FAMILY", "VCPUS", "MEMORY_GB" }
    { printf "%-26s %-26s %6s %10s\n", $1, $2, $3, $4 }'
}

cmd_up() {
  local size
  size="$(resolve_size)"
  log "OS: $SANDBOX_OS, size: $size, image: $IMAGE"
  check_quota "$size"

  local password
  read -r -s -p "Password for $ADMIN_USER (12+ characters, 3 of: lower, upper, digit, symbol): " password
  printf '\n' >&2
  (( ${#password} >= 12 )) || die "password is shorter than 12 characters"

  ensure_group "$RG" "$LOCATION"
  create_network

  local -a os_args=()
  local custom_data=""
  if [[ "$SANDBOX_OS" == linux ]]; then
    custom_data="$(mktemp --suffix=.yaml)"
    (umask 077 && write_cloud_init "$custom_data")
    os_args=(--authentication-type password --custom-data "$custom_data")
  fi

  # az has no way to read the password from stdin; it is visible in this
  # shell's process list for the duration of the call.
  log "creating VM $VM_NAME (no public IP address)"
  az vm create --resource-group "$RG" --name "$VM_NAME" --location "$LOCATION" \
    --image "$IMAGE" --size "$size" \
    --admin-username "$ADMIN_USER" --admin-password "$password" \
    --vnet-name "$vnet" --subnet default --nsg "$nsg" --public-ip-address "" \
    --storage-sku "$OS_DISK_SKU" \
    --os-disk-delete-option Delete --nic-delete-option Delete \
    "${os_args[@]}" --tags "${tags[@]}" -o none
  unset password
  [[ -n "$custom_data" ]] && rm -f "$custom_data"

  if [[ -n "$AUTO_SHUTDOWN_UTC" ]]; then
    log "auto-shutdown at $AUTO_SHUTDOWN_UTC UTC"
    az vm auto-shutdown --resource-group "$RG" --name "$VM_NAME" --time "$AUTO_SHUTDOWN_UTC" -o none
  fi

  create_bastion
  cmd_tag
  if [[ "$SANDBOX_OS" == windows ]]; then
    stage_windows
    log "next: connect, then sign in as $ADMIN_USER; the dev setup starts by itself"
  else
    log "next: connect; cloud-init runs the dev setup at first boot (log: /var/log/sandbox-setup.log)"
  fi
  cmd_connect
}

cmd_stage() {
  if [[ "$SANDBOX_OS" == windows ]]; then
    stage_windows
  else
    stage_linux
  fi
}

cmd_connect() {
  local vm_id
  vm_id="$(az vm show --resource-group "$RG" --name "$VM_NAME" --query id -o tsv)"
  [[ -n "$vm_id" ]] || die "VM $VM_NAME not found in $RG"
  printf 'Open this link, then select Connect via Bastion:\n'
  printf 'https://portal.azure.com/#@/resource%s/bastionHost\n' "$vm_id"
}

# Merges the configured tags into every resource that "up" created. az vm create
# tags only the VM, so the OS disk and NIC get their tags here. The resource
# group is not changed.
cmd_tag() {
  local -a ids=()
  local id
  while IFS= read -r id; do
    [[ -n "$id" ]] && ids+=("$id")
  done < <(
    az vm show --resource-group "$RG" --name "$VM_NAME" \
      --query '[id, storageProfile.osDisk.managedDisk.id, networkProfile.networkInterfaces[0].id]' -o tsv
    az network vnet show --resource-group "$RG" --name "$vnet" --query id -o tsv
    az network nsg show --resource-group "$RG" --name "$nsg" --query id -o tsv
    az resource show --resource-group "$RG" --name "$bastion" \
      --resource-type Microsoft.Network/bastionHosts --query id -o tsv 2>/dev/null || true
    az resource show --resource-group "$RG" --name "$schedule" \
      --resource-type Microsoft.DevTestLab/schedules --query id -o tsv 2>/dev/null || true
  )
  (( ${#ids[@]} > 0 )) || die "no resources found for $VM_NAME in $RG"
  log "tagging ${#ids[@]} resources: ${tags[*]}"
  for id in "${ids[@]}"; do
    az tag update --resource-id "$id" --operation Merge --tags "${tags[@]}" -o none
  done
}

cmd_status() {
  az vm show --show-details --resource-group "$RG" --name "$VM_NAME" \
    --query '{name: name, os: storageProfile.osDisk.osType, size: hardwareProfile.vmSize, power: powerState, privateIp: privateIps}' \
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
  log "this deletes VM $VM_NAME, its OS disk, Bastion and the network in $RG"
  confirm_word "$VM_NAME" "${1:-}"

  log "deleting VM $VM_NAME (OS disk and NIC are deleted with it)"
  az vm delete --resource-group "$RG" --name "$VM_NAME" --yes -o none || true
  az resource delete --resource-group "$RG" --name "$schedule" \
    --resource-type Microsoft.DevTestLab/schedules -o none 2>/dev/null || true
  log "deleting $bastion, $vnet, $nsg"
  az resource delete --resource-group "$RG" --name "$bastion" \
    --resource-type Microsoft.Network/bastionHosts -o none 2>/dev/null || true
  az network vnet delete --resource-group "$RG" --name "$vnet" -o none
  az network nsg delete --resource-group "$RG" --name "$nsg" -o none
  delete_group_if_ours_and_empty "$RG"
}

main() {
  local cmd="${1:-}"
  shift || true
  case "$cmd" in
    sizes | up | stage | connect | tag | status | start | stop | down) ;;
    '' | -h | --help | help) usage; return ;;
    *) usage >&2; die "unknown command: $cmd" ;;
  esac
  require_tools
  load_config
  case "$cmd" in
    sizes) cmd_sizes ;;
    up) cmd_up ;;
    stage) cmd_stage ;;
    connect) cmd_connect ;;
    tag) cmd_tag ;;
    status) cmd_status ;;
    start) cmd_start ;;
    stop) cmd_stop ;;
    down) cmd_down "$@" ;;
  esac
}

main "$@"
