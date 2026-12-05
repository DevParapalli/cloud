#!/usr/bin/env bash
# Stub for the Azure CLI, used by tests/run.sh. It appends each call to
# $STUB_LOG as one line, with "|" after each argument. It also appends the
# contents of each "@file" argument. It prints fixture output for the calls
# that vm.sh and foundry.sh read, and records deployments in $STUB_STATE.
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

case "$1 $2" in
  "vm list-skus") cat "$STUB_FIXTURES/list-skus.json" ;;
  "vm list-usage") cat "$STUB_FIXTURES/${STUB_USAGE:-list-usage.json}" ;;
  "group exists") printf '%s\n' "${STUB_GROUP_EXISTS:-false}" ;;
  "vm show")
    if [[ "$*" == *storageProfile* ]]; then
      printf '/id/vm\n/id/disk\n/id/nic\n'
    fi
    ;;
  "network public-ip") [[ "$3" == show ]] && printf '/id/pip\n' ;;
  "network vnet") [[ "$3" == show ]] && printf '/id/vnet\n' ;;
  "network nsg") [[ "$3" == show ]] && printf '/id/nsg\n' ;;
  "resource show") printf '/id/schedule\n' ;;
  "rest "*)
    url="$(arg_after --url "$@")"
    name="${url##*/deployments/}"
    printf '%s\n' "${name%%\?*}" >>"$STUB_STATE"
    ;;
  "cognitiveservices usage") cat "$STUB_FIXTURES/foundry-usage.json" ;;
  "cognitiveservices account")
    case "$3" in
      show)
        [[ "${STUB_ACCOUNT_EXISTS:-true}" == true ]] || exit 3
        case "$query" in
          id) printf '/subscriptions/0000/resourceGroups/rg-foundry/providers/Microsoft.CognitiveServices/accounts/foundry-test\n' ;;
          properties.endpoint) printf 'https://foundry-test.cognitiveservices.azure.com/\n' ;;
          *) cat "$STUB_FIXTURES/foundry-account.json" ;;
        esac
        ;;
      list-models) cat "$STUB_FIXTURES/list-models.json" ;;
      list-deleted) ;;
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
