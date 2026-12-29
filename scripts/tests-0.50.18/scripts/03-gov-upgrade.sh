#!/usr/bin/env bash
# Governance upgrade: vote, halt at H, swap binaries, resume, check the provisioned state.
source "$(dirname "$0")/lib.sh"
MODULE_ADDR=$(addr_of module)

H=$(( $(height_of node1) + 40 ))
log "schedule ${UPGRADE_NAME} at height ${H}"
gov_upgrade "${H}"
[[ "${PROP_STATUS}" == *PASSED || "${PROP_STATUS}" == 3 ]] || die "proposal ${PROP_STATUS}: ${PROP_REASON}"
ok "proposal ${PROP_ID} passed"

log "wait for all nodes to halt"
for n in "${NODES[@]}"; do
  for i in $(seq 1 90); do
    logs=$(compose logs --tail 200 "${n}" 2>&1 | sed $'s/\x1b\\[[0-9;]*m//g')
    [[ "${logs}" == *"UPGRADE \"${UPGRADE_NAME}\" NEEDED at height: ${H}"* ]] && break
    [[ ${i} -lt 90 ]] || die "${n} did not halt at ${H}"
    sleep 1
  done
done
ok "halted at ${H}"
compose stop >/dev/null 2>&1

log "resume on NEW"
start_nodes "${IMAGE_NEW}"
wait_all $(( H + 2 )) 60

for n in "${NODES[@]}"; do
  logs=$(compose logs "${n}" 2>&1)
  [[ "${logs}" == *"provisioned bridge liquidity"* ]] && ok "${n}: handler ran" || fail "${n}: no provisioning log"
done
eq "upgrade recorded at" "$(q upgrade applied "${UPGRADE_NAME}" | jq -r .height)" "${H}"
eq "module balance = liquidity + dust" "$(balance_of "${MODULE_ADDR}")" "$(( LIQUIDITY_AMOUNT + 1 ))"
acc=$(q auth module-account "${MODULE}")
eq "module account address" "$(jq -r '[..|.address? // empty|strings]|first' <<<"${acc}")" "${MODULE_ADDR}"
eq "module account permissions" "$(jq -c '[..|.permissions? // empty|.[]]' <<<"${acc}")" "[]"

# Inflation also moves the supply, by the same small amount as in the next block.
delta=$(( $(supply_at "${H}") - $(supply_at $(( H - 1 ))) )); inflation=$(( $(supply_at $(( H + 1 ))) - $(supply_at "${H}") ))
extra=$(( delta - LIQUIDITY_AMOUNT ))
if (( extra >= 0 && extra <= 2 * inflation + 10 )); then ok "supply grew by the liquidity (+${extra} inflation; next block +${inflation})"
else fail "supply delta ${delta}, liquidity ${LIQUIDITY_AMOUNT}, next-block inflation ${inflation}"; fi
finish
