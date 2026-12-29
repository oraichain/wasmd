#!/usr/bin/env bash
# MsgDeployLiquidity on the upgraded chain: the foundation path and every refused path.
source "$(dirname "$0")/lib.sh"
MODULE_ADDR=$(addr_of module)
AMOUNT="${AMOUNT:-50000000000}"
bridge0=$(balance_of "${BRIDGE}"); module0=$(balance_of "${MODULE_ADDR}")

log "deploy ${AMOUNT}${DENOM} through the foundation group"
group_run "$(deploy_msg "${FOUNDATION}" "${AMOUNT}")" "deploy liquidity"
eq "bridge unchanged after 1 of 2 votes" "${BRIDGE_AFTER_FIRST}" "${bridge0}"
eq "executed on 2nd vote" "${EXEC_SECOND}" PROPOSAL_EXECUTOR_RESULT_SUCCESS
eq "event recipient" "$(event_attr deploy_liquidity recipient)" "${BRIDGE}"
eq "event amount" "$(event_attr deploy_liquidity amount)" "${AMOUNT}${DENOM}"
bridge1=$(balance_of "${BRIDGE}"); module1=$(balance_of "${MODULE_ADDR}")
eq "bridge received" "${bridge1}" "$(( bridge0 + AMOUNT ))"
eq "module paid" "${module1}" "$(( module0 - AMOUNT ))"

log "deploy more than the remaining liquidity"
group_run "$(deploy_msg "${FOUNDATION}" "$(( module1 + 1 ))")" "too much"
eq "execution fails" "${EXEC_SECOND}" PROPOSAL_EXECUTOR_RESULT_FAILURE
[[ "${EXEC_LOGS}" == *insufficient* ]] && ok "reason: insufficient funds" || fail "unexpected reason: ${EXEC_LOGS}"

log "deploy signed by a regular account"
me=$(addr_of node1)
compose exec -T node1 oraid tx bank send "${me}" "${me}" "1${DENOM}" --from node1 --chain-id "${CHAIN_ID}" --node "${NODE_URL}" \
  --keyring-backend test --gas 300000 --gas-prices "0.0025${DENOM}" --generate-only 2>/dev/null \
  | jq -c --argjson m "$(deploy_msg "${me}" 1)" '.body.messages=[$m]' | compose exec -T node1 sh -c 'cat > /tmp/unsigned.json'
compose exec -T node1 sh -c "oraid tx sign /tmp/unsigned.json --from node1 --chain-id ${CHAIN_ID} --node ${NODE_URL} --keyring-backend test > /tmp/signed.json 2>/dev/null"
wait_tx "$(compose exec -T node1 oraid tx broadcast /tmp/signed.json --node "${NODE_URL}" -o json 2>&1)"
[[ "${TX_CODE}" != 0 && "${TX_LOG}" == *"invalid authority"* ]] && ok "rejected: invalid authority" || fail "code=${TX_CODE} ${TX_LOG}"

log "MsgSend to the module account"
node_tx node1 bank send "${me}" "${MODULE_ADDR}" "1${DENOM}"
[[ "${TX_CODE}" != 0 && "${TX_LOG}" == *"not allowed to receive"* ]] && ok "rejected: blocked address" || fail "code=${TX_CODE} ${TX_LOG}"

log "governance schedules ${UPGRADE_NAME} again"
gov_upgrade "$(( $(height_of node1) + 1000 ))"
[[ "${PROP_STATUS}" == *FAILED || "${PROP_STATUS}" == 5 ]] && ok "proposal FAILED" || fail "proposal is ${PROP_STATUS}"
[[ "${PROP_REASON}" == *"already been completed"* ]] && ok "reason: already completed" || fail "unexpected reason: ${PROP_REASON}"

eq "bridge balance untouched by refused attempts" "$(balance_of "${BRIDGE}")" "${bridge1}"
eq "module balance untouched by refused attempts" "$(balance_of "${MODULE_ADDR}")" "${module1}"
finish
