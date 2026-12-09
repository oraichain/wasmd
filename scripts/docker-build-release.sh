#!/usr/bin/env bash
# Build static (musl, static-pie) oraid binaries for linux/amd64 and linux/arm64
# with Docker and write them to ./build.
#
# The private dependencies (wasmvm / cosmos-sdk / cometbft forks, see the replace
# directives in go.mod) are not public, so the binary is the only thing published.
#
# Usage:
#   VERSION=0.50.17-rc.1 bash scripts/docker-build-release.sh
#
# Env:
#   VERSION     version string baked into the binary, without the leading "v"
#               (default: `git describe --tags --always` without "v")
#   PLATFORMS   space separated (default: "linux/amd64 linux/arm64")
#   MODE        modcache (default) | ssh
#                 modcache: the private modules are taken from the host's Go
#                           module cache (they must already be downloaded, which
#                           this script ensures with `go mod download`). No SSH
#                           and no passphrase needed inside Docker.
#                 ssh:      the container fetches them over SSH with the host's
#                           ssh-agent (starts a temporary agent and runs ssh-add,
#                           so you are asked for the key passphrase once).
#   SSH_KEY     key for MODE=ssh (default: ~/.ssh/id_ed25519)
#   OUT         output dir (default: build)
#
# Note: the non-native platform runs under QEMU and is several times slower.
set -euo pipefail

cd "$(dirname "$0")/.."

PLATFORMS="${PLATFORMS:-linux/amd64 linux/arm64}"
MODE="${MODE:-modcache}"
SSH_KEY="${SSH_KEY:-$HOME/.ssh/id_ed25519}"
OUT="${OUT:-build}"
VERSION="${VERSION:-$(git describe --tags --always | sed 's/^v//')}"
COMMIT="$(git rev-parse HEAD)"

if [[ -n "$(git status --porcelain --untracked-files=no)" ]]; then
  echo "WARNING: working tree has uncommitted changes; the binary reports commit $COMMIT"
  echo "         but includes the local modifications. Commit before publishing."
fi

echo "version:   $VERSION"
echo "commit:    $COMMIT"
echo "platforms: $PLATFORMS"
echo "mode:      $MODE"
echo

mkdir -p "$OUT"
tmp="$(mktemp -d)"
cleanup() {
  rm -rf "$tmp"
  if [[ -n "${SSH_AGENT_PID:-}" ]]; then ssh-agent -k >/dev/null 2>&1 || true; fi
}
trap cleanup EXIT

extra_args=()
case "$MODE" in
  modcache)
    echo "== ensure all modules are in the host module cache"
    go mod download
    extra_args+=(--build-context "modcache=$(go env GOMODCACHE)")
    ;;
  ssh)
    if ! ssh-add -l >/dev/null 2>&1; then
      eval "$(ssh-agent -s)" >/dev/null
      ssh-add "$SSH_KEY"
    fi
    extra_args+=(--ssh default)
    ;;
  *)
    echo "unknown MODE=$MODE (use modcache or ssh)" >&2
    exit 1
    ;;
esac

for platform in $PLATFORMS; do
  suffix="${platform//\//-}" # linux/amd64 -> linux-amd64
  dest="$tmp/$suffix"
  echo "== build $platform"
  docker buildx build \
    --platform "$platform" \
    --target export \
    --build-arg "GIT_VERSION=$VERSION" \
    --build-arg "GIT_COMMIT=$COMMIT" \
    "${extra_args[@]}" \
    --output "type=local,dest=$dest" \
    -f Dockerfile .
  bin="$OUT/oraid-v$VERSION-$suffix"
  mv -f "$dest/oraid" "$bin"
  chmod +x "$bin"
  file "$bin" || true
done

echo
echo "== checksums"
(
  cd "$OUT"
  files=()
  for platform in $PLATFORMS; do files+=("oraid-v$VERSION-${platform//\//-}"); done
  shasum -a 256 "${files[@]}" | tee "sha256sums-v$VERSION.txt"
)
echo
echo "done -> $OUT/"
