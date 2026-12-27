#!/usr/bin/env bash
set -euo pipefail

# Driver script for real MumboApp macOS UI-reference captures (DEBUG only).
# Always enforces a logged-in macOS WindowServer session, fails closed on any
# missing focus or invalid PNG output, and never emits offscreen fallbacks.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
PACKAGE_PATH="${REPO_ROOT}/clients/apple"

ALL_SCENARIOS=(
  welcome
  connected-chat
  sidebar-search-revealed
  quicklook
  message-actions
  message-actions-states
  live-stage
  live-stage-ondemand
  live-stage-active-stats
  go-live-direct
  go-live-whip
  go-live-whip-e2ee
  preferences-audio
  audio-mixer
  sidebar-categories
)

SCENARIO=""
SCHEME="both"
OUT_DIR=""
BACKDROP="none"
NO_BUILD=0

usage() {
  cat <<'EOF'
Usage: scripts/capture-macos-ui-reference.sh --scenario <id|all> --out-dir <dir> [options]

Options:
  --scenario <id|all>              Canonical scenario ID or "all" (required)
  --scheme <light|dark|both>       Color scheme to capture (default: both)
  --out-dir <dir>                  Output directory for PNG captures (required)
  --backdrop <none|gradient|solid> Synthetic backdrop behind window (default: none)
  --no-build                       Reuse existing debug MumboApp binary
  -h, --help                       Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --scenario)
      SCENARIO="${2:-}"
      shift 2
      ;;
    --scheme)
      SCHEME="${2:-}"
      shift 2
      ;;
    --out-dir)
      OUT_DIR="${2:-}"
      shift 2
      ;;
    --backdrop)
      BACKDROP="${2:-}"
      shift 2
      ;;
    --no-build)
      NO_BUILD=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Error: unknown argument '$1'" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if [[ -z "${SCENARIO}" ]]; then
  echo "Error: --scenario is required." >&2
  usage >&2
  exit 2
fi

if [[ -z "${OUT_DIR}" ]]; then
  echo "Error: --out-dir is required." >&2
  usage >&2
  exit 2
fi

case "${SCHEME}" in
  light|dark|both) ;;
  *)
    echo "Error: invalid --scheme '${SCHEME}' (expected light, dark, or both)." >&2
    exit 2
    ;;
esac

case "${BACKDROP}" in
  none|gradient|solid) ;;
  *)
    echo "Error: invalid --backdrop '${BACKDROP}' (expected none, gradient, or solid)." >&2
    exit 2
    ;;
esac

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "Error: capture-macos-ui-reference.sh requires macOS with an active WindowServer session." >&2
  exit 1
fi

# Verify an active GUI WindowServer session (fail closed if headless).
SESSION_MANAGER="$(launchctl managername 2>/dev/null || true)"
if [[ "${SESSION_MANAGER}" != "Aqua" ]]; then
  echo "Error: active macOS Aqua WindowServer session required (found manager '${SESSION_MANAGER:-unknown}')." >&2
  exit 1
fi

if ! python3 -c '
import ctypes, sys
cg = ctypes.cdll.LoadLibrary("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics")
cg.CGSessionCopyCurrentDictionary.restype = ctypes.c_void_p
sys.exit(0 if cg.CGSessionCopyCurrentDictionary() else 1)
'; then
  echo "Error: no active CGSession WindowServer dictionary found (headless session)." >&2
  exit 1
fi

mkdir -p "${OUT_DIR}"

if [[ "${NO_BUILD}" -eq 0 ]]; then
  echo "Building MumboApp (debug)..." >&2
  swift build --package-path "${PACKAGE_PATH}" --product MumboApp
fi

BIN_DIR="$(swift build --package-path "${PACKAGE_PATH}" --show-bin-path)"
APP_BIN="${BIN_DIR}/MumboApp"
if [[ ! -x "${APP_BIN}" ]]; then
  echo "Error: MumboApp binary not found or not executable at '${APP_BIN}'." >&2
  exit 1
fi

SCENARIOS=()
if [[ "${SCENARIO}" == "all" ]]; then
  SCENARIOS=("${ALL_SCENARIOS[@]}")
else
  VALID=0
  for s in "${ALL_SCENARIOS[@]}"; do
    if [[ "$s" == "${SCENARIO}" ]]; then
      VALID=1
      break
    fi
  done
  if [[ "${VALID}" -eq 0 ]]; then
    echo "Error: unknown scenario '${SCENARIO}'." >&2
    exit 2
  fi
  SCENARIOS=("${SCENARIO}")
fi

SCHEMES=()
if [[ "${SCHEME}" == "both" ]]; then
  SCHEMES=(light dark)
else
  SCHEMES=("${SCHEME}")
fi

validate_png() {
  local path="$1"
  python3 - "$path" <<'PY'
import os, sys
path = sys.argv[1]
if not os.path.isfile(path):
    print(f"Error: capture output missing: {path}", file=sys.stderr)
    sys.exit(1)
size = os.path.getsize(path)
if size < 2048:
    print(f"Error: capture output too small ({size} bytes): {path}", file=sys.stderr)
    sys.exit(1)
with open(path, "rb") as f:
    sig = f.read(8)
if sig != b"\x89PNG\r\n\x1a\n":
    print(f"Error: capture output lacks valid PNG signature: {path}", file=sys.stderr)
    sys.exit(1)
PY
}

for scenario_id in "${SCENARIOS[@]}"; do
  for scheme_id in "${SCHEMES[@]}"; do
    out_file="${OUT_DIR}/${scenario_id}-${scheme_id}.png"
    rm -f "${out_file}"
    echo "Capturing ${scenario_id} (${scheme_id}, backdrop=${BACKDROP}) -> ${out_file}" >&2
    MUMBO_UI_REFERENCE_CAPTURE=1 \
    MUMBO_APPLE_MCP_DISABLED=1 \
      "${APP_BIN}" \
      --ui-reference-scenario "${scenario_id}" \
      --ui-reference-scheme "${scheme_id}" \
      --ui-reference-out "${out_file}" \
      --ui-reference-backdrop "${BACKDROP}"
    validate_png "${out_file}"
  done
done
