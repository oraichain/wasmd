#!/usr/bin/env bash
# Shared helpers for the tests-0.50.17 3-validator governance-upgrade test
# (v0.50.16 -> v0.50.17), run in Docker as linux/amd64.

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO_ROOT="$(cd "${ROOT_DIR}/../.." && pwd)"
DATA_DIR="${ROOT_DIR}/data"

CHAIN_ID="${CHAIN_ID:-testing}"
DENOM="${DENOM:-orai}"
OLD_TAG="${OLD_TAG:-v0.50.16}"          # binary mainnet runs before the upgrade
UPGRADE_NAME="${UPGRADE_NAME:-v0.50.17}"
# The "new" binary is the published release artifact (not rebuilt here).
NEW_VERSION="${NEW_VERSION:-0.50.17-rc.1}"
NEW_BIN="${NEW_BIN:-${REPO_ROOT}/build/oraid-v${NEW_VERSION}-linux-amd64}"

# x/txfees blacklist authority (x/group policy; first policy created on a fresh chain).
FOUNDATION_POLICY="orai1afk9zr2hn2jsac63h4hm60vl9z3e5u69gndzf7c99cqge3vzwjzsp4a86q"

IMAGE_OLD="tests-0.50.17-old:local"
IMAGE_NEW="tests-0.50.17-new:local"
PLATFORM="linux/amd64"

NODES=(node1 node2 node3)
IPS=(172.29.0.11 172.29.0.12 172.29.0.13)
POWERS=(34 33 33)                       # voting power split (sum 100)
RPC_PORTS=(26657 26658 26659)           # host -> container 26657

