#!/usr/bin/env bash
# Offline tests for sandbox.sh, foundry.sh and clean.sh. A stub `az` on PATH
# serves fixture JSON and records each call, so no Azure access is needed.
# Run: azure/tests/run.sh
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
sandbox="$here/../sandbox.sh"
foundry="$here/../foundry.sh"
clean="$here/../clean.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

export STUB_FIXTURES="$here/fixtures"
export STUB_LOG="$work/az.log"
export STUB_STATE="$work/deployments.state"
export STUB_DIR="$work"
mkdir -p "$work/bin"
cp "$here/stub-az.sh" "$work/bin/az"
chmod +x "$work/bin/az"
export PATH="$work/bin:$PATH"
export AZURE_CONFIG="$work/azure.env"
password='Passw0rd!Passw0rd'

# Writes azure.env and clears the call log. $1 holds more lines.
write_config() {
  cat >"$AZURE_CONFIG" <<CONFIG
RG="rg-test"
LOCATION="testregion"
VM_NAME="argon"
ADMIN_USER="devadmin"
VM_SIZE="auto"
VM_SIZE_PREFIX="Standard_FX"
FOUNDRY_NAME="foundry-test"
FOUNDRY_OUT_DIR="$work/out"
FOUNDRY_WAIT_SECONDS="0"
${1:-}
CONFIG
  : >"$STUB_LOG"
  : >"$STUB_STATE"
  rm -f "$work/custom-data.yaml"
}

failures=0
pass() { printf 'ok   %s\n' "$1"; }
fail() { printf 'FAIL %s\n' "$1"; failures=$((failures + 1)); }
expect() {
  local name=$1
  shift
  if "$@"; then pass "$name"; else fail "$name"; fi
}
expect_not() {
  local name=$1
  shift
  if "$@"; then fail "$name"; else pass "$name"; fi
}
has() { grep -q -- "$2" <<<"$1"; }
quiet() { "$@" >/dev/null 2>&1; }
logged() { grep -q -- "$1" "$STUB_LOG"; }

# ── sandbox.sh: sizes ─────────────────────────────────────────────────────────

# Smallest first; constrained-core, Gen1-only and location-restricted sizes
# are excluded; a zone-only restriction does not exclude a size.
write_config
out="$("$sandbox" sizes)"
first="$(sed -n 2p <<<"$out" | awk '{print $1}')"
expect "sizes: smallest first (got $first)" test "$first" = Standard_FX2ms_v2
expect_not "sizes: constrained-core excluded" has "$out" Standard_FX4-2ms_v2
expect_not "sizes: Gen1-only excluded" has "$out" Standard_FX1gen1
expect_not "sizes: location-restricted excluded" has "$out" Standard_FX1restricted
expect_not "sizes: prefix filter" has "$out" Standard_D2s_v5
expect "sizes: zone-only restriction kept" has "$out" Standard_FX8mds_v2
write_config 'VM_MIN_MEMORY_GB="50"'
first="$("$sandbox" sizes | sed -n 2p | awk '{print $1}')"
expect "sizes: memory floor applied (got $first)" test "$first" = Standard_FX4ms_v2
write_config 'VM_MIN_MEMORY_GB="lots"'
expect_not "sizes: non-numeric memory floor rejected" quiet "$sandbox" sizes

# ── sandbox.sh: config checks ─────────────────────────────────────────────────

write_config 'SANDBOX_OS="macos"'
expect_not "config: unknown SANDBOX_OS rejected" quiet "$sandbox" sizes
write_config 'ADMIN_USER="Admin User"'
expect_not "config: bad ADMIN_USER rejected" quiet "$sandbox" sizes
write_config 'LINUX_APT_PACKAGES=("git; rm -rf /")'
expect_not "config: bad apt package name rejected" quiet "$sandbox" sizes
write_config 'TAGS=("managed-by=x")'
expect_not "tags: managed-by in TAGS rejected" quiet "$sandbox" sizes
write_config 'TAGS=("novalue")'
expect_not "tags: entry without = rejected" quiet "$sandbox" sizes
write_config 'TAGS="owner=jane"'
expect_not "tags: string instead of array rejected" quiet "$sandbox" sizes
expect "config: no az call on bad config" test ! -s "$STUB_LOG"

