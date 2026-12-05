#!/usr/bin/env bash
# Create a Microsoft Foundry resource, deploy models to it, and export the
# connection details. Written for Azure Cloud Shell (bash). See azure/README.md.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source-path=SCRIPTDIR source=lib.sh
source "$here/lib.sh"

usage() {
  cat <<'EOF'
Usage: foundry.sh <command> [args]

Commands:
  up                 Create the Foundry resource (and project, if set)
  models [FILTER]    Show the models that the resource can deploy
  deploy             Deploy FOUNDRY_DEPLOYMENTS. If it is empty, ask which models
  list               Show the deployments, their capacity and rate limits
  undeploy NAME      Delete one deployment
  export             Write endpoint, key, deployments and limits to a local file
  push-to-sandbox    Copy the exported files to the sandbox VM
  clean              Delete the exported files from this shell
  down [--yes] [--purge]
                     Delete the Foundry resource. --purge also removes the
                     soft-deleted copy, so the name is free again

The script reads azure/azure.env. To use a different file, set AZURE_CONFIG.
EOF
}

load_config() {
  load_common_config
  : "${FOUNDRY_NAME:?FOUNDRY_NAME is not set}"
  FOUNDRY_RG="${FOUNDRY_RG:-rg-foundry}"
  FOUNDRY_LOCATION="${FOUNDRY_LOCATION:-eastus}"
  FOUNDRY_PROJECT="${FOUNDRY_PROJECT-}"
  FOUNDRY_SKU="${FOUNDRY_SKU:-GlobalStandard}"
  FOUNDRY_MODEL_FILTER="${FOUNDRY_MODEL_FILTER-}"
  FOUNDRY_API_VERSION="${FOUNDRY_API_VERSION:-2024-10-01}"
  FOUNDRY_WAIT_SECONDS="${FOUNDRY_WAIT_SECONDS:-600}"
  FOUNDRY_EXPORT_KEY="${FOUNDRY_EXPORT_KEY:-1}"
  FOUNDRY_OUT_DIR="${FOUNDRY_OUT_DIR:-${TMPDIR:-/tmp}/foundry-$FOUNDRY_NAME}"
  if ! declare -p FOUNDRY_DEPLOYMENTS >/dev/null 2>&1; then
    FOUNDRY_DEPLOYMENTS=()
  fi
  [[ "$(declare -p FOUNDRY_DEPLOYMENTS)" == "declare -a"* ]] ||
    die 'FOUNDRY_DEPLOYMENTS must be a Bash array, for example FOUNDRY_DEPLOYMENTS=("gpt-6.2-sol")'
  [[ "$FOUNDRY_NAME" =~ ^[a-z0-9][a-z0-9-]{1,62}$ ]] ||
    die "FOUNDRY_NAME must be 2-64 lowercase letters, digits or hyphens; it becomes <name>.services.ai.azure.com"
}

account() { az cognitiveservices account "$@" --name "$FOUNDRY_NAME" --resource-group "$FOUNDRY_RG"; }

account_exists() { account show --query id -o tsv >/dev/null 2>&1; }

# ── Model catalog ─────────────────────────────────────────────────────────────

