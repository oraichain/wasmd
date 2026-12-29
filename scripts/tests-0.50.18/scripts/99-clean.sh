#!/usr/bin/env bash
# Stop the network and delete its data (images are kept).
source "$(dirname "$0")/lib.sh"
compose down -v --remove-orphans
rm -rf "${DATA_DIR}" "${ROOT_DIR}/docker-compose.override.yml"
ok "cleaned"