# ── sandbox.sh: up, Windows ───────────────────────────────────────────────────

write_config 'TAGS=("owner=Jane Doe")
MANAGED_BY="custom"
GIT_TOKEN="tok/en&1"
GIT_REPOS=("https://github.com/example/one.git")'
"$sandbox" up <<<"$password" >/dev/null 2>&1 && status=0 || status=$?
expect "up windows: succeeds (exit $status)" test "$status" -eq 0
want='--tags|managed-by=custom|owner=Jane Doe|'
expect "up: resource group tagged" logged "^group|create|.*$want"
expect "up: subnet with default outbound access" logged '^network|vnet|subnet|create|.*--default-outbound|true|'
expect "up: NSG rule for RDP" logged '^network|nsg|rule|create|.*--destination-port-ranges|3389|'
expect "up: VM without public IP" logged '^vm|create|.*--public-ip-address||'
expect "up: VM uses the NSG and subnet" logged '^vm|create|.*--vnet-name|argon-vnet|--subnet|default|--nsg|argon-nsg|'
expect_not "up: no custom data on Windows" logged '^vm|create|.*--custom-data|'
expect "up: Bastion Developer requested" logged '^rest|--method|put|.*/bastionHosts/argon-bastion?api-version='
expect "up: Bastion body uses Developer" logged '"name": "Developer"'
count="$(grep -c "^tag|update|.*--operation|Merge|$want" "$STUB_LOG" || true)"
expect "up: 7 resources tagged (got $count)" test "$count" -eq 7
expect "up: setup script staged" logged 'WriteAllBytes("C:\\setup\\setup-windows.ps1"'
expect "up: config staged privately" logged 'icacls "C:\\setup\\setup-config.json" /inheritance:r'
expect "up: first-sign-in task registered" logged 'Register-ScheduledTask -TaskName "sandbox-setup"'
# shellcheck disable=SC2016  # PowerShell text, matched literally
expect "up: task runs as ADMIN_USER" logged '$user = "$env:COMPUTERNAME\\devadmin"'
config_b64="$(grep -o 'WriteAllBytes("C:\\setup\\setup-config.json", \[Convert\]::FromBase64String("[^"]*")' "$STUB_LOG" |
  sed 's/.*FromBase64String("//; s/")$//')"
config_json="$(base64 -d <<<"$config_b64")"
expect "up: config carries token unchanged" test "$(jq -r .gitToken <<<"$config_json")" = 'tok/en&1'
expect "up: config carries repos" test "$(jq -r '.repos[0]' <<<"$config_json")" = https://github.com/example/one.git
expect "up: config default packages" test "$(jq -r '.packages | join(",")' <<<"$config_json")" = Git.Git,Microsoft.VisualStudioCode,Typst.Typst,astral-sh.uv,pnpm.pnpm,Starship.Starship
expect "up: config default Nerd Font" test "$(jq -r .nerdFont <<<"$config_json")" = FiraCode
expect "up: config Starship on" test "$(jq -r .starship <<<"$config_json")" = true
expect "up: config Starship preset" test "$(jq -r .starshipPreset <<<"$config_json")" = catppuccin-powerline
expect "up: connect link looked up" logged '^vm|show|.*--query|id|'

# up: Bastion Developer not available prints a warning and continues.
write_config
err="$(STUB_BASTION_FAIL=1 "$sandbox" up <<<"$password" 2>&1 >/dev/null)" && status=0 || status=$?
expect "up: Bastion failure does not stop up (exit $status)" test "$status" -eq 0
expect "up: Bastion failure warning" has "$err" 'warning: Bastion Developer is not available'
expect "up: setup still staged after Bastion failure" logged 'Register-ScheduledTask'

