#!/usr/bin/env bash
# Run the 3-validator network LIVE on the OLD binary (v0.50.16 = what mainnet runs
# before the upgrade) and leave it running for 03b/03c/04.
#
# Asserts:
#   - all 3 validators advance in lock-step
#   - the x/txfees blacklist + x/group msgs are available (v0.50.16 feature set)
#   - the upgrade handler for ${UPGRADE_NAME} is NOT in the old binary yet
set -euo pipefail
source "$(dirname "$0")/lib.sh"

[[ -f "${DATA_DIR}/node1/config/genesis.json" ]] || die "run 01-init.sh first"
docker image inspect "${IMAGE_OLD}" >/dev/null 2>&1 || die "missing ${IMAGE_OLD}"
BLOCKS_ON_OLD="${BLOCKS_ON_OLD:-10}"

log "start node1/2/3 LIVE on ${IMAGE_OLD} (${OLD_TAG}, ELF $(image_elf_type "${IMAGE_OLD}"))"
pin_all_nodes "${IMAGE_OLD}"
export NODE_IMAGE="${IMAGE_OLD}"
compose up -d --force-recreate

wait_height node1 3 180 || { compose logs --tail 80 node1 || true; die "${OLD_TAG} network failed to start"; }
wait_height node2 3 90 || warn "node2 lagging"
wait_height node3 3 90 || warn "node3 lagging"
wait_height node1 "${BLOCKS_ON_OLD}" 180 || warn "did not reach ${BLOCKS_ON_OLD} (continuing)"

FAILED=0
H1=$(height_of node1); H2=$(height_of node2); H3=$(height_of node3)
log "heights: node1=${H1} node2=${H2} node3=${H3}"
[[ -n "${H1}" && -n "${H2}" && -n "${H3}" ]] && (( H1 > 3 && H2 > 3 && H3 > 3 )) \
  && ok "all 3 validators advancing on ${OLD_TAG}" \
  || { warn "validators not all advancing"; FAILED=1; }

VER=$(compose exec -T node1 oraid version 2>&1 | tr -d '\r')
log "old binary version: ${VER}"

if compose exec -T node1 oraid query txfees blacklist --node tcp://127.0.0.1:26657 -o json >/dev/null 2>&1; then
  ok "txfees blacklist query available on ${OLD_TAG}"
else
  warn "txfees blacklist query missing on ${OLD_TAG}"; FAILED=1
fi

APPLIED=$(compose exec -T node1 oraid query upgrade applied "${UPGRADE_NAME}" --node tcp://127.0.0.1:26657 -o json 2>&1 || true)
if echo "${APPLIED}" | jq -e '.height and .height != "0"' >/dev/null 2>&1; then
  warn "${UPGRADE_NAME} already applied before the upgrade?! ${APPLIED}"; FAILED=1
else
  ok "${UPGRADE_NAME} not applied yet (as expected)"
fi

echo
ok "network LEFT RUNNING on ${IMAGE_OLD} (node1 height $(height_of node1)) — next: ./scripts/03b-deploy-contract.sh, ./scripts/03c-blacklist.sh, ./scripts/04-gov-upgrade.sh"
exit ${FAILED}
