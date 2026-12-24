#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
LIVEKIT_SRC_DIR="${LIVEKIT_SRC_DIR:-/Users/hotxiang/Coding/livekit}"

if [[ -d "${LIVEKIT_SRC_DIR}/cmd/server" ]]; then
  echo "Starting LiveKit SFU from source: ${LIVEKIT_SRC_DIR}"
  cd "${LIVEKIT_SRC_DIR}"
  exec go run ./cmd/server --dev "$@"
fi

if command -v docker >/dev/null 2>&1; then
  echo "LiveKit source not found at ${LIVEKIT_SRC_DIR}; falling back to Docker Compose."
  exec docker compose -f "${REPO_ROOT}/deploy/docker-compose.dev.yml" up redis livekit
fi

echo "Error: Neither LiveKit source (${LIVEKIT_SRC_DIR}/cmd/server) nor docker was found." >&2
echo "Set LIVEKIT_SRC_DIR to your HOTXIANG/livekit checkout or install Docker." >&2
exit 1