# up: an existing resource group is used, not created.
write_config
STUB_GROUP_EXISTS=true "$sandbox" up <<<"$password" >/dev/null 2>&1 || true
expect_not "up: existing resource group not created" logged '^group|create|'
expect "up: default managed-by value" logged '--tags|managed-by=cloud-azure|'

# up: quota failure stops before the password prompt.
write_config
err="$(STUB_USAGE=list-usage-full.json "$sandbox" up </dev/null 2>&1)" && status=0 || status=$?
expect "up: quota failure exits non-zero (exit $status)" test "$status" -ne 0
expect "up: quota message" has "$err" 'quota standardFXmsv2Family'

# ── sandbox.sh: up, Ubuntu ────────────────────────────────────────────────────

write_config 'SANDBOX_OS="linux"
GIT_AUTHOR_NAME="Jane Doe"
GIT_TOKEN="tok '"'"'quote"
GIT_REPOS=("https://github.com/example/one.git" "https://dev.azure.com/org/p/_git/two")
LINUX_APT_PACKAGES=("git" "tmux")
LINUX_NEOVIM_VERSION="v0.12.5"
LINUX_UV_VERSION="0.9.5"
LINUX_PNPM="0"'
"$sandbox" up <<<"$password" >/dev/null 2>&1 && status=0 || status=$?
expect "up linux: succeeds (exit $status)" test "$status" -eq 0
expect "up linux: Ubuntu image" logged '^vm|create|.*--image|Canonical:ubuntu-24_04-lts:server:latest|'
expect "up linux: password authentication" logged '^vm|create|.*--authentication-type|password|'
expect "up linux: NSG rule for SSH" logged '^network|nsg|rule|create|.*--destination-port-ranges|22|'
expect_not "up linux: no Windows staging" logged 'Register-ScheduledTask'
cloud_init="$work/custom-data.yaml"
expect "up linux: custom data passed" test -f "$cloud_init"
expect "up linux: cloud-config header" test "$(head -n 1 "$cloud_init")" = '#cloud-config'
expect "up linux: apt packages listed" grep -qx '  - tmux' "$cloud_init"
env_b64="$(awk '/path: \/opt\/sandbox\/setup.env/ { f = 1 } f && /content:/ { print $2; exit }' "$cloud_init")"
base64 -d <<<"$env_b64" >"$work/setup.env"
(
  # shellcheck source=/dev/null
  source "$work/setup.env"
  [[ "$GIT_TOKEN" == "tok 'quote" ]] && [[ "${#GIT_REPOS[@]}" == 2 ]] &&
    [[ "$GIT_AUTHOR_NAME" == "Jane Doe" ]] && [[ "$NEOVIM_VERSION" == v0.12.5 ]] && [[ "$ADMIN_USER" == devadmin ]] &&
    [[ "$UV" == 1 && "$UV_VERSION" == 0.9.5 && "$PNPM" == 0 ]] &&
    [[ "$NERD_FONT" == FiraCode && "$STARSHIP" == 1 && "$TMUX_CATPPUCCIN" == 1 ]] &&
    [[ "$STARSHIP_PRESET" == no-nerd-font ]]
) && status=0 || status=$?
expect "up linux: setup values survive quoting" test "$status" -eq 0
script_b64="$(awk '/path: \/opt\/sandbox\/setup-linux.sh/ { f = 1 } f && /content:/ { print $2; exit }' "$cloud_init")"
expect "up linux: setup script embedded unchanged" cmp -s <(base64 -d <<<"$script_b64") "$here/../setup-linux.sh"

# stage on Ubuntu runs the setup through run-command.
write_config 'SANDBOX_OS="linux"'
"$sandbox" stage >/dev/null 2>&1 && status=0 || status=$?
expect "stage linux: succeeds (exit $status)" test "$status" -eq 0
expect "stage linux: RunShellScript" logged '^vm|run-command|invoke|.*--command-id|RunShellScript|'
expect "stage linux: runs setup script" logged '> bash /opt/sandbox/setup-linux.sh'

