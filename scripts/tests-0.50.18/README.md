# tests-0.50.18 — governance upgrade v0.50.17 → v0.50.18 (`x/bridgeliquidity`)

3 validators in Docker, running natively (arm64 on Apple silicon, amd64 elsewhere).

| | binary |
|---|---|
| **OLD** | release artifact `build/oraid-v0.50.17-rc.1-linux-<arch>` (override with `OLD_BIN`) |
| **NEW** | compiled from the current working tree, uncommitted changes included |

The expected liquidity is read from `LiquidityAmount` in `app/upgrades/v05018/upgrades.go`,
i.e. the same value that ships in the release.

## Run

```bash
cd scripts/tests-0.50.18/scripts
./run-all.sh                # build + everything
SKIP_BUILD=1 ./run-all.sh   # reuse the images
./99-clean.sh               # stop the network and wipe data/
```

Each run wipes `data/` and leaves the network running afterwards. RPC: 27657, 27658, 27659.

| script | checks |
|---|---|
| `02-run-old.sh` | foundation x/group (2-of-3); dust sent to the future module address on OLD |
| `03-gov-upgrade.sh` | vote → halt → swap → resume; dusted account converted, balance, no permissions, supply delta |
| `04-deploy.sh` | nothing moves with 1 vote, 2nd vote deploys; refused: over balance, wrong authority, `MsgSend` to the module, re-running the upgrade |
| `05-restart-check.sh` | cold restart: balances unchanged, same app hash on all nodes |

Not covered: the bridge contract does not exist on this chain, so releasing deployed
liquidity on a real bridge-in must be tested on a testnet with the contract and a relayer.