# Prints one line per model and version that the resource can deploy:
# name, format, version, SKU names, default capacity of FOUNDRY_SKU, context
# window, output limit (TAB-separated; empty when the catalog does not say).
catalog() {
  if [[ -z "${catalog_cache:-}" ]]; then
    catalog_cache="$(account list-models -o json |
      jq -r --arg sku "$FOUNDRY_SKU" '
        .[]
        | [ .name, .format, (.version // ""),
            ([.skus[]?.name] | join(",")),
            (first(.skus[]? | select(.name == $sku) | .capacity.default) // "" | tostring),
            (.capabilities.maxContextToken // "" | tostring),
            (.capabilities.maxOutputToken // "" | tostring) ]
        | @tsv' | sort -t $'\t' -k1,1 -k3,3V)"
  fi
  printf '%s\n' "$catalog_cache"
}

# Latest version of each model, filtered by $1 (case-insensitive substring).
catalog_latest() {
  catalog | awk -F '\t' -v f="${1,,}" '
    f == "" || index(tolower($1), f) { last[$1] = $0; if (!($1 in seen)) { order[++n] = $1; seen[$1] = 1 } }
    END { for (i = 1; i <= n; i++) print last[order[i]] }'
}

# Prints the catalog line for model $1 at version $2 (latest if empty).
catalog_entry() {
  catalog | awk -F '\t' -v m="$1" -v v="$2" '$1 == m && (v == "" || $3 == v) { line = $0 } END { if (line) print line }'
}

# ── Deployments ───────────────────────────────────────────────────────────────

deployment_state() {
  account deployment show --deployment-name "$1" --query properties.provisioningState -o tsv 2>/dev/null || true
}

wait_for_deployment() {
  local name=$1 waited=0 state
  while :; do
    state="$(deployment_state "$name")"
    case "$state" in
      Succeeded) log "$name: Succeeded"; return 0 ;;
      Failed | Canceled) log "$name: $state"; return 1 ;;
    esac
    (( waited < FOUNDRY_WAIT_SECONDS )) || { log "$name: still ${state:-unknown} after ${FOUNDRY_WAIT_SECONDS}s"; return 1; }
    sleep 10
    waited=$((waited + 10))
  done
}

# Anthropic models need modelProviderData, which "az cognitiveservices account
# deployment create" cannot send. They are created with a direct ARM request.
deploy_anthropic() {
  local name=$1 version=$2 capacity=$3 account_id body
  : "${FOUNDRY_ORG_NAME:?FOUNDRY_ORG_NAME is not set (needed for Anthropic models)}"
  : "${FOUNDRY_INDUSTRY:?FOUNDRY_INDUSTRY is not set (needed for Anthropic models)}"
  : "${FOUNDRY_COUNTRY:?FOUNDRY_COUNTRY is not set (needed for Anthropic models)}"
  account_id="$(account show --query id -o tsv)"
  body="$(mktemp --suffix=.json)"
  jq -n --arg sku "$FOUNDRY_SKU" --argjson cap "$capacity" --arg model "$name" --arg ver "$version" \
    --arg org "$FOUNDRY_ORG_NAME" --arg ind "${FOUNDRY_INDUSTRY,,}" --arg cc "$FOUNDRY_COUNTRY" \
    '{ sku: { name: $sku, capacity: $cap },
       properties: { model: { format: "Anthropic", name: $model, version: $ver },
                     modelProviderData: { industry: $ind, organizationName: $org, countryCode: $cc } } }' \
    >"$body"
  az rest --method put \
    --url "https://management.azure.com${account_id}/deployments/${name}?api-version=${FOUNDRY_API_VERSION}" \
    --headers "Content-Type=application/json" --body @"$body" -o none
  rm -f "$body"
}

# Deploys one entry, "model[:version[:capacity]]". The deployment name is the
# model name, so clients can use the model ID as the deployment name.
deploy_one() {
  local spec=$1 name version capacity entry format skus default_capacity
  IFS=: read -r name version capacity <<<"$spec"
  entry="$(catalog_entry "$name" "${version:-}")"
  [[ -n "$entry" ]] || die "model $name${version:+ version $version} is not in the catalog of $FOUNDRY_NAME"
  IFS=$'\t' read -r _ format version skus default_capacity _ _ <<<"$entry"
  [[ ",$skus," == *",$FOUNDRY_SKU,"* ]] || die "$name has no $FOUNDRY_SKU SKU (available: $skus); set FOUNDRY_SKU"
  capacity="${capacity:-${default_capacity:-1}}"
  [[ "$capacity" =~ ^[0-9]+$ ]] || die "capacity for $name is not a number: $capacity"

  if [[ "$(deployment_state "$name")" == Succeeded ]]; then
    log "$name: already deployed; skipping"
    return 0
  fi
  log "deploying $name ($format, version $version, $FOUNDRY_SKU, capacity $capacity)"
  if [[ "${format,,}" == anthropic ]]; then
    deploy_anthropic "$name" "$version" "$capacity"
  else
    account deployment create --deployment-name "$name" \
      --model-name "$name" --model-version "$version" --model-format "$format" \
      --sku-name "$FOUNDRY_SKU" --sku-capacity "$capacity" -o none
  fi
  wait_for_deployment "$name"
}

# Shows a numbered list and reads the numbers to deploy from stdin. Fills the
# array "picked" with model names.
pick_models() {
  local -a rows
  mapfile -t rows < <(catalog_latest "$FOUNDRY_MODEL_FILTER")
  (( ${#rows[@]} > 0 )) || die "no models match FOUNDRY_MODEL_FILTER=\"$FOUNDRY_MODEL_FILTER\""
  local i name format version
  for i in "${!rows[@]}"; do
    IFS=$'\t' read -r name format version _ <<<"${rows[$i]}"
    printf '%3d  %-40s %-12s %s\n' "$((i + 1))" "$name" "$format" "$version" >&2
  done
  local answer n
  read -r -p "Numbers to deploy, separated by spaces: " answer || true
  picked=()
  for n in $answer; do
    if ! [[ "$n" =~ ^[0-9]+$ ]] || (( n < 1 || n > ${#rows[@]} )); then
      die "not a number from the list: $n"
    fi
    picked+=("$(cut -f 1 <<<"${rows[$((n - 1))]}")")
  done
  (( ${#picked[@]} > 0 )) || die "nothing selected"
}

# ── Commands ──────────────────────────────────────────────────────────────────

cmd_up() {
  ensure_group "$FOUNDRY_RG" "$FOUNDRY_LOCATION"
  if account_exists; then
    log "Foundry resource $FOUNDRY_NAME exists; updating tags only"
    az tag update --resource-id "$(account show --query id -o tsv)" \
      --operation Merge --tags "${tags[@]}" -o none
  else
    if [[ -n "$(az cognitiveservices account list-deleted \
      --query "[?name=='$FOUNDRY_NAME'].id" -o tsv 2>/dev/null)" ]]; then
      die "a soft-deleted resource named $FOUNDRY_NAME exists; recover it or run: foundry.sh down --purge"
    fi
    # Project management cannot be turned on after creation, so it is always on.
    log "creating Foundry resource $FOUNDRY_NAME in $FOUNDRY_LOCATION"
    account create --kind AIServices --sku S0 --location "$FOUNDRY_LOCATION" \
      --custom-domain "$FOUNDRY_NAME" --allow-project-management --assign-identity \
      --tags "${tags[@]}" --yes -o none
  fi
  if [[ -n "$FOUNDRY_PROJECT" ]]; then
    if account project show --project-name "$FOUNDRY_PROJECT" >/dev/null 2>&1; then
      log "project $FOUNDRY_PROJECT exists"
    else
      log "creating project $FOUNDRY_PROJECT"
      account project create --project-name "$FOUNDRY_PROJECT" --location "$FOUNDRY_LOCATION" -o none
    fi
  fi
  log "endpoint: $(account show --query properties.endpoint -o tsv)"
}

cmd_models() {
  catalog_latest "${1:-$FOUNDRY_MODEL_FILTER}" | awk -F '\t' '
    BEGIN { printf "%-40s %-12s %-12s %-28s %8s\n", "MODEL", "FORMAT", "VERSION", "SKUS", "CAPACITY" }
    { printf "%-40s %-12s %-12s %-28s %8s\n", $1, $2, $3, $4, $5 }'
}

cmd_deploy() {
  local -a specs=("${FOUNDRY_DEPLOYMENTS[@]}")
  if (( ${#specs[@]} == 0 )); then
    local -a picked
    pick_models
    specs=("${picked[@]}")
    printf '\nTo deploy these again without the list, put this line in azure.env:\n' >&2
    printf 'FOUNDRY_DEPLOYMENTS=(' >&2
    printf '"%s" ' "${specs[@]}" >&2
    printf ')\n\n' >&2
  fi
  local spec failed=0
  for spec in "${specs[@]}"; do
    deploy_one "$spec" || failed=$((failed + 1))
  done
  (( failed == 0 )) || die "$failed deployment(s) did not succeed; run: foundry.sh list"
}

cmd_list() {
  account deployment list -o json | jq -r '
    (["NAME", "MODEL", "VERSION", "SKU", "CAPACITY", "STATE", "RATE LIMITS"] | @tsv),
    (.[] | [ .name, .properties.model.name, .properties.model.version, .sku.name,
             (.sku.capacity | tostring), .properties.provisioningState,
             ([.properties.rateLimits[]? | "\(.count) \(.key)/\(.renewalPeriod)s"] | join(", ")) ]
         | @tsv)' | awk -F '\t' '{ printf "%-32s %-28s %-12s %-16s %8s %-10s %s\n", $1, $2, $3, $4, $5, $6, $7 }'
}

cmd_undeploy() {
  local name=${1:-}
  [[ -n "$name" ]] || die "usage: foundry.sh undeploy NAME"
  account deployment delete --deployment-name "$name" -o none
  log "deleted deployment $name"
}

# Writes two files to FOUNDRY_OUT_DIR:
#   foundry-connection.env  endpoint, key, deployments, rate limits and quota
#   copilot-models.json  Azure models for VS Code (Chat: Manage Language Models)
cmd_export() {
  local endpoint openai_endpoint key="" deployments usage
  endpoint="$(account show --query properties.endpoint -o tsv)"
  openai_endpoint="$(account show -o json |
    jq -r '.properties.endpoints // {} | to_entries | map(select(.value | test("openai.azure.com"))) | first.value // empty')"
  if [[ "$FOUNDRY_EXPORT_KEY" == 1 ]]; then
    key="$(account keys list --query key1 -o tsv 2>/dev/null || true)"
    [[ -n "$key" ]] || log "warning: no API key (local authentication may be off); use Entra ID"
  fi
  deployments="$(account deployment list -o json)"
  usage="$(az cognitiveservices usage list --location "$FOUNDRY_LOCATION" -o json 2>/dev/null || printf '[]')"

  (umask 077 && mkdir -p "$FOUNDRY_OUT_DIR")
  local env_file="$FOUNDRY_OUT_DIR/foundry-connection.env" models_file="$FOUNDRY_OUT_DIR/copilot-models.json"
  (
    umask 077
    {
      printf "# Foundry resource %s in %s. Written %s.\n" "$FOUNDRY_NAME" "$FOUNDRY_LOCATION" "$(date -u +%Y-%m-%dT%H:%MZ)"
      printf "# Contains an API key if FOUNDRY_API_KEY is set. Delete this file after use.\n"
      printf "FOUNDRY_RESOURCE='%s'\n" "$FOUNDRY_NAME"
      printf "FOUNDRY_ENDPOINT='%s'\n" "$endpoint"
      if [[ -n "$openai_endpoint" ]]; then printf "FOUNDRY_OPENAI_ENDPOINT='%s'\n" "$openai_endpoint"; fi
      if [[ -n "$key" ]]; then printf "FOUNDRY_API_KEY='%s'\n" "$key"; fi
      printf "FOUNDRY_DEPLOYMENT_NAMES='%s'\n" "$(jq -r '[.[].name] | join(" ")' <<<"$deployments")"
      printf "\n# Deployments: name | model | version | SKU | capacity | state | rate limits\n"
      jq -r '.[] | "#   \(.name) | \(.properties.model.name) | \(.properties.model.version) | \(.sku.name) | \(.sku.capacity) | \(.properties.provisioningState) | \([.properties.rateLimits[]? | "\(.count) \(.key)/\(.renewalPeriod)s"] | join(", "))"' <<<"$deployments"
      printf "\n# Quota in %s for the deployed models: name | used | limit\n" "$FOUNDRY_LOCATION"
      jq -r --argjson d "$deployments" '
        ($d | map(.properties.model.name | ascii_downcase)) as $models
        | .[] | select(.name.value as $n | any($models[]; . as $m | ($n | ascii_downcase | contains($m))))
        | "#   \(.name.value) | \(.currentValue) | \(.limit)"' <<<"$usage"
    } >"$env_file"
  )

  local catalog_json
  catalog_json="$(catalog | jq -R -s 'split("\n") | map(select(length > 0) | split("\t")
    | {key: "\(.[0])@\(.[2])", value: {format: .[1], ctx: .[5], out: .[6]}}) | from_entries')"
  (
    umask 077
    jq --arg url "${openai_endpoint:-$endpoint}" --argjson cat "$catalog_json" '
      [ { name: "Foundry", vendor: "azure",
          models: [ .[]
            | ($cat["\(.properties.model.name)@\(.properties.model.version)"] // {}) as $c
            | select(($c.format // .properties.model.format) == "OpenAI")
            | ($c.ctx | tonumber? // 128000) as $ctx
            | ($c.out | tonumber? // 16384) as $out
            | { id: .name, name: .name, url: $url, toolCalling: true, vision: false,
                maxInputTokens: ($ctx - $out), maxOutputTokens: $out } ] } ]' \
      <<<"$deployments" >"$models_file"
  )
  log "wrote $env_file (mode 600)"
  log "wrote $models_file ($(jq '.[0].models | length' "$models_file") OpenAI-format deployment(s))"
}

# Copies the exported files to the sandbox VM that the sandbox section of the
# config names. Refuses when that section is empty or the VM does not exist.
# Windows: C:\setup, readable by Administrators and SYSTEM only.
# Ubuntu: ~/.config/foundry of ADMIN_USER, mode 600. The login shell reads it.
cmd_push_to_sandbox() {
  local env_file="$FOUNDRY_OUT_DIR/foundry-connection.env" models_file="$FOUNDRY_OUT_DIR/copilot-models.json"
  if [[ -z "${RG:-}" || -z "${VM_NAME:-}" || -z "${ADMIN_USER:-}" ]]; then
    die "no sandbox in the config (RG, VM_NAME and ADMIN_USER are needed); nothing pushed"
  fi
  local os
  os="$(az vm show --resource-group "$RG" --name "$VM_NAME" --query storageProfile.osDisk.osType -o tsv 2>/dev/null || true)"
  [[ -n "$os" ]] || die "VM $VM_NAME not found in $RG; nothing pushed"
  [[ -f "$env_file" ]] || die "nothing to push; run: foundry.sh export"

  local dir script
  dir="$(mktemp -d)"
  script="$dir/push"
  if [[ "${os,,}" == windows ]]; then
    {
      ps_write_file "$env_file" 'C:\setup\foundry-connection.env' private
      ps_write_file "$models_file" 'C:\setup\copilot-models.json' private
    } >"$script"
    log "copying the Foundry files to C:\\setup on $VM_NAME"
    vm_run_script "$RG" "$VM_NAME" "$script" windows
    log "next, on the VM: C:\\setup\\setup-windows.ps1 -FoundryEnv C:\\setup\\foundry-connection.env"
  else
    sh_write_file "$env_file" "/home/$ADMIN_USER/.config/foundry/foundry-connection.env" "$ADMIN_USER" >"$script"
    log "copying foundry-connection.env to ~/.config/foundry on $VM_NAME"
    vm_run_script "$RG" "$VM_NAME" "$script" linux
    log "new login shells on $VM_NAME read the values; in an open shell, run: exec bash"
  fi
  rm -rf "$dir"
}

cmd_clean() {
  rm -rf "$FOUNDRY_OUT_DIR"
  log "deleted $FOUNDRY_OUT_DIR"
}

cmd_down() {
  local yes="" purge=0 arg
  for arg in "$@"; do
    case "$arg" in
      --yes) yes=--yes ;;
      --purge) purge=1 ;;
      *) die "unknown option: $arg" ;;
    esac
  done
  if account_exists; then
    log "this deletes Foundry resource $FOUNDRY_NAME and all its deployments"
    confirm_name "$FOUNDRY_NAME" "$yes"
    account delete -o none
    log "deleted $FOUNDRY_NAME (soft-deleted; the name stays reserved until purged)"
  else
    log "Foundry resource $FOUNDRY_NAME does not exist"
  fi
  if (( purge )); then
    az cognitiveservices account purge --name "$FOUNDRY_NAME" --resource-group "$FOUNDRY_RG" \
      --location "$FOUNDRY_LOCATION" -o none
    log "purged $FOUNDRY_NAME"
  fi
  delete_group_if_ours_and_empty "$FOUNDRY_RG"
}

main() {
  local cmd="${1:-}"
  shift || true
  case "$cmd" in
    up | models | deploy | list | undeploy | export | push-to-sandbox | clean | down) ;;
    '' | -h | --help | help) usage; return ;;
    *) usage >&2; die "unknown command: $cmd" ;;
  esac
  require_tools sort
  load_config
  case "$cmd" in
    up) cmd_up ;;
    models) cmd_models "$@" ;;
    deploy) cmd_deploy ;;
    list) cmd_list ;;
    undeploy) cmd_undeploy "$@" ;;
    export) cmd_export ;;
    push-to-sandbox) cmd_push_to_sandbox ;;
    clean) cmd_clean ;;
    down) cmd_down "$@" ;;
  esac
}

main "$@"