# ── sandbox.sh: down ──────────────────────────────────────────────────────────

write_config
STUB_GROUP_EXISTS=true STUB_GROUP_TAG=cloud-azure "$sandbox" down --yes >/dev/null 2>&1 && status=0 || status=$?
expect "down: succeeds (exit $status)" test "$status" -eq 0
expect "down: VM deleted" logged '^vm|delete|'
expect "down: Bastion deleted" logged '^resource|delete|.*--name|argon-bastion|'
expect "down: network deleted" logged '^network|vnet|delete|'
expect "down: own empty group deleted" logged '^group|delete|--name|rg-test|'
write_config
STUB_GROUP_EXISTS=true STUB_GROUP_TAG=other "$sandbox" down --yes >/dev/null 2>&1 || true
expect_not "down: foreign group kept" logged '^group|delete|'

expect_not "sandbox: unknown command rejected" quiet "$sandbox" bogus

# ── foundry.sh ────────────────────────────────────────────────────────────────

anthropic='FOUNDRY_ORG_NAME="Example Org"
FOUNDRY_INDUSTRY="Technology"
FOUNDRY_COUNTRY="IN"'

# models: one line per model, latest version; filter is case-insensitive.
write_config
out="$("$foundry" models)"
expect "foundry models: latest version shown" has "$out" 'claude-opus-9 .* 2 '
expect_not "foundry models: older version hidden" has "$out" 'claude-opus-9 .* 1 '
out="$("$foundry" models GPT)"
expect "foundry models: filter keeps match" has "$out" gpt-test
expect_not "foundry models: filter drops others" has "$out" claude-opus-9

# deploy from FOUNDRY_DEPLOYMENTS: Anthropic through az rest with
# modelProviderData and the latest version; others through deployment create.
write_config "FOUNDRY_DEPLOYMENTS=(\"claude-opus-9\" \"gpt-test:2026-01-01:25\")
$anthropic"
"$foundry" deploy </dev/null >/dev/null 2>&1 && status=0 || status=$?
expect "foundry deploy: succeeds (exit $status)" test "$status" -eq 0
expect "foundry deploy: Anthropic uses az rest" logged '^rest|--method|put|.*/deployments/claude-opus-9?api-version='
expect "foundry deploy: Anthropic latest version" logged '"version": "2"'
expect "foundry deploy: industry lowercased" logged '"industry": "technology"'
expect "foundry deploy: organization sent" logged '"organizationName": "Example Org"'
expect "foundry deploy: default capacity" logged '"capacity": 50'
expect "foundry deploy: OpenAI uses deployment create" \
  logged '^cognitiveservices|account|deployment|create|.*--model-name|gpt-test|--model-version|2026-01-01|--model-format|OpenAI|--sku-name|GlobalStandard|--sku-capacity|25|'
: >"$STUB_LOG"
"$foundry" deploy </dev/null >/dev/null 2>&1 || true
expect_not "foundry deploy: idempotent" logged '^cognitiveservices|account|deployment|create|'

write_config 'FOUNDRY_DEPLOYMENTS=("claude-opus-9")'
expect_not "foundry deploy: Anthropic needs provider data" quiet "$foundry" deploy
expect_not "foundry deploy: no request without provider data" logged '^rest|'
write_config 'FOUNDRY_DEPLOYMENTS=("phi-test")'
err="$("$foundry" deploy 2>&1 </dev/null)" || true
expect "foundry deploy: missing SKU reported" has "$err" 'has no GlobalStandard SKU'

# deploy with an empty list: pick by number from stdin, print the array line.
write_config "$anthropic"
err="$("$foundry" deploy <<<'2' 2>&1 >/dev/null)" && status=0 || status=$?
expect "foundry pick: succeeds (exit $status)" test "$status" -eq 0
expect "foundry pick: second model deployed" logged '^cognitiveservices|account|deployment|create|.*--model-name|gpt-test|'
expect "foundry pick: array line printed" has "$err" 'FOUNDRY_DEPLOYMENTS=("gpt-test" )'
expect_not "foundry pick: bad number rejected" quiet "$foundry" deploy <<<'9'

