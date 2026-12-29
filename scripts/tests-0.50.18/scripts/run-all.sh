#!/usr/bin/env bash
# Build and run everything. SKIP_BUILD=1 reuses the images. The network is left running.
set -euo pipefail
cd "$(dirname "$0")"
[[ "${SKIP_BUILD:-0}" == 1 ]] || ./00-build.sh
for s in 01-init 02-run-old 03-gov-upgrade 04-deploy 05-restart-check; do echo; echo "### ${s}"; "./${s}.sh"; done
