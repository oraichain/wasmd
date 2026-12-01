#!/usr/bin/env bash
# Build the txfees-blacklist state on the OLD binary (v0.50.16) that 04-gov-upgrade.sh
# must find intact after the v0.50.17 upgrade AND still be able to operate on:
#
#   1. create the foundation x/group (3 members, threshold 1, policy-as-admin) —
#      first policy on a fresh chain == FoundationGroupPolicyAddress (the blacklist authority)
#   2. fund `victim`, blacklist it through a group proposal (MsgAddBlacklist)
#   3. assert: blacklisted, outbound send rejected, inbound send still works
#
# Writes data/blacklist.env.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

running_img=$(compose ps --format '{{.Image}}' node1 2>/dev/null | head -1 || true)
[[ -n "${running_img}" ]] || die "node1 not running — run 01-init.sh and 02-run-old.sh first"
FAILED=0
check() { # check <desc> <cmd...>
  local d="$1"; shift
  if "$@"; then ok "${d}"; else warn "FAILED: ${d}"; FAILED=1; fi
}

# ---- 1. foundation group -------------------------------------------------------------
log "create foundation group (members node1..3, threshold 1, policy as admin)"
ADDR1=$(cat "${DATA_DIR}/node1.addr"); ADDR2=$(cat "${DATA_DIR}/node2.addr"); ADDR3=$(cat "${DATA_DIR}/node3.addr")
compose exec -T node1 sh -c "cat > /tmp/members.json" <<EOF
{"members":[
 {"address":"${ADDR1}","weight":"1","metadata":"node1"},
 {"address":"${ADDR2}","weight":"1","metadata":"node2"},
 {"address":"${ADDR3}","weight":"1","metadata":"node3"}]}
EOF
compose exec -T node1 sh -c "cat > /tmp/policy.json" <<'EOF'
{"@type":"/cosmos.group.v1.ThresholdDecisionPolicy","threshold":"1","windows":{"voting_period":"60s","min_execution_period":"0s"}}
EOF
node_tx node1 group create-group-with-policy "${ADDR1}" foundation-group foundation-policy \
  /tmp/members.json /tmp/policy.json --group-policy-as-admin
[[ "${TX_CODE}" == "0" ]] || die "create-group-with-policy failed: ${TX_LOG}"
POLICY=$(onode node1 query group group-policies-by-group 1 -o json | jq -r '.group_policies[0].address')
check "group policy == FoundationGroupPolicyAddress (${POLICY})" [ "${POLICY}" == "${FOUNDATION_POLICY}" ]

# ---- 2. victim / dest keys + blacklist ----------------------------------------------
log "create victim + dest accounts, fund victim"
for k in victim dest; do
  compose exec -T node1 oraid keys add "${k}" --keyring-backend test >/dev/null 2>&1 || true
done
VICTIM=$(compose exec -T node1 oraid keys show victim -a --keyring-backend test | tr -d '\r')
DEST=$(compose exec -T node1 oraid keys show dest -a --keyring-backend test | tr -d '\r')
[[ "${VICTIM}" == orai1* && "${DEST}" == orai1* ]] || die "key creation failed"
VICTIM_FUND=50000000
node_tx node1 bank send "${ADDR1}" "${VICTIM}" "${VICTIM_FUND}${DENOM}"
[[ "${TX_CODE}" == "0" ]] || die "funding victim failed: ${TX_LOG}"
# a tiny balance for dest so that the account exists
node_tx node1 bank send "${ADDR1}" "${DEST}" "1000000${DENOM}"
[[ "${TX_CODE}" == "0" ]] || die "funding dest failed: ${TX_LOG}"
check "victim funded" [ "$(balance_of "${VICTIM}")" == "${VICTIM_FUND}" ]

log "blacklist victim via group proposal (MsgAddBlacklist)"
group_propose node1 "$(jq -n --arg a "${FOUNDATION_POLICY}" --arg v "${VICTIM}" \
  '{"@type":"/cosmwasm.txfees.v1.MsgAddBlacklist","authority":$a,"address":$v}')" "blacklist victim"
[[ "${TX_CODE}" == "0" ]] || die "submit-proposal failed: ${TX_LOG}"
check "proposal executed (${EXEC_RESULT})" [ "${EXEC_RESULT}" == "PROPOSAL_EXECUTOR_RESULT_SUCCESS" ]
check "victim is blacklisted" [ "$(is_blacklisted "${VICTIM}")" == "true" ]

# ---- 3. behaviour on the OLD binary ---------------------------------------------------
log "outbound send from blacklisted victim must be rejected"
TX_FROM=victim node_tx node1 bank send "${VICTIM}" "${DEST}" "1000000${DENOM}" 2>/dev/null || true
check "outbound send rejected (code=${TX_CODE})" [ "${TX_CODE}" != "0" ]
check "rejection reason mentions blacklist: $(echo "${TX_LOG}" | tr '\n' ' ' | cut -c1-140)" \
  bash -c '[[ "$1" == *[Bb]lacklist* ]]' _ "${TX_LOG}"
check "victim balance unchanged" [ "$(balance_of "${VICTIM}")" == "${VICTIM_FUND}" ]

log "inbound send to blacklisted victim must still work"
node_tx node1 bank send "${ADDR1}" "${VICTIM}" "1000000${DENOM}"
check "inbound send accepted (code=${TX_CODE})" [ "${TX_CODE}" == "0" ]

VICTIM_BAL=$(balance_of "${VICTIM}")
cat > "${DATA_DIR}/blacklist.env" <<EOF
VICTIM_ADDR=${VICTIM}
DEST_ADDR=${DEST}
VICTIM_BAL_BEFORE=${VICTIM_BAL}
EOF
ok "wrote ${DATA_DIR}/blacklist.env (victim ${VICTIM}, balance ${VICTIM_BAL})"
exit ${FAILED}