log()  { printf '\033[1;36m==>\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m  ok\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m  !!\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }

compose() { ( cd "${ROOT_DIR}" && docker compose "$@" ); }

rpc_of() {  # rpc_of node2 -> http://127.0.0.1:26658
  local n="$1" i
  for i in "${!NODES[@]}"; do [[ "${NODES[$i]}" == "${n}" ]] && { echo "http://127.0.0.1:${RPC_PORTS[$i]}"; return; }; done
  die "unknown node ${n}"
}

# oraid one-shot in a throwaway container bound to a node's home (used pre-network).
oraid_at() {
  local home="$1" image="$2"; shift 2
  docker run --rm --platform "${PLATFORM}" -v "${home}:/orai/.oraid" -e HOME=/orai "${image}" "$@" --home /orai/.oraid
}

# oraid inside a running compose node.
onode() {
  local n="$1"; shift
  compose exec -T "${n}" oraid "$@" --node tcp://127.0.0.1:26657
}

height_of() {
  local n="${1:-node1}"
  curl -sf "$(rpc_of "${n}")/status" 2>/dev/null | jq -r '.result.sync_info.latest_block_height // empty' 2>/dev/null || true
}

# wait until node $1 reports height >= $2 (default now+2). returns 1 on timeout.
wait_height() {
  local n="${1:-node1}" target="${2:-}" timeout="${3:-90}" h=
  [[ -z "${target}" ]] && { h=$(height_of "${n}"); target=$(( ${h:-0} + 2 )); }
  log "waiting for ${n} height >= ${target} (timeout ${timeout}s)"
  for _ in $(seq 1 "${timeout}"); do
    h=$(height_of "${n}")
    [[ -n "${h}" && "${h}" -ge "${target}" ]] && { ok "${n} height=${h}"; return 0; }
    sleep 1
  done
  warn "${n} did not reach height ${target} within ${timeout}s (last=${h:-none})"
  return 1
}

image_elf_type() {
  docker run --rm --platform "${PLATFORM}" --entrypoint readelf "$1" -h /usr/bin/oraid \
    | awk -F: '/Type:/ {gsub(/^[ \t]+/,"",$2); print $2}'
}

# write docker-compose.override.yml pinning every node to $1 (image ref).
pin_all_nodes() {
  local image="$1" f="${ROOT_DIR}/docker-compose.override.yml"
  {
    echo "services:"
    for n in "${NODES[@]}"; do
      printf '  %s:\n    image: %s\n' "${n}" "${image}"
    done
  } > "${f}"
}

# Broadcast a tx from node $1 (key name == node name) and wait for inclusion.
# usage: [TX_FROM=<key>] node_tx node1 <oraid tx args...>   -> sets TX_CODE, TX_LOG, TX_JSON
# (TX_FROM picks another key from that node's keyring, e.g. victim; default key == node name)
node_tx() {
  local n="$1"; shift
  local out hash res
  set +e
  out=$(compose exec -T "${n}" oraid tx "$@" --from "${TX_FROM:-${n}}" --node tcp://127.0.0.1:26657 \
          --keyring-backend test --chain-id "${CHAIN_ID}" --gas 800000 --gas-prices "0.0025${DENOM}" -y -o json 2>&1)
  set -e
  TX_JSON="${out}"
  TX_CODE=$(echo "${out}" | grep -v 'gas estimate' | jq -r '.code // empty' 2>/dev/null || true)
  if [[ -z "${TX_CODE}" ]]; then TX_CODE="cli-error"; TX_LOG="${out}"; return 0; fi
  if [[ "${TX_CODE}" != "0" ]]; then TX_LOG=$(echo "${out}" | jq -r '.raw_log // empty' 2>/dev/null); return 0; fi
  hash=$(echo "${out}" | jq -r '.txhash')
  for _ in $(seq 1 60); do
    res=$(compose exec -T "${n}" oraid query tx "${hash}" --node tcp://127.0.0.1:26657 -o json 2>/dev/null || true)
    if [[ -n "${res}" ]] && echo "${res}" | jq -e '.height and .height != "0"' >/dev/null 2>&1; then
      TX_CODE=$(echo "${res}" | jq -r '.code'); TX_LOG=$(echo "${res}" | jq -r '.raw_log // empty'); TX_JSON="${res}"
      return 0
    fi
    sleep 1
  done
  TX_CODE="timeout"; TX_LOG="timed out waiting for ${hash}"
}

# Submit an x/group proposal (policy ${FOUNDATION_POLICY}, proposer=node $1, --exec try)
# carrying the JSON message $2. Sets EXEC_RESULT (e.g. PROPOSAL_EXECUTOR_RESULT_SUCCESS).
group_propose() {
  local n="$1" msg="$2" title="$3" file="/tmp/proposal-$$.json"
  local proposer; proposer=$(cat "${DATA_DIR}/${n}.addr")
  jq -n --arg policy "${FOUNDATION_POLICY}" --arg p "${proposer}" --arg t "${title}" --argjson m "${msg}" \
    '{group_policy_address:$policy, messages:[$m], metadata:"", proposers:[$p], title:$t, summary:$t}' \
    | compose exec -T "${n}" sh -c "cat > ${file}"
  node_tx "${n}" group submit-proposal "${file}" --exec try
  EXEC_RESULT=""
  [[ "${TX_CODE}" == "0" ]] || return 0
  EXEC_RESULT=$(echo "${TX_JSON}" | jq -r '[.events[] | select(.type=="cosmos.group.v1.EventExec") | .attributes[] | select(.key=="result") | .value] | first // empty' | tr -d '"')
}

balance_of() {  # balance_of <addr> -> integer amount of ${DENOM}
  compose exec -T node1 oraid query bank balance "$1" "${DENOM}" --node tcp://127.0.0.1:26657 -o json 2>/dev/null \
    | jq -r '.balance.amount // "0"'
}

is_blacklisted() {  # is_blacklisted <addr> -> true|false
  compose exec -T node1 oraid query txfees check-blacklist "$1" --node tcp://127.0.0.1:26657 -o json 2>/dev/null \
    | jq -r '.blacklisted // false'
}
