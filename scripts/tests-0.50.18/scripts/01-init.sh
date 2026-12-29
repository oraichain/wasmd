#!/usr/bin/env bash
# Fresh 3-validator genesis created with the OLD binary, short gov periods.
source "$(dirname "$0")/lib.sh"
docker image inspect "${IMAGE_OLD}" >/dev/null 2>&1 || die "run 00-build.sh first"

compose down -v --remove-orphans >/dev/null 2>&1 || true
rm -rf "${DATA_DIR}"; mkdir -p "${DATA_DIR}/gentxs"
G="${DATA_DIR}/node1/config/genesis.json"

for n in "${NODES[@]}"; do
  mkdir -p "${DATA_DIR}/${n}"
  oraid_at "${DATA_DIR}/${n}" init "${n}" --chain-id "${CHAIN_ID}" --default-denom "${DENOM}" >/dev/null 2>&1
  oraid_at "${DATA_DIR}/${n}" keys add "${n}" --keyring-backend test >/dev/null 2>&1
  oraid_at "${DATA_DIR}/${n}" keys show "${n}" -a --keyring-backend test | tr -d '\r' > "${DATA_DIR}/${n}.addr"
  oraid_at "${DATA_DIR}/node1" genesis add-genesis-account "$(addr_of "${n}")" "200000000000${DENOM}" >/dev/null
done
jq --arg d "${DENOM}" '.app_state.gov.params |= (.voting_period="15s" | .expedited_voting_period="10s"
  | .max_deposit_period="15s" | .min_deposit=[{denom:$d,amount:"1000000"}] | .expedited_min_deposit=[{denom:$d,amount:"2000000"}])' \
  "${G}" > "${G}.tmp" && mv "${G}.tmp" "${G}"
cp "${G}" "${DATA_DIR}/genesis.base.json"

for i in "${!NODES[@]}"; do
  n="${NODES[$i]}"
  [[ "${n}" == node1 ]] || cp "${DATA_DIR}/genesis.base.json" "${DATA_DIR}/${n}/config/genesis.json"
  oraid_at "${DATA_DIR}/${n}" genesis gentx "${n}" "100000000000${DENOM}" --keyring-backend test \
    --chain-id "${CHAIN_ID}" --ip "${IPS[$i]}" >/dev/null 2>&1
  cp "${DATA_DIR}/${n}"/config/gentx/*.json "${DATA_DIR}/gentxs/${n}.json"
done
rm -rf "${DATA_DIR}/node1/config/gentx"; cp -r "${DATA_DIR}/gentxs" "${DATA_DIR}/node1/config/gentx"
oraid_at "${DATA_DIR}/node1" genesis collect-gentxs >/dev/null 2>&1

peers=""
for i in "${!NODES[@]}"; do
  id=$(oraid_at "${DATA_DIR}/${NODES[$i]}" tendermint show-node-id | tr -d '\r')
  peers="${peers:+${peers},}${id}@${IPS[$i]}:26656"
done
for n in "${NODES[@]}"; do
  [[ "${n}" == node1 ]] || cp "${G}" "${DATA_DIR}/${n}/config/genesis.json"
  python3 - "${DATA_DIR}/${n}/config/config.toml" "${peers}" <<'PY'
import re, sys
p, peers = sys.argv[1:]
c = open(p).read()
c = c.replace('addr_book_strict = true', 'addr_book_strict = false').replace('allow_duplicate_ip = false', 'allow_duplicate_ip = true')
c = re.sub(r'(?m)^persistent_peers = ".*"$', f'persistent_peers = "{peers}"', c)
c = re.sub(r'(?m)^timeout_commit = ".*"$', 'timeout_commit = "1s"', c)
open(p, 'w').write(c)
PY
done
finish
