#!/usr/bin/env bash
# Full v0.50.16 -> v0.50.17 upgrade test (3 validators, docker, linux/amd64).
#   ./run-all.sh            build (if missing) + run everything
#   SKIP_BUILD=1 ./run-all.sh   reuse already-built images
set -euo pipefail
cd "$(dirname "$0")"
source ./lib.sh
if [[ "${SKIP_BUILD:-0}" != "1" ]]; then
  docker image inspect "${IMAGE_OLD}" >/dev/null 2>&1 || ./00-build.sh old
  ./00-build.sh new   # cheap: re-wraps build/oraid-v${NEW_VERSION}-linux-amd64 every time
fi
./01-init.sh
./02-run-old.sh
./03b-deploy-contract.sh
./03c-blacklist.sh
./04-gov-upgrade.sh
./05-restart-check.sh
