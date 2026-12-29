#!/usr/bin/env bash
# Shared helpers for the v0.50.17 -> v0.50.18 (x/bridgeliquidity) upgrade test.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO_ROOT="$(cd "${ROOT_DIR}/../.." && pwd)"
DATA_DIR="${ROOT_DIR}/data"

CHAIN_ID="${CHAIN_ID:-testing}"
DENOM=orai
UPGRADE_NAME=v0.50.18
NEW_VERSION="${NEW_VERSION:-0.50.18-test}"
# The value compiled into NEW, read from the source so that the test checks the real one.
LIQUIDITY_AMOUNT=$(sed -n -E 's/^const LiquidityAmount int64 = ([0-9_]+)$/\1/p' "${REPO_ROOT}/app/upgrades/v05018/upgrades.go" | tr -d _)

# Run natively: linux/arm64 on Apple silicon, linux/amd64 elsewhere.
case "$(uname -m)" in arm64|aarch64) ARCH=arm64 ;; *) ARCH=amd64 ;; esac
OLD_BIN="${OLD_BIN:-${REPO_ROOT}/build/oraid-v0.50.17-rc.1-linux-${ARCH}}"

FOUNDATION=orai1afk9zr2hn2jsac63h4hm60vl9z3e5u69gndzf7c99cqge3vzwjzsp4a86q
BRIDGE=orai195269awwnt5m6c843q6w7hp8rt0k7syfu9de4h0wz384slshuzps8y7ccm
MODULE=bridgeliquidity

IMAGE_OLD=tests-0.50.18-old:local
IMAGE_NEW=tests-0.50.18-new:local
NODES=(node1 node2 node3)
IPS=(172.30.0.11 172.30.0.12 172.30.0.13)
RPC_PORTS=(27657 27658 27659)
NODE_URL=tcp://127.0.0.1:26657
FAILED=0
[[ -n "${LIQUIDITY_AMOUNT}" ]] || { echo "LiquidityAmount is not set in v05018/upgrades.go" >&2; exit 1; }

log()  { printf '\033[1;36m==>\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m  ok\033[0m %s\n' "$*"; }
fail() { printf '\033[1;31m  FAIL\033[0m %s\n' "$*"; FAILED=1; }
die()  { printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }
eq()   { if [[ "$2" == "$3" ]]; then ok "$1 ($2)"; else fail "$1: got '$2', want '$3'"; fi; } # eq <desc> <got> <want>

compose() { ( cd "${ROOT_DIR}" && docker compose "$@" ); }
q()       { compose exec -T node1 oraid query "$@" --node "${NODE_URL}" -o json; }
addr_of() { cat "${DATA_DIR}/$1.addr"; }

# One-shot OLD oraid on a node's home, before the network exists.
oraid_at() { local home="$1"; shift; docker run --rm -v "${home}:/orai/.oraid" "${IMAGE_OLD}" "$@" --home /orai/.oraid; }

start_nodes() { # start_nodes <image>
  { echo "services:"; for n in "${NODES[@]}"; do printf '  %s:\n    image: %s\n' "${n}" "$1"; done; } \
    > "${ROOT_DIR}/docker-compose.override.yml"
  compose up -d --force-recreate 2>&1 | tail -3
}

