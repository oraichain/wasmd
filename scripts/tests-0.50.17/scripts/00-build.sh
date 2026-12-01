#!/usr/bin/env bash
# Build the two images used by the v0.50.16 -> v0.50.17 upgrade test:
#   tests-0.50.17-old:local <- git archive v0.50.16 (what mainnet runs today), compiled
#                              for linux/amd64 with `docker buildx build --platform
#                              linux/amd64` (QEMU on Apple silicon: slow, cached after
#                              the first run), binary + libwasmvm.so extracted to bin/old/.
#   tests-0.50.17-new:local <- the published release binary (static, PIE) wrapped in a
#                              COPY-only runtime image. It is NOT recompiled here: the
#                              test must exercise the very file that gets published.
#                              Produce it with scripts/docker-build-release.sh on the
#                              branch that carries the v0.50.17 handler.
#
#   MODE=old|new|all  (default all)
#   NEW_BIN=<path>    override the release binary (default build/oraid-v${NEW_VERSION}-linux-amd64)
set -euo pipefail
source "$(dirname "$0")/lib.sh"

MODE="${1:-all}"

# Compile a Dockerfile for linux/amd64 and extract /usr/bin/oraid to bin/<name>/ on
# the host. If the binary is dynamically linked against libwasmvm, also extract the
# exact .so named in its DT_NEEDED entry.
extract_amd64_binary() {
  local name="$1" dockerfile="$2" context="$3"; shift 3
  local builder_image="tests-0.50.17-${name}-amd64-builder:local"
  local out="${ROOT_DIR}/bin/${name}"

  log "compiling ${name} for ${PLATFORM} (docker buildx; QEMU if the host is arm64)"
  docker buildx build --platform "${PLATFORM}" --load "$@" \
    -f "${dockerfile}" -t "${builder_image}" "${context}"

  rm -rf "${out}"; mkdir -p "${out}/lib"
  local cid; cid=$(docker create --platform "${PLATFORM}" "${builder_image}")
  docker cp "${cid}:/usr/bin/oraid" "${out}/oraid"

  local needed; needed=$(docker run --rm --platform "${PLATFORM}" --entrypoint readelf "${builder_image}" \
      -d /usr/bin/oraid 2>/dev/null | awk -F'[][]' '/NEEDED/ && /libwasmvm/ {print $2}')
  if [[ -n "${needed}" ]]; then
    docker cp "${cid}:/usr/lib/${needed}" "${out}/lib/${needed}"
    ok "extracted ${out}/oraid + lib/${needed} (dynamic)"
  else
    ok "extracted ${out}/oraid (static, no libwasmvm.so dependency)"
  fi

  docker rm "${cid}" >/dev/null
}

package_runtime() {
  local name="$1" image="$2" dockerfile="$3"
  [[ -x "${ROOT_DIR}/bin/${name}/oraid" ]] || die "no binary at bin/${name}/oraid"
  docker build --platform "${PLATFORM}" -f "${dockerfile}" -t "${image}" "${ROOT_DIR}"
  ok "${image}  (ELF Type: $(image_elf_type "${image}"))"
}

build_old() {
  local tmp; tmp="$(mktemp -d)"
  trap 'rm -rf "${tmp}"' RETURN
  git -C "${REPO_ROOT}" rev-parse -q --verify "refs/tags/${OLD_TAG}" >/dev/null || die "git tag ${OLD_TAG} not found"
  log "old = tag ${OLD_TAG} ($(git -C "${REPO_ROOT}" rev-parse --short "${OLD_TAG}^{commit}"))"
  git -C "${REPO_ROOT}" archive "${OLD_TAG}" | tar -x -C "${tmp}"
  extract_amd64_binary old "${ROOT_DIR}/Dockerfile.old" "${tmp}"
  package_runtime old "${IMAGE_OLD}" "${ROOT_DIR}/Dockerfile.old-runtime"
}

build_new() {
  [[ -f "${NEW_BIN}" ]] || die "release binary not found: ${NEW_BIN}
  build it first (on the branch with the v0.50.17 handler):
    VERSION=${NEW_VERSION} PLATFORMS=linux/amd64 bash scripts/docker-build-release.sh"

  # verify against the checksum file written by docker-build-release.sh, when present
  local sums; sums="$(dirname "${NEW_BIN}")/sha256sums-v${NEW_VERSION}.txt"
  if [[ -f "${sums}" ]]; then
    local want got; want=$(awk -v f="$(basename "${NEW_BIN}")" '$2==f {print $1}' "${sums}")
    got=$(shasum -a 256 "${NEW_BIN}" | awk '{print $1}')
    [[ -z "${want}" || "${want}" == "${got}" ]] || die "checksum mismatch for ${NEW_BIN}: want ${want}, got ${got}"
    ok "sha256 ${got}"
  fi
  file "${NEW_BIN}" | grep -q 'x86-64' || die "${NEW_BIN} is not a linux/amd64 binary"

  log "new = ${NEW_BIN}"
  rm -rf "${ROOT_DIR}/bin/new"; mkdir -p "${ROOT_DIR}/bin/new"
  cp "${NEW_BIN}" "${ROOT_DIR}/bin/new/oraid"; chmod +x "${ROOT_DIR}/bin/new/oraid"
  package_runtime new "${IMAGE_NEW}" "${ROOT_DIR}/Dockerfile.new-runtime"
}

case "${MODE}" in
  old) build_old ;;
  new) build_new ;;
  all) build_old; build_new ;;
  *)   die "usage: $0 [old|new|all]" ;;
esac
