# syntax=docker/dockerfile:1

# Please, when adding/editing this Dockerfile also take care of Dockerfile.cosmovisor as well
# Pinned to match go.mod's `toolchain go1.23.8` exactly — the golang:1.22-alpine
# base's GOTOOLCHAIN=local blocks the usual auto-download-newer-toolchain
# mechanism, so `go mod download` fails with "go.mod requires go >= 1.23.6"
# unless the base image already ships that version.
ARG GO_VERSION="1.23.8"
ARG RUNNER_IMAGE="alpine:3.18"
ARG BUILD_TAGS="netgo,ledger,muslc"

# --------------------------------------------------------
# Module source for the private dependencies
# --------------------------------------------------------
# Empty by default. Overridden by `--build-context modcache=$(go env GOMODCACHE)`
# to build fully offline from the host's module cache (no SSH needed in the
# container, see scripts/docker-build-release.sh MODE=modcache). When left
# empty the builder fetches the private modules over SSH (--ssh default).
FROM scratch AS modcache

# --------------------------------------------------------
# Builder
# --------------------------------------------------------

FROM golang:${GO_VERSION}-alpine3.20 as builder
ENV GO_PATH="/go"
ARG GIT_VERSION
ARG GIT_COMMIT
ARG BUILD_TAGS

RUN apk add --no-cache \
  ca-certificates \
  build-base \
  linux-headers \
  binutils-gold \
  xz \
  file \
  git \
  openssh-client

# Download go dependencies
WORKDIR /oraichain
## debug only
# COPY debug debug
COPY go.mod go.sum ./
# go.mod redirects three modules to private (embargoed) forks:
#   github.com/CosmWasm/wasmvm/v2     => github.com/sec-cosmos/cosmos-wasmvm-priv-dec-1-2026/v2
#   github.com/cosmos/cosmos-sdk      => github.com/oraichain/private-cosmos-sdk
#   github.com/cometbft/cometbft      => github.com/oraichain/private-cometbft
# Two ways to get them into the build:
#   1. offline (default in scripts/docker-build-release.sh): the host's module
#      cache is bind-mounted at /modcache and used as a file:// GOPROXY.
#   2. SSH: forward the host's ssh-agent at build time
#        docker buildx build --ssh default -f Dockerfile ...
#      (the repos are private; SSH key access is the only path).
ENV GOPRIVATE=github.com/sec-cosmos/*,github.com/oraichain/private-*
ENV GIT_SSH_COMMAND="ssh -o StrictHostKeyChecking=accept-new"
# --mount=type=ssh only forwards the agent socket (so `ssh` can authenticate) — it
# does NOT rewrite HTTPS module URLs to SSH. Redirect the private repos to SSH
# explicitly, same as a host-side git config (this container has no access to
# ~/.gitconfig).
RUN git config --global url."ssh://git@github.com/sec-cosmos/".insteadOf "https://github.com/sec-cosmos/" \
  && git config --global url."ssh://git@github.com/oraichain/private-cosmos-sdk".insteadOf "https://github.com/oraichain/private-cosmos-sdk" \
  && git config --global url."ssh://git@github.com/oraichain/private-cometbft".insteadOf "https://github.com/oraichain/private-cometbft"
# Sourced by every RUN that touches Go modules: switch to the offline file://
# proxy when the host module cache is mounted, otherwise keep the SSH setup.
COPY <<'EOF' /usr/local/bin/goenv.sh
if [ -d /modcache/cache/download ]; then
  echo "goenv: using host module cache (offline)"
  export GOPROXY=file:///modcache/cache/download GOSUMDB=off
  unset GOPRIVATE
else
  echo "goenv: fetching private modules over SSH"
fi
EOF
RUN --mount=type=cache,target=/root/.cache/go-build \
  --mount=type=cache,target=/root/go/pkg/mod \
  --mount=type=ssh \
  --mount=type=bind,from=modcache,target=/modcache \
  . /usr/local/bin/goenv.sh && go mod download

# Cosmwasm - libwasmvm_muslc: the private fork ships the static lib compressed
# (.a.xz) inside the Go module. The linker looks for the plain .a via a -L flag
# that cgo hardcodes to the module's own internal/api/ dir (${SRCDIR}-relative,
# NOT /lib) — decompress it there in place (module cache files are read-only;
# chmod first). Integrity is covered by go.sum instead of a separate sha256 check.
RUN --mount=type=cache,target=/root/go/pkg/mod \
  --mount=type=bind,from=modcache,target=/modcache \
  set -eux; \
  . /usr/local/bin/goenv.sh; \
  ARCH="$(uname -m)"; \
  API_DIR="$(go list -m -f '{{.Dir}}' github.com/CosmWasm/wasmvm/v2)/internal/api"; \
  chmod u+w "${API_DIR}"; \
  unxz -k -f "${API_DIR}/libwasmvm_muslc.${ARCH}.a.xz"


# Copy the remaining files
COPY . .

# Build oraid binary (module cache + ssh forwarded again: this RUN doesn't inherit the
# filesystem state of the cache-mounted `go mod download` step above).
RUN --mount=type=cache,target=/root/.cache/go-build \
  --mount=type=cache,target=/root/go/pkg/mod \
  --mount=type=ssh \
  --mount=type=bind,from=modcache,target=/modcache \
  . /usr/local/bin/goenv.sh \
  && LEDGER_ENABLED=false BUILD_TAGS=muslc LINK_STATICALLY=true \
    make install ${GIT_VERSION:+VERSION=$GIT_VERSION} ${GIT_COMMIT:+COMMIT=$GIT_COMMIT}
RUN echo "Ensuring binary is statically linked ..." \
  && (file /go/bin/oraid | grep -E "statically linked|static-pie linked")

# --------------------------------------------------------
# Export: only the binary, for `--target export --output type=local,dest=...`
# (defined before the runner so the default image target stays the runner)
# --------------------------------------------------------

FROM scratch AS export
COPY --from=builder /go/bin/oraid /oraid

# --------------------------------------------------------
# Runner
# --------------------------------------------------------

FROM ${RUNNER_IMAGE}

COPY --from=builder /go/bin/oraid /bin/oraid
ENV HOME=/oraichain
WORKDIR /oraichain

EXPOSE 26656
EXPOSE 26657
EXPOSE 1317
# Note: uncomment the line below if you need pprof in localoraichain
# We disable it by default in out main Dockerfile for security reasons
# EXPOSE 6060

ENTRYPOINT ["oraid"]