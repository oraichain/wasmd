#!/usr/bin/env bash
# OLD image from the v0.50.17 release binary, NEW image from the current working tree
# (tracked + untracked files, so uncommitted changes are tested too).
source "$(dirname "$0")/lib.sh"

[[ -f "${OLD_BIN}" ]] || die "missing ${OLD_BIN}: build v0.50.17 with scripts/docker-build-release.sh or set OLD_BIN"
sums="$(dirname "${OLD_BIN}")/sha256sums-v0.50.17-rc.1.txt"
if [[ -f "${sums}" ]] && want=$(awk -v f="$(basename "${OLD_BIN}")" '$2==f{print $1}' "${sums}") && [[ -n "${want}" ]]; then
  [[ "$(shasum -a 256 "${OLD_BIN}" | awk '{print $1}')" == "${want}" ]] || die "checksum mismatch for ${OLD_BIN}"
fi
mkdir -p "${ROOT_DIR}/bin/old" && cp "${OLD_BIN}" "${ROOT_DIR}/bin/old/oraid" && chmod +x "${ROOT_DIR}/bin/old/oraid"
log "old = ${OLD_BIN}"
docker build -q -f "${ROOT_DIR}/Dockerfile.old" -t "${IMAGE_OLD}" "${ROOT_DIR}"

log "new = working tree, LiquidityAmount=${LIQUIDITY_AMOUNT}"
ctx=$(mktemp -d); trap 'rm -rf "${ctx}"' EXIT
( cd "${REPO_ROOT}" && git ls-files -z -co --exclude-standard -- go.mod go.sum app benchmarks client cmd indexer server streaming x \
    | while IFS= read -r -d '' f; do [[ -e "$f" ]] && printf '%s\0' "$f"; done | tar --null -T - -cf - ) | tar -xf - -C "${ctx}"
docker build -f "${ROOT_DIR}/Dockerfile.new" -t "${IMAGE_NEW}" \
  --build-arg VERSION="${NEW_VERSION}" "${ctx}"
eq "new binary version" "$(docker run --rm "${IMAGE_NEW}" version 2>&1 | tr -d '\r')" "${NEW_VERSION}"
finish
