#!/usr/bin/env bash
# After the v0.50.17 upgrade: stop and cold-restart all 3 nodes on the NEW binary.
#
# The chain can look fine right after the upgrade handler ran and still fail to
# reboot (multistore loadVersion / app state replay runs again on every process
# start), so this is the second half of the upgrade check. It also re-verifies
# that the contract and the txfees blacklist state survive a fresh process start.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

compose ps --status running 2>/dev/null | grep -q tests-0.50.17-node1 \
  || die "network not running — run 02..04 first"

H_BEFORE=$(height_of node1)
log "cold restart node1/2/3 on ${IMAGE_NEW} (height before ${H_BEFORE})"
export NODE_IMAGE="${IMAGE_NEW}"
compose stop
compose up -d --force-recreate

FAILED=0
if wait_height node1 "$(( ${H_BEFORE:-0} + 2 ))" 60; then
  ok "node1 resumed after cold restart (height $(height_of node1))"
else
  warn "node1 did NOT resume — checking logs"
  compose logs --tail 40 node1 2>&1 | grep -iE 'mismatch|store|panic|error|UPGRADE' | tail -20 || true
  FAILED=1
fi
for n in node2 node3; do
  wait_height "${n}" "$(( ${H_BEFORE:-0} + 1 ))" 40 || { warn "${n} did not resume"; FAILED=1; }
done

if [[ -f "${DATA_DIR}/contract.env" ]]; then
  # shellcheck disable=SC1091
  source "${DATA_DIR}/contract.env"
  Q=$(compose exec -T node1 oraid query wasm contract-state smart "${CONTRACT_ADDR}" '{"verifier":{}}' \
        --node tcp://127.0.0.1:26657 -o json 2>&1)
  Q_VERIFIER=$(echo "${Q}" | jq -r '.data.verifier // .verifier // empty')
  if [[ "${Q_VERIFIER}" == "${VERIFIER_ADDR}" ]]; then
    ok "contract still queryable after cold restart: verifier=${Q_VERIFIER}"
  else
    warn "contract query broken after cold restart: got '${Q_VERIFIER}'"
    FAILED=1
  fi
fi

if [[ -f "${DATA_DIR}/blacklist.env" ]]; then
  # shellcheck disable=SC1091
  source "${DATA_DIR}/blacklist.env"
  if [[ "$(is_blacklisted "${DEST_ADDR}")" == "false" ]]; then
    ok "blacklist state intact after cold restart (dest not blacklisted)"
  else
    warn "dest unexpectedly blacklisted after cold restart"; FAILED=1
  fi
fi

echo
if [[ ${FAILED} -eq 0 ]]; then
  printf '\033[1;32mPASS\033[0m  all 3 nodes cold-restart cleanly on the NEW binary.\n'
else
  printf '\033[1;31mFAIL\033[0m  a cold restart on the NEW binary broke (see logs below).\n'
  compose logs --tail 15 node1 2>&1 | tail -15 || true
fi
exit ${FAILED}
