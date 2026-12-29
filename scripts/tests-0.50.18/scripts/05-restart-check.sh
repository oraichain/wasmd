#!/usr/bin/env bash
# Cold restart on NEW: the chain must resume and the liquidity must not be provisioned again.
source "$(dirname "$0")/lib.sh"
module=$(balance_of "$(addr_of module)"); bridge=$(balance_of "${BRIDGE}"); h=$(height_of node1)
compose stop >/dev/null 2>&1
start_nodes "${IMAGE_NEW}"
wait_all $(( h + 3 )) 60
eq "module balance unchanged" "$(balance_of "$(addr_of module)")" "${module}"
eq "bridge balance unchanged" "$(balance_of "${BRIDGE}")" "${bridge}"
hashes=$(for p in "${RPC_PORTS[@]}"; do curl -sf "http://127.0.0.1:${p}/block?height=$(( h + 2 ))" | jq -r .result.block.header.app_hash; done | sort -u | wc -l | tr -d ' ')
eq "distinct app hashes across nodes" "${hashes}" 1
finish