# export: connection file with key, deployments and limits, mode 600; Copilot
# model list holds only the OpenAI deployment, with limits from the catalog.
write_config
"$foundry" export >/dev/null 2>&1 && status=0 || status=$?
expect "foundry export: succeeds (exit $status)" test "$status" -eq 0
envfile="$work/out/foundry-connection.env"
expect "foundry export: mode 600" test "$(stat -c %a "$envfile")" = 600
expect "foundry export: key written" grep -q "^FOUNDRY_API_KEY='stub-key-0123'$" "$envfile"
expect "foundry export: OpenAI endpoint" grep -q "^FOUNDRY_OPENAI_ENDPOINT='https://foundry-test.openai.azure.com/'$" "$envfile"
expect "foundry export: rate limits" grep -q '#   gpt-test | gpt-test | 2026-01-01 | GlobalStandard | 25 | Succeeded | 25 request/10s, 25000 token/60s' "$envfile"
expect "foundry export: quota line" grep -q '#   AIServices.GlobalStandard.gpt-test | 25 | 1000' "$envfile"
expect_not "foundry export: unrelated quota skipped" grep -q other-model "$envfile"
models="$work/out/copilot-models.json"
expect "foundry export: one Copilot model" test "$(jq '.[0].models | length' "$models")" = 1
expect "foundry export: output limit from catalog" test "$(jq '.[0].models[0].maxOutputTokens' "$models")" = 128000
expect "foundry export: input fits context" test "$(jq '.[0].models[0].maxInputTokens' "$models")" = 272000
expect_not "foundry export: no key in Copilot file" grep -q stub-key "$models"
write_config 'FOUNDRY_EXPORT_KEY="0"'
"$foundry" export >/dev/null 2>&1 || true
expect_not "foundry export: key omitted when disabled" grep -q FOUNDRY_API_KEY= "$envfile"

# push-to-sandbox: Windows target, Ubuntu target, and refusals.
write_config
"$foundry" export >/dev/null 2>&1
"$foundry" push-to-sandbox >/dev/null 2>&1 && status=0 || status=$?
expect "push windows: succeeds (exit $status)" test "$status" -eq 0
expect "push windows: env file target" logged 'WriteAllBytes("C:\\setup\\foundry-connection.env"'
expect "push windows: ACL restricted" logged 'icacls "C:\\setup\\foundry-connection.env" /inheritance:r'
# shellcheck disable=SC2016  # PowerShell text, matched literally
expect "push windows: script removes its copy" logged 'Remove-Item -LiteralPath $PSCommandPath'
write_config
"$foundry" export >/dev/null 2>&1
STUB_VM_OS=Linux "$foundry" push-to-sandbox >/dev/null 2>&1 && status=0 || status=$?
expect "push linux: succeeds (exit $status)" test "$status" -eq 0
expect "push linux: RunShellScript" logged '^vm|run-command|invoke|.*--command-id|RunShellScript|'
expect "push linux: home target" logged '/home/devadmin/.config/foundry/foundry-connection.env'
expect "push linux: mode 600" logged 'chmod 600 /home/devadmin/.config/foundry/foundry-connection.env'
cat >"$AZURE_CONFIG" <<CONFIG
FOUNDRY_NAME="foundry-test"
FOUNDRY_OUT_DIR="$work/out"
CONFIG
: >"$STUB_LOG"
err="$("$foundry" push-to-sandbox 2>&1)" && status=0 || status=$?
expect "push: refuses without sandbox config (exit $status)" test "$status" -ne 0
expect "push: refusal names the reason" has "$err" 'no sandbox in the config'
expect_not "push: nothing sent without sandbox" logged '^vm|run-command|'
write_config
err="$(STUB_VM_EXISTS=false "$foundry" push-to-sandbox 2>&1)" && status=0 || status=$?
expect "push: refuses without VM (exit $status)" test "$status" -ne 0
expect_not "push: nothing sent without VM" logged '^vm|run-command|'

