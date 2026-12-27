#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APPLE_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${APPLE_DIR}/../.." && pwd)"
PACKAGER="${REPO_ROOT}/scripts/package-macos-dmg.sh"
APP_DIR="${APPLE_DIR}/.build/Mumbo.app"

NO_OPEN=0
NEW_INSTANCE=0

for arg in "$@"; do
  case "${arg}" in
    --no-open)
      NO_OPEN=1
      ;;
    --new-instance)
      NEW_INSTANCE=1
      ;;
    -h|--help)
      cat <<'EOF'
Usage: ./scripts/run-macos-app.sh [--no-open] [--new-instance]

Builds MumboApp via SwiftPM, packages .build/Mumbo.app with
NSMicrophoneUsageDescription, ad-hoc signs it, and launches it on macOS.

Options:
  --no-open        Build and sign the .app bundle without launching it.
  --new-instance   Launch a new instance with `open -n` (useful for 2-client voice tests).
EOF
      exit 0
      ;;
    *)
      echo "Unknown option: ${arg}" >&2
      exit 1
      ;;
  esac
done

cd "${APPLE_DIR}"
swift build --product MumboApp

BIN_DIR="$(swift build --show-bin-path)"
if [[ ! -x "${BIN_DIR}/MumboApp" ]]; then
  echo "Expected MumboApp binary at ${BIN_DIR}/MumboApp" >&2
  exit 1
fi

"${PACKAGER}" \
  --mode app-only \
  --single-arch \
  --bin-dir "${BIN_DIR}" \
  --output-dir "${APPLE_DIR}/.build" \
  --bundle-id io.github.mumboorg.mumbo \
  --ad-hoc
echo "Packaged and signed ${APP_DIR}"

if [[ "${NO_OPEN}" -eq 0 ]]; then
  if [[ "${NEW_INSTANCE}" -eq 1 ]]; then
    open -n "${APP_DIR}"
  else
    open "${APP_DIR}"
  fi
fi
