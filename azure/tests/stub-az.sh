#!/usr/bin/env bash
# Stub for the Azure CLI, used by tests/run.sh. It appends each call to
# $STUB_LOG as one line, with "|" after each argument, followed by the contents
# of each "@file" argument (lines prefixed "    > "). It prints fixture output
# for the calls that the scripts read, and records deployments in $STUB_STATE.
printf '%s|' "$@" >>"$STUB_LOG"
printf '\n' >>"$STUB_LOG"

arg_after() {
  local want=$1
  shift
  while (( $# > 1 )); do
    [[ "$1" == "$want" ]] && { printf '%s\n' "$2"; return; }
    shift
  done
}

for a in "$@"; do
  if [[ "$a" == @* && -f "${a#@}" ]]; then
    sed 's/^/    > /' "${a#@}" >>"$STUB_LOG"
  fi
done

touch "$STUB_STATE"
query="$(arg_after --query "$@")"
sub=/subscriptions/0000/resourceGroups

case "$1 $2" in
  "account show") printf 'Test Subscription\n' ;;
  "vm list-skus") cat "$STUB_FIXTURES/list-skus.json" ;;
  "vm list-usage") cat "$STUB_FIXTURES/${STUB_USAGE:-list-usage.json}" ;;
  "group exists")
    name="$(arg_after --name "$@")"
    if [[ " ${STUB_EXISTING_GROUPS:-} " == *" $name "* ]]; then printf 'true\n'; else printf '%s\n' "${STUB_GROUP_EXISTS:-false}"; fi
    ;;
  "group list") printf '%s' "${STUB_TAGGED_GROUPS:-}" ;;
  "group show") printf '%s\n' "${STUB_GROUP_TAG:-}" ;;
  "resource list")
    if [[ "$*" == *--tag* ]]; then printf '%s' "${STUB_TAGGED_RESOURCES:-}"
    elif [[ "$query" == 'length(@)' ]]; then printf '0\n'
    else printf 'Microsoft.Compute/virtualMachines\targon\n'
    fi
    ;;
  "vm create")
    custom="$(arg_after --custom-data "$@")"
    [[ -n "$custom" ]] && cp "$custom" "$STUB_DIR/custom-data.yaml"
    ;;
  "vm show")
    [[ "${STUB_VM_EXISTS:-true}" == true ]] || exit 3
    case "$query" in
      *storageProfile.osDisk.managedDisk*) printf '/id/vm\n/id/disk\n/id/nic\n' ;;
      storageProfile.osDisk.osType) printf '%s\n' "${STUB_VM_OS:-Windows}" ;;
      id) printf '%s/rg-test/providers/Microsoft.Compute/virtualMachines/argon\n' "$sub" ;;
    esac
    ;;
  "network vnet")
    [[ "$3" == show ]] && printf '%s/rg-test/providers/Microsoft.Network/virtualNetworks/argon-vnet\n' "$sub"
    ;;
  "network nsg") [[ "$3" == show ]] && printf '/id/nsg\n' ;;
  "resource show") printf '/id/%s\n' "$(arg_after --name "$@")" ;;
  "rest "*)
    url="$(arg_after --url "$@")"
    if [[ "$url" == */bastionHosts/* && "${STUB_BASTION_FAIL:-0}" == 1 ]]; then
      echo "stub: Bastion Developer is not available" >&2
      exit 1
    fi
    if [[ "$url" == */deployments/* ]]; then
      name="${url##*/deployments/}"
      printf '%s\n' "${name%%\?*}" >>"$STUB_STATE"
    fi
    ;;
  "cognitiveservices usage") cat "$STUB_FIXTURES/foundry-usage.json" ;;
  "cognitiveservices account")
    case "$3" in
      show)
        [[ "${STUB_ACCOUNT_EXISTS:-true}" == true ]] || exit 3
        case "$query" in
          id) printf '%s/rg-foundry/providers/Microsoft.CognitiveServices/accounts/foundry-test\n' "$sub" ;;
          properties.endpoint) printf 'https://foundry-test.cognitiveservices.azure.com/\n' ;;
          *) cat "$STUB_FIXTURES/foundry-account.json" ;;
        esac
        ;;
      list-models) cat "$STUB_FIXTURES/list-models.json" ;;
      list-deleted) printf '%s\n' "${STUB_DELETED_FOUNDRY:-[]}" ;;
      keys) printf 'stub-key-0123\n' ;;
      deployment)
        name="$(arg_after --deployment-name "$@")"
        case "$4" in
          show) grep -qx -- "$name" "$STUB_STATE" && printf 'Succeeded\n' || exit 3 ;;
          create) printf '%s\n' "$name" >>"$STUB_STATE" ;;
          list) cat "$STUB_FIXTURES/foundry-deployments.json" ;;
        esac
        ;;
    esac
    ;;
esac
exit 0
