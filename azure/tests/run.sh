#!/usr/bin/env bash
# Offline tests for vm.sh and foundry.sh. A stub `az` on PATH serves fixture JSON and records
# each call, so no Azure access is needed. Run: azure/tests/run.sh
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
vm="$here/../vm.sh"
foundry="$here/../foundry.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

export STUB_FIXTURES="$here/fixtures"
export STUB_LOG="$work/az.log"
export STUB_STATE="$work/deployments.state"
mkdir -p "$work/bin"
cp "$here/stub-az.sh" "$work/bin/az"
chmod +x "$work/bin/az"
export PATH="$work/bin:$PATH"
export AZURE_CONFIG="$work/azure.env"

# Writes vm.env and clears the call log. $1 is RDP_SOURCE; $2 holds more lines.
write_config() {
  cat >"$AZURE_CONFIG" <<CONFIG
RG="rg-test"
LOCATION="testregion"
VM_NAME="argon"
ADMIN_USER="devadmin"
RDP_SOURCE="$1"
VM_SIZE="auto"
VM_SIZE_PREFIX="Standard_FX"
FOUNDRY_NAME="foundry-test"
FOUNDRY_OUT_DIR="$work/out"
FOUNDRY_WAIT_SECONDS="0"
${2:-}
CONFIG
  : >"$STUB_LOG"
  : >"$STUB_STATE"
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

# sizes: smallest first; constrained-core, Gen1-only and location-restricted
# sizes are excluded; a zone-only restriction does not exclude a size.
write_config "203.0.113.10/32"
out="$("$vm" sizes)"
first="$(sed -n 2p <<<"$out" | awk '{print $1}')"
expect "sizes: smallest first (got $first)" test "$first" = Standard_FX2ms_v2
expect_not "sizes: constrained-core excluded" has "$out" Standard_FX4-2ms_v2
expect_not "sizes: Gen1-only excluded" has "$out" Standard_FX1gen1
expect_not "sizes: location-restricted excluded" has "$out" Standard_FX1restricted
expect_not "sizes: prefix filter" has "$out" Standard_D2s_v5
expect "sizes: zone-only restriction kept" has "$out" Standard_FX8mds_v2
write_config "203.0.113.10/32" 'VM_MIN_MEMORY_GB="50"'
first="$("$vm" sizes | sed -n 2p | awk '{print $1}')"
expect "sizes: memory floor applied (got $first)" test "$first" = Standard_FX4ms_v2
write_config "203.0.113.10/32" 'VM_MIN_MEMORY_GB="lots"'
expect_not "sizes: non-numeric memory floor rejected" quiet "$vm" sizes

# up: refuses RDP from anywhere before touching Azure.
write_config "0.0.0.0/0"
err="$("$vm" up </dev/null 2>&1)" && status=0 || status=$?
expect "up: refuses 0.0.0.0/0 (exit $status)" test "$status" -ne 0
expect "up: refusal message" has "$err" 'refusing to open RDP'

# up: fails on insufficient family quota before prompting for a password.
write_config "203.0.113.10/32"
err="$(STUB_USAGE=list-usage-full.json "$vm" up </dev/null 2>&1)" && status=0 || status=$?
expect "up: quota failure exits non-zero (exit $status)" test "$status" -ne 0
expect "up: quota message" has "$err" 'quota standardFXmsv2Family'

# up: every created resource gets MANAGED_BY and TAGS, values with spaces
# included; a new resource group gets them too.
write_config "203.0.113.10/32" 'TAGS=("owner=Jane Doe" "env=test")
MANAGED_BY="custom"'
"$vm" up <<<'Passw0rd!Passw0rd' >/dev/null 2>&1 && status=0 || status=$?
expect "up: succeeds against the stub (exit $status)" test "$status" -eq 0
want='--tags|managed-by=custom|owner=Jane Doe|env=test|'
expect "up: resource group tagged" logged "^group|create|.*$want"
expect "up: VM created with tags" logged "^vm|create|.*$want"
expect "up: NSG created with tags" logged "^network|nsg|create|.*$want"
count="$(grep -c -- "^tag|update|.*--operation|Merge|$want" "$STUB_LOG" || true)"
expect "up: 7 resources tagged after create (got $count)" test "$count" -eq 7
expect "up: OS disk tagged" logged '^tag|update|--resource-id|/id/disk|'

# up: an existing resource group is used, not created, and not tagged.
write_config "203.0.113.10/32"
STUB_GROUP_EXISTS=true "$vm" up <<<'Passw0rd!Passw0rd' >/dev/null 2>&1 || true
expect_not "up: existing resource group not created" logged '^group|create|'
expect "up: default managed-by value" logged '--tags|managed-by=cloud-azure-vm|'

# Config: bad TAGS fail before any Azure call.
write_config "203.0.113.10/32" 'TAGS=("managed-by=x")'
expect_not "tags: managed-by in TAGS rejected" quiet "$vm" sizes
write_config "203.0.113.10/32" 'TAGS=("novalue")'
expect_not "tags: entry without = rejected" quiet "$vm" sizes
write_config "203.0.113.10/32" 'TAGS="owner=jane"'
expect_not "tags: string instead of array rejected" quiet "$vm" sizes
expect "tags: no az call on bad config" test ! -s "$STUB_LOG"

# Unknown command exits non-zero.
expect_not "unknown command rejected" quiet "$vm" bogus
expect_not "foundry: unknown command rejected" quiet "$foundry" bogus

# ── foundry.sh ────────────────────────────────────────────────────────────────

anthropic='FOUNDRY_ORG_NAME="Example Org"
FOUNDRY_INDUSTRY="Technology"
FOUNDRY_COUNTRY="IN"'

# models: one line per model, latest version; filter is case-insensitive.
write_config "203.0.113.10/32"
out="$("$foundry" models)"
expect "foundry models: latest version shown" has "$out" 'claude-opus-9 .* 2 '
expect_not "foundry models: older version hidden" has "$out" 'claude-opus-9 .* 1 '
out="$("$foundry" models GPT)"
expect "foundry models: filter keeps match" has "$out" gpt-test
expect_not "foundry models: filter drops others" has "$out" claude-opus-9

# deploy from FOUNDRY_DEPLOYMENTS: Anthropic through az rest with
# modelProviderData and the latest version; others through deployment create
# with the given version and capacity.
write_config "203.0.113.10/32" "FOUNDRY_DEPLOYMENTS=(\"claude-opus-9\" \"gpt-test:2026-01-01:25\")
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

# deploy: a second run skips deployments that already succeeded.
: >"$STUB_LOG"
"$foundry" deploy </dev/null >/dev/null 2>&1 || true
expect_not "foundry deploy: idempotent" logged '^cognitiveservices|account|deployment|create|'

# deploy: Anthropic without the provider data fails before any create.
write_config "203.0.113.10/32" 'FOUNDRY_DEPLOYMENTS=("claude-opus-9")'
expect_not "foundry deploy: Anthropic needs provider data" quiet "$foundry" deploy
expect_not "foundry deploy: no request without provider data" logged '^rest|'

# deploy: a SKU that the model does not have fails.
write_config "203.0.113.10/32" 'FOUNDRY_DEPLOYMENTS=("phi-test")'
err="$("$foundry" deploy 2>&1 </dev/null)" || true
expect "foundry deploy: missing SKU reported" has "$err" 'has no GlobalStandard SKU'

# deploy with an empty list: pick by number from stdin, print the array line.
write_config "203.0.113.10/32" "$anthropic"
err="$("$foundry" deploy <<<'2' 2>&1 >/dev/null)" && status=0 || status=$?
expect "foundry pick: succeeds (exit $status)" test "$status" -eq 0
expect "foundry pick: second model deployed" logged '^cognitiveservices|account|deployment|create|.*--model-name|gpt-test|'
expect "foundry pick: array line printed" has "$err" 'FOUNDRY_DEPLOYMENTS=("gpt-test" )'
expect_not "foundry pick: bad number rejected" quiet "$foundry" deploy <<<'9'

# export: env file with key, deployments and limits, mode 600; Copilot model
# list holds only the OpenAI deployment, with limits from the catalog.
write_config "203.0.113.10/32"
"$foundry" export >/dev/null 2>&1 && status=0 || status=$?
expect "foundry export: succeeds (exit $status)" test "$status" -eq 0
envfile="$work/out/foundry.env"
expect "foundry export: mode 600" test "$(stat -c %a "$envfile")" = 600
expect "foundry export: key written" grep -q "^FOUNDRY_API_KEY='stub-key-0123'$" "$envfile"
expect "foundry export: OpenAI endpoint" grep -q "^FOUNDRY_OPENAI_ENDPOINT='https://foundry-test.openai.azure.com/'$" "$envfile"
expect "foundry export: rate limits" grep -q '#   gpt-test | gpt-test | 2026-01-01 | GlobalStandard | 25 | Succeeded | 25 request/10s, 25000 token/60s' "$envfile"
expect "foundry export: quota line" grep -q '#   AIServices.GlobalStandard.gpt-test | 25 | 1000' "$envfile"
expect_not "foundry export: unrelated quota skipped" grep -q other-model "$envfile"
models="$work/out/copilot-models.json"
expect "foundry export: one Copilot model" test "$(jq '.[0].models | length' "$models")" = 1
expect "foundry export: Copilot model is gpt-test" test "$(jq -r '.[0].models[0].id' "$models")" = gpt-test
expect "foundry export: output limit from catalog" test "$(jq '.[0].models[0].maxOutputTokens' "$models")" = 128000
expect "foundry export: input fits context" test "$(jq '.[0].models[0].maxInputTokens' "$models")" = 272000
expect_not "foundry export: no key in Copilot file" grep -q stub-key "$models"

write_config "203.0.113.10/32" 'FOUNDRY_EXPORT_KEY="0"'
"$foundry" export >/dev/null 2>&1 || true
expect_not "foundry export: key omitted when disabled" grep -q FOUNDRY_API_KEY= "$envfile"

# push: both files go to C:\setup, readable by Administrators and SYSTEM only.
write_config "203.0.113.10/32"
"$foundry" export >/dev/null 2>&1
"$foundry" push >/dev/null 2>&1 && status=0 || status=$?
expect "foundry push: succeeds (exit $status)" test "$status" -eq 0
count="$(grep -c '^vm|run-command|invoke|' "$STUB_LOG" || true)"
expect "foundry push: two run-command calls (got $count)" test "$count" -eq 2
expect "foundry push: env file target" logged 'WriteAllBytes("C:\\setup\\foundry.env"'
expect "foundry push: ACL restricted" logged 'icacls "C:\\setup\\foundry.env" /inheritance:r'

# clean: removes the exported files.
"$foundry" clean >/dev/null 2>&1
expect "foundry clean: directory removed" test ! -e "$work/out"

(( failures == 0 )) || { printf '%d test(s) failed\n' "$failures"; exit 1; }
printf 'all tests passed\n'
