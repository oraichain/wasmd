#!/usr/bin/env bash
# On-chain governance software-upgrade of the running 3-validator network from
# v0.50.16 (OLD) to ${UPGRADE_NAME} (NEW, app/upgrades/v05017):
#
#   1. submit MsgSoftwareUpgrade  (plan name=${UPGRADE_NAME}, height=H)
#   2. all 3 validators vote yes; wait PASSED; assert `upgrade plan` scheduled
#   3. wait until every node HALTS at H  ('UPGRADE "..." NEEDED')
#   4. swap all 3 to the NEW binary -> they apply the upgrade at H and resume
#   5. assert: upgrade applied + handler logs, NEW binary version, PIE, contract
#      deployed on OLD still works, the txfees blacklist built on OLD is intact and
#      enforced, and MsgRemoveBlacklistAndRecover (via the foundation group) works.
#
# Network is LEFT RUNNING on the NEW binary.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

docker image inspect "${IMAGE_NEW}" >/dev/null 2>&1 || die "missing ${IMAGE_NEW}"
compose ps --status running 2>/dev/null | grep -q tests-0.50.17-node1 || die "network not running — run 02-run-old.sh first"

GAS=(--gas auto --gas-adjustment 1.5 --gas-prices "0.0025${DENOM}" --keyring-backend test --chain-id "${CHAIN_ID}" -y -o json)
# fresh chain -> first gov proposal is 1; be robust anyway (id = last + 1)
LAST_PROP=$(compose exec -T node1 oraid query gov proposals --node tcp://127.0.0.1:26657 -o json 2>/dev/null \
              | jq -r '[.proposals[]?.id | tonumber] | max // 0' 2>/dev/null || echo 0)
NEW_PROP=$(( ${LAST_PROP:-0} + 1 ))

SUBMIT_H=$(height_of node1)
UPGRADE_H=$(( SUBMIT_H + 60 ))
log "submit software-upgrade '${UPGRADE_NAME}' at height ${UPGRADE_H} (now ${SUBMIT_H}), proposal id ${NEW_PROP}"

set +e
SUB=$(compose exec -T node1 oraid tx upgrade software-upgrade "${UPGRADE_NAME}" \
        --upgrade-height "${UPGRADE_H}" --upgrade-info '{}' --no-validate \
        --title "upgrade ${UPGRADE_NAME}" --summary "upgrade test v0.50.16 -> ${UPGRADE_NAME}" \
        --deposit "20000000${DENOM}" --from node1 --node tcp://127.0.0.1:26657 "${GAS[@]}" 2>&1)
SUB_RC=$?
set -e
echo "${SUB}" | tail -c 400; echo
[[ ${SUB_RC} -eq 0 ]] || die "submit failed"
echo "${SUB}" | grep -v 'gas estimate' | jq -e '.code == 0' >/dev/null 2>&1 || warn "submit tx code != 0 (may still be in mempool)"

log "wait for proposal ${NEW_PROP} to enter voting"
for _ in $(seq 1 30); do
  compose exec -T node1 oraid query gov proposal "${NEW_PROP}" --node tcp://127.0.0.1:26657 -o json >/dev/null 2>&1 && break
  sleep 1
done

vote() {
  local n="$1"
  set +e
  local o; o=$(compose exec -T "${n}" oraid tx gov vote "${NEW_PROP}" yes \
    --from "${n}" --node tcp://127.0.0.1:26657 "${GAS[@]}" 2>&1)
  local rc=$?
  set -e
  echo "${o}" | grep -v 'gas estimate' | jq -e '.code == 0' >/dev/null 2>&1 && ok "${n} voted yes" || warn "${n} vote rc=${rc}: $(echo "${o}" | tail -c 200)"
  sleep 2
}
log "vote yes from all 3 validators"
vote node2; vote node3; vote node1

log "wait for proposal ${NEW_PROP} -> PASSED"
STATUS=
for _ in $(seq 1 40); do
  STATUS=$(compose exec -T node1 oraid query gov proposal "${NEW_PROP}" --node tcp://127.0.0.1:26657 -o json 2>/dev/null \
           | jq -r '.proposal.status // .status // empty')
  case "${STATUS}" in
    PROPOSAL_STATUS_PASSED|3) ok "proposal ${NEW_PROP} PASSED"; break ;;
    PROPOSAL_STATUS_REJECTED|PROPOSAL_STATUS_FAILED|4|5) die "proposal ended ${STATUS}" ;;
  esac
  sleep 1
done
[[ "${STATUS}" == "PROPOSAL_STATUS_PASSED" || "${STATUS}" == "3" ]] || die "proposal not PASSED (status=${STATUS})"