height_of() {
  local port=$(( 27656 + ${1#node} ))
  curl -sf -m 3 "http://127.0.0.1:${port}/status" 2>/dev/null | jq -r '.result.sync_info.latest_block_height // empty' || true
}
wait_height() { # wait_height <node> <height> [timeout]
  local h=
  for _ in $(seq 1 "${3:-90}"); do
    h=$(height_of "$1"); [[ -n "${h}" && "${h}" -ge "$2" ]] && return 0
    sleep 1
  done
  compose logs --tail 40 "$1" || true
  die "$1 did not reach height $2 (last=${h:-none})"
}
wait_all() { local n; for n in "${NODES[@]}"; do wait_height "${n}" "$@"; done; ok "all 3 nodes at height >= $1"; }

balance_of() { q bank balance "$1" "${DENOM}" | jq -r '.balance.amount // "0"'; }
supply_at()  { q bank total-supply-of "${DENOM}" --height "$1" | jq -r '.amount.amount // .amount'; }

wait_tx() { # wait_tx <broadcast json> -> TX_CODE, TX_LOG, TX_JSON
  local hash; TX_JSON="$1"
  TX_CODE=$(jq -r '.code // empty' <<<"$1" 2>/dev/null || true); TX_LOG=$(jq -r '.raw_log // empty' <<<"$1" 2>/dev/null || true)
  [[ -n "${TX_CODE}" ]] || { TX_CODE=cli-error; TX_LOG="$1"; return 0; }
  [[ "${TX_CODE}" == 0 ]] || return 0
  hash=$(jq -r .txhash <<<"$1")
  for _ in $(seq 1 30); do
    if TX_JSON=$(q tx "${hash}" 2>/dev/null); then
      TX_CODE=$(jq -r .code <<<"${TX_JSON}"); TX_LOG=$(jq -r '.raw_log // empty' <<<"${TX_JSON}"); return 0
    fi
    sleep 1
  done
  TX_CODE=timeout; TX_LOG="tx ${hash} not included"
}
node_tx() { # node_tx <node> <tx args...>
  local n="$1" out; shift
  out=$(compose exec -T "${n}" oraid tx "$@" --from "${n}" --node "${NODE_URL}" --keyring-backend test \
    --chain-id "${CHAIN_ID}" --gas 800000 --gas-prices "0.0025${DENOM}" -y -o json 2>&1) || true
  wait_tx "${out}"
}
must_tx() { node_tx "$@"; [[ "${TX_CODE}" == 0 ]] || die "tx failed ($2 $3): code=${TX_CODE} ${TX_LOG}"; }

event_attr() { jq -r --arg t "$1" --arg k "$2" '[.events[]|select(.type==$t)|.attributes[]|select(.key==$k)|.value]|last // empty' <<<"${TX_JSON}" | tr -d '"'; }

deploy_msg() { # deploy_msg <authority> <amount> -> json
  jq -nc --arg a "$1" --arg d "${DENOM}" --arg n "$2" \
    '{"@type":"/cosmwasm.bridgeliquidity.v1.MsgDeployLiquidity",authority:$a,amount:[{denom:$d,amount:$n}]}'
}
# Submits from node1 (1 vote), then node2 votes and executes. Sets EXEC_FIRST / EXEC_SECOND.
group_run() { # group_run <msg json> <title>
  jq -n --arg g "${FOUNDATION}" --arg p "$(addr_of node1)" --arg t "$2" --argjson m "$1" \
    '{group_policy_address:$g,messages:[$m],metadata:"",proposers:[$p],title:$t,summary:$t}' \
    | compose exec -T node1 sh -c 'cat > /tmp/proposal.json'
  must_tx node1 group submit-proposal /tmp/proposal.json --exec try
  local id; id=$(event_attr cosmos.group.v1.EventSubmitProposal proposal_id)
  EXEC_FIRST=$(event_attr cosmos.group.v1.EventExec result)
  BRIDGE_AFTER_FIRST=$(balance_of "${BRIDGE}")
  must_tx node2 group vote "${id}" "$(addr_of node2)" VOTE_OPTION_YES "" --exec try
  EXEC_SECOND=$(event_attr cosmos.group.v1.EventExec result)
  EXEC_LOGS=$(event_attr cosmos.group.v1.EventExec logs)
}

# Submits a software-upgrade proposal for ${UPGRADE_NAME} at height $1, votes yes from
# every validator, waits for the outcome. Sets PROP_ID, PROP_STATUS, PROP_REASON.
gov_upgrade() {
  must_tx node1 upgrade software-upgrade "${UPGRADE_NAME}" --upgrade-height "$1" --upgrade-info '{}' --no-validate \
    --title "upgrade ${UPGRADE_NAME}" --summary "upgrade test" --deposit "20000000${DENOM}"
  PROP_ID=$(event_attr submit_proposal proposal_id)
  local n pids=()
  for n in "${NODES[@]}"; do ( must_tx "${n}" gov vote "${PROP_ID}" yes ) & pids+=($!); done
  for n in "${pids[@]}"; do wait "${n}" || die "vote failed"; done
  for _ in $(seq 1 40); do
    local p; p=$(q gov proposal "${PROP_ID}")
    PROP_STATUS=$(jq -r '.proposal.status' <<<"${p}"); PROP_REASON=$(jq -r '.proposal.failed_reason // empty' <<<"${p}")
    case "${PROP_STATUS}" in *PASSED|*FAILED|*REJECTED|3|4|5) return 0 ;; esac
    sleep 1
  done
  die "proposal ${PROP_ID} still ${PROP_STATUS}"
}

finish() { [[ ${FAILED} -eq 0 ]] || die "$(basename "$0"): some checks failed"; ok "$(basename "$0") PASS"; }
