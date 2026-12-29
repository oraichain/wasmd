#!/usr/bin/env bash
# Start on v0.50.17, create the foundation group (2-of-3), and send dust to the future
# module address: the state an attacker could prepare to halt the upgrade.
source "$(dirname "$0")/lib.sh"

log "start on OLD"
start_nodes "${IMAGE_OLD}"
wait_all 3

log "create foundation group (3 members, threshold 2)"
jq -n --arg a "$(addr_of node1)" --arg b "$(addr_of node2)" --arg c "$(addr_of node3)" \
  '{members:[$a,$b,$c]|map({address:.,weight:"1",metadata:""})}' | compose exec -T node1 sh -c 'cat > /tmp/members.json'
echo '{"@type":"/cosmos.group.v1.ThresholdDecisionPolicy","threshold":"2","windows":{"voting_period":"60s","min_execution_period":"0s"}}' \
  | compose exec -T node1 sh -c 'cat > /tmp/policy.json'
must_tx node1 group create-group-with-policy "$(addr_of node1)" g p /tmp/members.json /tmp/policy.json --group-policy-as-admin
eq "policy is the foundation address" "$(q group group-policies-by-group 1 | jq -r '.group_policies[0].address')" "${FOUNDATION}"

log "dust the future ${MODULE} module address"
hex=$(printf '%s' "${MODULE}" | shasum -a 256 | cut -c1-40)
MODULE_ADDR=$(compose exec -T node1 oraid debug addr "${hex}" 2>&1 | tr -d '\r' | awk '/Bech32 Acc/{print $NF}')
[[ "${MODULE_ADDR}" == orai1* ]] || die "cannot derive module address: ${MODULE_ADDR}"
echo "${MODULE_ADDR}" > "${DATA_DIR}/module.addr"
must_tx node1 bank send "$(addr_of node1)" "${MODULE_ADDR}" "1${DENOM}"
eq "dust received" "$(balance_of "${MODULE_ADDR}")" 1
acc=$(q auth account "${MODULE_ADDR}")
grep -q ModuleAccount <<<"${acc}" && fail "address is already a module account" || ok "address holds a regular account on OLD"
finish