PLAN=$(compose exec -T node1 oraid query upgrade plan --node tcp://127.0.0.1:26657 -o json 2>/dev/null || true)
echo "  upgrade plan: $(echo "${PLAN}" | tr -d '\n ')"
# `oraid q upgrade plan` returns either {"plan":{...}} or the bare plan object.
if echo "${PLAN}" | jq -e --arg n "${UPGRADE_NAME}" '(.plan.name // .name) == $n' >/dev/null 2>&1; then
  ok "upgrade '${UPGRADE_NAME}' scheduled at height $(echo "${PLAN}" | jq -r '.plan.height // .height')"
else
  die "upgrade plan not scheduled"
fi

log "wait for the network to HALT at height ${UPGRADE_H}"
halted=0
for _ in $(seq 1 150); do
  if compose logs node1 2>&1 | grep -qE "UPGRADE \"${UPGRADE_NAME}\" NEEDED at height: ${UPGRADE_H}"; then
    halted=1; break
  fi
  st=$(docker inspect -f '{{.State.Status}}' tests-0.50.17-node1 2>/dev/null || echo "?")
  [[ "${st}" == "exited" ]] && { halted=1; break; }
  sleep 1
done
[[ ${halted} -eq 1 ]] || { compose logs --tail 40 node1; die "network did not halt at ${UPGRADE_H}"; }
ok "halted at ${UPGRADE_H}  ('UPGRADE \"${UPGRADE_NAME}\" NEEDED')"
compose logs node1 2>&1 | grep -E "UPGRADE \"${UPGRADE_NAME}\" NEEDED" | tail -1
sleep 3
compose stop >/dev/null 2>&1 || true

#######################################################################
# swap all 3 to the NEW binary -> apply upgrade at ${UPGRADE_H}
#######################################################################
log "swap node1/2/3 -> ${IMAGE_NEW}  (ELF Type: $(image_elf_type "${IMAGE_NEW}")) and resume"
pin_all_nodes "${IMAGE_NEW}"
export NODE_IMAGE="${IMAGE_NEW}"
compose up -d --force-recreate

wait_height node1 "$(( UPGRADE_H + 2 ))" 120 || { compose logs --tail 60 node1; die "network did not resume past ${UPGRADE_H} on ${IMAGE_NEW}"; }
wait_height node2 "$(( UPGRADE_H + 1 ))" 60 || warn "node2 lagging"
wait_height node3 "$(( UPGRADE_H + 1 ))" 60 || warn "node3 lagging"

FAILED=0
# Authoritative: x/upgrade records the height the plan was applied at.
applied_h=""
for _ in $(seq 1 20); do
  applied_h=$(compose exec -T node1 oraid query upgrade applied "${UPGRADE_NAME}" \
                --node tcp://127.0.0.1:26657 2>/dev/null | awk -F'"' '/height:/ {print $2}')
  [[ -n "${applied_h}" && "${applied_h}" != "0" ]] && break
  sleep 1
done
if [[ -n "${applied_h}" && "${applied_h}" != "0" ]]; then
  ok "upgrade '${UPGRADE_NAME}' applied at height ${applied_h} (query upgrade applied)"
  compose logs node1 2>&1 | grep -E "applying upgrade \"${UPGRADE_NAME}\"" | tail -1 || true
else
  warn "x/upgrade has no applied record for '${UPGRADE_NAME}'"
  FAILED=1
fi

log "post-upgrade: handler logs + binary version on all 3"
for n in "${NODES[@]}"; do
  NLOG=$(compose logs "${n}" 2>&1 | sed 's/\x1b\[[0-9;]*m//g')   # no `grep -q` on a pipe: SIGPIPE + pipefail
  if [[ "${NLOG}" == *"applying upgrade \"${UPGRADE_NAME}\""* && "${NLOG}" == *"completed upgrade"* ]]; then
    ok "${n}: upgrade handler ran ($(echo "${NLOG}" | grep -E 'applying upgrade' | tail -1 | cut -c1-110))"
  else
    warn "${n}: no upgrade-handler log found"; FAILED=1
  fi
done
NEW_VER=$(compose exec -T node1 oraid version 2>&1 | tr -d '\r')
if [[ "${NEW_VER}" == "${NEW_VERSION}" ]]; then ok "NEW oraid version = ${NEW_VER}"; else warn "NEW oraid version '${NEW_VER}' != '${NEW_VERSION}'"; FAILED=1; fi

ELF_NEW=$(image_elf_type "${IMAGE_NEW}")
[[ "${ELF_NEW}" == *DYN* ]] && ok "NEW oraid is PIE (${ELF_NEW}) — Makefile BUILD_MODE=pie default" \
  || { warn "NEW oraid not PIE (${ELF_NEW})"; FAILED=1; }

# Contract deployed pre-upgrade by 03b-deploy-contract.sh (optional step) — prove
# query AND execute against it still work after the wasmvm bump + keeper changes.
if [[ -f "${DATA_DIR}/contract.env" ]]; then
  # shellcheck disable=SC1091
  source "${DATA_DIR}/contract.env"
  log "post-upgrade: re-check contract ${CONTRACT_ADDR} (deployed pre-upgrade)"

  Q=$(compose exec -T node1 oraid query wasm contract-state smart "${CONTRACT_ADDR}" '{"verifier":{}}' \
        --node tcp://127.0.0.1:26657 -o json 2>&1)
  Q_VERIFIER=$(echo "${Q}" | jq -r '.data.verifier // .verifier // empty')
  if [[ "${Q_VERIFIER}" == "${VERIFIER_ADDR}" ]]; then
    ok "contract query {\"verifier\":{}} still correct post-upgrade: ${Q_VERIFIER}"
  else
    warn "contract query mismatch post-upgrade: got '${Q_VERIFIER}', want '${VERIFIER_ADDR}': $(echo "${Q}" | tail -c 200)"
    FAILED=1
  fi

  # Snapshot right before releasing, not back in 03b: node2 (the beneficiary) is
  # also one of the 3 validators and pays its own gas fees for the vote tx above,
  # so its balance moves for reasons unrelated to the contract release.
  BENEFICIARY_BAL_JUST_BEFORE=$(compose exec -T node1 oraid query bank balance "${BENEFICIARY_ADDR}" "${DENOM}" \
                                   --node tcp://127.0.0.1:26657 -o json 2>&1 | jq -r '.balance.amount // "0"')

  REL=$(compose exec -T node1 oraid tx wasm execute "${CONTRACT_ADDR}" '{"release":{}}' \
          --from node1 --node tcp://127.0.0.1:26657 "${GAS[@]}" 2>&1)
  REL_HASH=$(echo "${REL}" | grep -v 'gas estimate' | jq -r '.txhash // empty' 2>/dev/null || true)
  REL_CODE=$(echo "${REL}" | grep -v 'gas estimate' | jq -r '.code // "?"' 2>/dev/null || true)
  if [[ "${REL_CODE}" == "0" && -n "${REL_HASH}" ]]; then
    for _ in $(seq 1 20); do
      RT=$(compose exec -T node1 oraid query tx "${REL_HASH}" --node tcp://127.0.0.1:26657 -o json 2>/dev/null || true)
      echo "${RT}" | jq -e '.height and .height != "0"' >/dev/null 2>&1 && break
      sleep 1
    done
    BEN_BAL_AFTER=$(compose exec -T node1 oraid query bank balance "${BENEFICIARY_ADDR}" "${DENOM}" \
                      --node tcp://127.0.0.1:26657 -o json 2>&1 | jq -r '.balance.amount // "0"')
    EXPECTED=$(( BENEFICIARY_BAL_JUST_BEFORE + FUND_AMOUNT ))
    if [[ "${BEN_BAL_AFTER}" == "${EXPECTED}" ]]; then
      ok "contract execute {\"release\":{}} post-upgrade OK: beneficiary balance ${BENEFICIARY_BAL_JUST_BEFORE} -> ${BEN_BAL_AFTER}"
    else
      warn "post-release beneficiary balance ${BEN_BAL_AFTER} != expected ${EXPECTED}"
      FAILED=1
    fi
  else
    warn "contract execute {\"release\":{}} failed post-upgrade: code=${REL_CODE} $(echo "${REL}" | tail -c 200)"
    FAILED=1
  fi
else
  warn "no data/contract.env — skipping contract query/execute regression check (run 03b-deploy-contract.sh before 04 to include it)"
fi

#######################################################################
# txfees blacklist built on the OLD binary (03c-blacklist.sh) must survive the
# upgrade, still be enforced, and be recoverable through the foundation group.
#######################################################################
if [[ -f "${DATA_DIR}/blacklist.env" ]]; then
  # shellcheck disable=SC1091
  source "${DATA_DIR}/blacklist.env"
  log "post-upgrade: blacklist state + enforcement (victim ${VICTIM_ADDR})"
  if [[ "$(is_blacklisted "${VICTIM_ADDR}")" == "true" ]]; then ok "victim still blacklisted after upgrade"; else warn "victim NOT blacklisted after upgrade"; FAILED=1; fi
  BL_LIST=$(onode node1 query txfees blacklist -o json 2>/dev/null | jq -c '.' 2>/dev/null || true)
  echo "${BL_LIST}" | grep -q "${VICTIM_ADDR}" && ok "txfees blacklist query lists victim" || { warn "blacklist query: ${BL_LIST}"; FAILED=1; }

  TX_FROM=victim node_tx node1 bank send "${VICTIM_ADDR}" "${DEST_ADDR}" "1000000${DENOM}" 2>/dev/null || true
  if [[ "${TX_CODE}" != "0" && "${TX_LOG}" == *[Bb]lacklist* ]]; then
    ok "outbound send from blacklisted victim rejected: $(echo "${TX_LOG}" | tr '\n' ' ' | cut -c1-140)"
  else
    warn "outbound send NOT rejected for the blacklist (code=${TX_CODE}): ${TX_LOG:0:200}"; FAILED=1
  fi

  node_tx node1 bank send "$(cat "${DATA_DIR}/node1.addr")" "${VICTIM_ADDR}" "1000000${DENOM}"
  if [[ "${TX_CODE}" == "0" ]]; then ok "inbound send to blacklisted victim still allowed"; else warn "inbound send rejected: ${TX_LOG}"; FAILED=1; fi

  log "post-upgrade: MsgRemoveBlacklistAndRecover via foundation group (victim -> dest)"
  VICTIM_BEFORE=$(balance_of "${VICTIM_ADDR}"); DEST_BEFORE=$(balance_of "${DEST_ADDR}")
  group_propose node1 "$(jq -n --arg a "${FOUNDATION_POLICY}" --arg v "${VICTIM_ADDR}" --arg d "${DEST_ADDR}" \
    '{"@type":"/cosmwasm.txfees.v1.MsgRemoveBlacklistAndRecover","authority":$a,"address":$v,"to_address":$d}')" "recover victim"
  if [[ "${TX_CODE}" == "0" && "${EXEC_RESULT}" == "PROPOSAL_EXECUTOR_RESULT_SUCCESS" ]]; then
    ok "recover proposal executed (${EXEC_RESULT})"
  else
    warn "recover proposal failed: code=${TX_CODE} exec=${EXEC_RESULT} ${TX_LOG}"; FAILED=1
  fi
  VICTIM_AFTER=$(balance_of "${VICTIM_ADDR}"); DEST_AFTER=$(balance_of "${DEST_ADDR}")
  log "victim ${VICTIM_BEFORE} -> ${VICTIM_AFTER};  dest ${DEST_BEFORE} -> ${DEST_AFTER}"
  [[ "$(is_blacklisted "${VICTIM_ADDR}")" == "false" ]] && ok "victim removed from blacklist" || { warn "victim still blacklisted"; FAILED=1; }
  [[ "${VICTIM_AFTER}" == "0" ]] && ok "victim spendable balance swept to 0" || { warn "victim balance not swept (${VICTIM_AFTER})"; FAILED=1; }
  [[ "${DEST_AFTER}" == "$(( DEST_BEFORE + VICTIM_BEFORE ))" ]] && ok "dest received exactly ${VICTIM_BEFORE}${DENOM}" \
    || { warn "dest balance ${DEST_AFTER} != ${DEST_BEFORE} + ${VICTIM_BEFORE}"; FAILED=1; }
else
  warn "no data/blacklist.env — skipping blacklist checks (run 03c-blacklist.sh before 04 to include them)"
fi

echo
if [[ ${FAILED} -eq 0 ]]; then
  printf '\033[1;32mPASS\033[0m  3-validator gov upgrade v0.50.16 -> %s applied at height %s; binary %s is PIE; contract + blacklist/recover OK.\n' \
    "${UPGRADE_NAME}" "${UPGRADE_H}" "${NEW_VERSION}"
else
  printf '\033[1;31mFAIL\033[0m  see !! lines above.\n'
fi

echo
H1=$(height_of node1); H2=$(height_of node2); H3=$(height_of node3)
ok "network LEFT RUNNING on ${IMAGE_NEW}  (heights: node1=${H1:-?} node2=${H2:-?} node3=${H3:-?})"
cat <<EOF

  RPC:  node1 $(rpc_of node1)   node2 $(rpc_of node2)   node3 $(rpc_of node3)
  inspect:
    docker compose -f scripts/tests-0.50.17/docker-compose.yml logs -f node1
    docker compose -f scripts/tests-0.50.17/docker-compose.yml exec node2 \\
      oraid query txfees blacklist --node tcp://127.0.0.1:26657 -o json
    docker compose -f scripts/tests-0.50.17/docker-compose.yml exec node3 \\
      oraid query upgrade applied ${UPGRADE_NAME} --node tcp://127.0.0.1:26657
  stop: ./scripts/99-clean.sh
EOF
exit ${FAILED}