"$foundry" clean >/dev/null 2>&1
expect "foundry clean: directory removed" test ! -e "$work/out"
expect_not "foundry: unknown command rejected" quiet "$foundry" bogus

# ── clean.sh ──────────────────────────────────────────────────────────────────

deleted='[{"name":"foundry-test","location":"eastus","id":"/subscriptions/0000/providers/Microsoft.CognitiveServices/locations/eastus/resourceGroups/rg-foundry/deletedAccounts/foundry-test"}]'
tagged_resource=$'/subscriptions/0000/resourceGroups/rg-other/providers/x/y/stray\trg-other\n/subscriptions/0000/resourceGroups/rg-test/providers/x/y/inside\trg-test\n'
write_config 'FOUNDRY_RG="rg-foundry"'
mkdir -p "$work/out" && touch "$work/out/foundry-connection.env"
out="$(STUB_EXISTING_GROUPS="rg-test rg-foundry" STUB_TAGGED_GROUPS=$'rg-tagged\nrg-test\n' \
  STUB_TAGGED_RESOURCES="$tagged_resource" STUB_DELETED_FOUNDRY="$deleted" "$clean" --dry-run 2>&1)" && status=0 || status=$?
expect "clean dry-run: succeeds (exit $status)" test "$status" -eq 0
expect "clean dry-run: named group listed" has "$out" '^  rg-test$'
expect "clean dry-run: Foundry group listed" has "$out" '^  rg-foundry$'
expect "clean dry-run: tagged group listed" has "$out" '^  rg-tagged$'
count="$(grep -c '^  rg-test$' <<<"$out" || true)"
expect "clean dry-run: group listed once (got $count)" test "$count" -eq 1
expect "clean dry-run: group contents listed" has "$out" 'Microsoft.Compute/virtualMachines'
expect "clean dry-run: stray tagged resource listed" has "$out" 'rg-other/providers/x/y/stray'
expect_not "clean dry-run: resource inside listed group not repeated" has "$out" 'providers/x/y/inside'
expect "clean dry-run: soft-deleted Foundry listed" has "$out" '^  foundry-test$'
expect "clean dry-run: local files listed" has "$out" "$work/out"
expect_not "clean dry-run: nothing deleted" logged 'delete|'
expect_not "clean dry-run: nothing purged" logged 'purge|'
expect "clean dry-run: local files kept" test -e "$work/out"

err="$(STUB_EXISTING_GROUPS="rg-test" "$clean" <<<'no' 2>&1)" && status=0 || status=$?
expect "clean: wrong confirmation aborts (exit $status)" test "$status" -ne 0
expect_not "clean: nothing deleted after abort" logged 'delete|'

write_config 'FOUNDRY_RG="rg-foundry"'
mkdir -p "$work/out"
STUB_EXISTING_GROUPS="rg-test rg-foundry" STUB_TAGGED_GROUPS=$'rg-tagged\n' \
  STUB_TAGGED_RESOURCES="$tagged_resource" STUB_DELETED_FOUNDRY="$deleted" "$clean" <<<'delete' >/dev/null 2>&1 && status=0 || status=$?
expect "clean: succeeds (exit $status)" test "$status" -eq 0
for g in rg-test rg-foundry rg-tagged; do
  expect "clean: group $g deleted" logged "^group|delete|--name|$g|"
done
expect "clean: stray resource deleted" logged '^resource|delete|--ids|/subscriptions/0000/resourceGroups/rg-other/providers/x/y/stray|'
expect "clean: Foundry purged" logged '^cognitiveservices|account|purge|--name|foundry-test|--location|eastus|--resource-group|rg-foundry|'
expect "clean: local files deleted" test ! -e "$work/out"

(( failures == 0 )) || { printf '%d test(s) failed\n' "$failures"; exit 1; }
printf 'all tests passed\n'
