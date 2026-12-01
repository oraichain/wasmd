# tests-0.50.17 — governance upgrade v0.50.16 → v0.50.17 (3 validators, Docker, linux/amd64)

Modelled on `scripts/tests-0.50.15`. Everything runs as `linux/amd64` containers
(QEMU on Apple silicon).

| | binary | source |
|---|---|---|
| **OLD** | v0.50.16 (what mainnet runs) | `git archive v0.50.16`, compiled in `Dockerfile.old` (dynamic, `libwasmvm.x86_64.so`) |
| **NEW** | v0.50.17 (private-dependency build) | the **published artifact** `build/oraid-v${NEW_VERSION}-linux-amd64` (static-pie) — not recompiled by the test |

Build the NEW artifact first (on the branch that carries `app/upgrades/v05017`):

```bash
VERSION=0.50.17-rc.1 PLATFORMS=linux/amd64 bash scripts/docker-build-release.sh
```

## Run

```bash
cd scripts/tests-0.50.17/scripts
./run-all.sh                  # 00 → 05 (first run builds OLD via QEMU: ~15-20 min, then cached)
SKIP_BUILD=1 ./run-all.sh     # reuse images
NEW_VERSION=0.50.17-rc.2 ./run-all.sh   # use another release binary in build/
./99-clean.sh                 # stop + wipe data/
```

## Steps

| script | what it does |
|---|---|
| `00-build.sh [old\|new\|all]` | OLD image from tag v0.50.16; NEW image from `build/` binary (sha256 checked against `sha256sums-v*.txt`) |
| `01-init.sh` | genesis with OLD: 3 validators (power 34/33/33), short gov periods (voting 15s) |
| `02-run-old.sh` | start the network on OLD, assert blocks advance, `v0.50.17` not applied |
| `03b-deploy-contract.sh` | store/instantiate `hackatom` on OLD (regression check for the wasmvm bump) |
| `03c-blacklist.sh` | create the foundation x/group (policy == `FoundationGroupPolicyAddress`), fund `victim`, blacklist it through a group proposal; assert outbound blocked / inbound allowed |
| `04-gov-upgrade.sh` | gov `MsgSoftwareUpgrade` → all 3 vote → halt at H → swap to NEW → resume. Asserts: `upgrade applied`, handler logs, `oraid version == NEW_VERSION`, PIE, contract query + execute, blacklist intact + enforced, `MsgRemoveBlacklistAndRecover` sweeps victim → dest |
| `05-restart-check.sh` | cold-restart all 3 nodes on NEW; contract + blacklist still fine |

Ports: RPC 26657/26658/26659, gRPC 9090-9092. Subnet `172.29.0.0/16`.

## Notes

* NEW is whatever file sits in `build/`; rebuild it from the committed code before
  publishing, then re-run the test with that exact file.
* The foundation policy address is deterministic only because the group is the
  first policy on the fresh chain — `03c` asserts this.
