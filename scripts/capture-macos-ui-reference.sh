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
TIMEOUT_SECONDS="${MUMBO_CAPTURE_TIMEOUT_SECONDS:-45}"

usage() {
  cat <<'EOF'
Usage: scripts/capture-macos-ui-reference.sh --scenario <id|all> --out-dir <dir> [options]

Options:
  --scenario <id|all>              Canonical scenario ID or "all" (required)
  --scheme <light|dark|both>       Color scheme to capture (default: both)
  --out-dir <dir>                  Output directory for PNG captures (required)
  --backdrop <none|gradient|solid> Synthetic backdrop behind window (default: none)
  --timeout <seconds>              Per-scenario watchdog timeout in seconds (default: $MUMBO_CAPTURE_TIMEOUT_SECONDS or 45)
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
    --timeout)
      TIMEOUT_SECONDS="${2:-}"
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

if ! python3 - "${TIMEOUT_SECONDS}" <<'PY'
import math, sys
raw = sys.argv[1]
try:
    val = float(raw)
except ValueError:
    sys.exit(1)
if not math.isfinite(val) or val <= 0:
    sys.exit(1)
PY
then
  echo "Error: invalid --timeout '${TIMEOUT_SECONDS}' (expected positive number of seconds)." >&2
  exit 2
fi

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

version_major() {
  local ver="$1"
  printf '%s' "${ver%%.*}"
}

version_lt() {
  awk -v a="$1" -v b="$2" '
    BEGIN {
      na = split(a, pa, "."); nb = split(b, pb, ".");
      n = (na > nb ? na : nb);
      for (i = 1; i <= n; i++) {
        va = (i <= na ? pa[i] + 0 : 0);
        vb = (i <= nb ? pb[i] + 0 : 0);
        if (va < vb) exit 0;
        if (va > vb) exit 1;
      }
      exit 1;
    }'
}

is_macho() {
  local target="$1"
  [[ -f "${target}" && ! -L "${target}" ]] || return 1
  file -b "${target}" 2>/dev/null | grep -q "Mach-O"
}

MACHO_LIST=""
cleanup_tmp() {
  if [[ -n "${MACHO_LIST}" ]]; then
    rm -f "${MACHO_LIST}"
  fi
}
trap cleanup_tmp EXIT

sign_app_inside_out() {
  local app_dir="$1"
  local app_bin="$2"

  MACHO_LIST="$(mktemp "${TMPDIR:-/tmp}/mumbo-ui-ref-macho.XXXXXX")"
  : > "${MACHO_LIST}"

  local search_roots=(
    "${app_dir}/Contents/Frameworks"
    "${app_dir}/Contents/PlugIns"
    "${app_dir}/Contents/Helpers"
    "${app_dir}/Contents/Resources"
  )
  local root=""
  for root in "${search_roots[@]}"; do
    [[ -d "${root}" ]] || continue
    while IFS= read -r -d '' candidate; do
      if is_macho "${candidate}"; then
        printf '%d\t%s\n' "${#candidate}" "${candidate}" >> "${MACHO_LIST}"
      fi
    done < <(find "${root}" -type f -print0)
  done

  if [[ -s "${MACHO_LIST}" ]]; then
    while IFS=$'\t' read -r _len macho_path; do
      codesign --force --sign - "${macho_path}"
    done < <(sort -rn "${MACHO_LIST}")
  fi
  rm -f "${MACHO_LIST}"
  MACHO_LIST=""

  shopt -s nullglob
  local fw=""
  for fw in "${app_dir}/Contents/Frameworks/"*.framework; do
    if [[ -d "${fw}" ]]; then
      codesign --force --sign - "${fw}"
    fi
  done
  local bundle=""
  for bundle in "${app_dir}/Contents/Resources/"*.bundle; do
    if [[ -d "${bundle}" && -f "${bundle}/Contents/Info.plist" ]]; then
      codesign --force --sign - "${bundle}"
    fi
  done
  shopt -u nullglob

  codesign --force --sign - "${app_bin}"
  codesign --force --sign - "${app_dir}"

  shopt -s nullglob
  for fw in "${app_dir}/Contents/Frameworks/"*.framework; do
    if [[ -d "${fw}" ]]; then
      codesign --verify --strict "${fw}"
    fi
  done
  shopt -u nullglob
  codesign --verify --strict "${app_dir}"
}

verify_info_plist_sdk() {
  local plist_path="$1"
  local expected_dtsdk="$2"
  python3 - "${plist_path}" "${expected_dtsdk}" <<'PY'
import plistlib, sys
plist_path, expected = sys.argv[1], sys.argv[2]
try:
    with open(plist_path, "rb") as f:
        data = plistlib.load(f)
except Exception as exc:
    print(f"Error: failed to read Contents/Info.plist at '{plist_path}': {exc}", file=sys.stderr)
    sys.exit(1)
actual = data.get("DTSDKName")
if actual != expected:
    print(
        f"Error: Contents/Info.plist DTSDKName mismatch (expected '{expected}', found '{actual}').",
        file=sys.stderr,
    )
    sys.exit(1)
PY
}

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

for cmd in ditto otool install_name_tool codesign file; do
  if ! command -v "${cmd}" >/dev/null 2>&1; then
    echo "Error: required macOS tool not found: '${cmd}'." >&2
    exit 1
  fi
done

HOST_MACOS_VERSION="$(sw_vers -productVersion 2>/dev/null || true)"
HOST_MACOS_MAJOR="$(version_major "${HOST_MACOS_VERSION}")"
MACOS_SDK_VERSION="$(xcrun --sdk macosx --show-sdk-version 2>/dev/null || true)"
MACOS_SDK_BUILD="$(xcrun --sdk macosx --show-sdk-build-version 2>/dev/null || true)"

if [[ "${HOST_MACOS_MAJOR}" =~ ^[0-9]+$ ]] && (( HOST_MACOS_MAJOR >= 26 )); then
  if [[ -z "${MACOS_SDK_VERSION}" ]]; then
    echo "Error: host macOS ${HOST_MACOS_VERSION} requires non-empty MACOS_SDK_VERSION from 'xcrun --sdk macosx --show-sdk-version'." >&2
    exit 1
  fi
  if ! command -v vtool >/dev/null 2>&1; then
    echo "Error: host macOS ${HOST_MACOS_VERSION} requires 'vtool' to normalize and verify LC_BUILD_VERSION.sdk." >&2
    exit 1
  fi
fi

# Stage gitignored MumboUIReferenceCapture.app bundle mirroring scripts/package-macos-dmg.sh.
STAGED_APP_NAME="MumboUIReferenceCapture"
STAGED_APP="${BIN_DIR}/${STAGED_APP_NAME}.app"
STAGED_APP_BIN="${STAGED_APP}/Contents/MacOS/MumboApp"

rm -rf "${STAGED_APP}"
mkdir -p \
  "${STAGED_APP}/Contents/MacOS" \
  "${STAGED_APP}/Contents/Frameworks" \
  "${STAGED_APP}/Contents/Resources"

cp "${APP_BIN}" "${STAGED_APP_BIN}"
chmod +x "${STAGED_APP_BIN}"

shopt -s nullglob
for fw in "${BIN_DIR}"/*.framework; do
  if [[ -d "${fw}" ]]; then
    ditto "${fw}" "${STAGED_APP}/Contents/Frameworks/$(basename "${fw}")"
  fi
done
for bundle in "${BIN_DIR}"/*.bundle; do
  if [[ -d "${bundle}" ]]; then
    bundle_name="$(basename "${bundle}")"
    ditto "${bundle}" "${STAGED_APP}/Contents/Resources/${bundle_name}"
    chmod -R u+w "${STAGED_APP}/Contents/Resources/${bundle_name}"
  fi
done
shopt -u nullglob

if ! otool -l "${STAGED_APP_BIN}" \
  | awk '/cmd LC_RPATH/{f=1; next} f && $1=="path"{print $2; f=0}' \
  | grep -Fxq '@executable_path/../Frameworks'; then
  install_name_tool -add_rpath '@executable_path/../Frameworks' "${STAGED_APP_BIN}"
fi

# SwiftPM's swiftbuild backend links via clang --sysroot (not -isysroot), which can stamp
# LC_BUILD_VERSION.sdk equal to minos (e.g. 14.0) instead of the active macOS SDK (e.g. 27.3).
# On macOS 26+, Liquid Glass and native window chrome are gated on LC_BUILD_VERSION.sdk >= 26.0.
if command -v vtool >/dev/null 2>&1 && [[ -n "${MACOS_SDK_VERSION}" ]]; then
  build_info="$(vtool -show-build "${STAGED_APP_BIN}" 2>/dev/null || true)"
  current_minos="$(awk '/^[[:space:]]*minos[[:space:]]+/ { print $2; exit }' <<<"${build_info}")"
  current_sdk="$(awk '/^[[:space:]]*sdk[[:space:]]+/ { print $2; exit }' <<<"${build_info}")"
  if [[ -n "${current_sdk}" ]] && version_lt "${current_sdk}" "${MACOS_SDK_VERSION}"; then
    target_minos="${current_minos:-14.0}"
    vtool -set-build-version macos "${target_minos}" "${MACOS_SDK_VERSION}" \
      -replace \
      -output "${STAGED_APP_BIN}" \
      "${STAGED_APP_BIN}"
    echo "Normalized LC_BUILD_VERSION sdk ${current_sdk} -> ${MACOS_SDK_VERSION} (minos ${target_minos})" >&2
  fi
fi

SDK_PLIST_ENTRIES=""
if [[ -n "${MACOS_SDK_VERSION}" ]]; then
  SDK_PLIST_ENTRIES+="  <key>DTPlatformName</key>"$'\n'
  SDK_PLIST_ENTRIES+="  <string>macosx</string>"$'\n'
  SDK_PLIST_ENTRIES+="  <key>DTPlatformVersion</key>"$'\n'
  SDK_PLIST_ENTRIES+="  <string>${MACOS_SDK_VERSION}</string>"$'\n'
  SDK_PLIST_ENTRIES+="  <key>DTSDKName</key>"$'\n'
  SDK_PLIST_ENTRIES+="  <string>macosx${MACOS_SDK_VERSION}</string>"$'\n'
fi
if [[ -n "${MACOS_SDK_BUILD}" ]]; then
  SDK_PLIST_ENTRIES+="  <key>DTSDKBuild</key>"$'\n'
  SDK_PLIST_ENTRIES+="  <string>${MACOS_SDK_BUILD}</string>"$'\n'
fi

cat > "${STAGED_APP}/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleExecutable</key>
  <string>MumboApp</string>
  <key>CFBundleIdentifier</key>
  <string>com.mumbo.apple.ui-reference</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>${STAGED_APP_NAME}</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>0.0.0-ui-reference</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
${SDK_PLIST_ENTRIES}  <key>NSHighResolutionCapable</key>
  <true/>
</dict>
</plist>
PLIST

# Re-sign inside-out after vtool patches Mach-O load commands (required on arm64).
sign_app_inside_out "${STAGED_APP}" "${STAGED_APP_BIN}"

# Fail-closed preflight verification & capture provenance.
LINKED_SDK=""
if command -v vtool >/dev/null 2>&1; then
  final_build_info="$(vtool -show-build "${STAGED_APP_BIN}" 2>/dev/null || true)"
  LINKED_SDK="$(awk '/^[[:space:]]*sdk[[:space:]]+/ { print $2; exit }' <<<"${final_build_info}")"
fi

if [[ "${HOST_MACOS_MAJOR}" =~ ^[0-9]+$ ]] && (( HOST_MACOS_MAJOR >= 26 )); then
  LINKED_SDK_MAJOR="$(version_major "${LINKED_SDK}")"
  if [[ ! "${LINKED_SDK_MAJOR}" =~ ^[0-9]+$ ]] || (( LINKED_SDK_MAJOR < 26 )); then
    echo "Error: staged binary linked LC_BUILD_VERSION.sdk '${LINKED_SDK:-unknown}' must have major version >= 26 on host macOS ${HOST_MACOS_VERSION}." >&2
    exit 1
  fi
  verify_info_plist_sdk "${STAGED_APP}/Contents/Info.plist" "macosx${MACOS_SDK_VERSION}"
fi

echo "Capture provenance: host_macos=${HOST_MACOS_VERSION:-unknown} linked_sdk=${LINKED_SDK:-unknown} sdk_build=${MACOS_SDK_BUILD:-unknown} bundle_path=${STAGED_APP}" >&2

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

run_capture_with_watchdog() {
  local timeout_sec="$1"
  local out_file="$2"
  shift 2
  python3 - "${timeout_sec}" "${out_file}" "$@" <<'PY'
import json, os, signal, subprocess, sys, tempfile

timeout_sec = float(sys.argv[1])
out_file = sys.argv[2]
cmd = sys.argv[3:]

env = os.environ.copy()
env["MUMBO_UI_REFERENCE_CAPTURE"] = "1"
env["MUMBO_APPLE_MCP_DISABLED"] = "1"

def remove_output() -> None:
    try:
        if os.path.exists(out_file):
            os.remove(out_file)
    except OSError:
        pass

def terminate_process_group(proc: subprocess.Popen[bytes]) -> None:
    try:
        os.killpg(proc.pid, signal.SIGTERM)
    except ProcessLookupError:
        return
    except OSError:
        try:
            proc.terminate()
        except OSError:
            pass
    try:
        proc.wait(timeout=2.0)
        return
    except subprocess.TimeoutExpired:
        pass
    try:
        os.killpg(proc.pid, signal.SIGKILL)
    except ProcessLookupError:
        return
    except OSError:
        try:
            proc.kill()
        except OSError:
            pass
    try:
        proc.wait(timeout=2.0)
    except subprocess.TimeoutExpired:
        pass

with tempfile.NamedTemporaryFile(prefix="mumbo-ui-ref-stdout-", delete=False) as stdout_tmp:
    stdout_path = stdout_tmp.name

try:
    with open(stdout_path, "wb") as stdout_fh:
        proc = subprocess.Popen(
            cmd,
            stdout=stdout_fh,
            stderr=None,
            env=env,
            start_new_session=True,
        )
        try:
            returncode = proc.wait(timeout=timeout_sec)
        except subprocess.TimeoutExpired:
            terminate_process_group(proc)
            remove_output()
            print(
                f"Error: capture watchdog timed out after {timeout_sec:g}s and terminated process group (pid={proc.pid}).",
                file=sys.stderr,
            )
            sys.exit(124)

    with open(stdout_path, "r", encoding="utf-8", errors="replace") as f:
        stdout_text = f.read()

    if stdout_text:
        sys.stdout.write(stdout_text)
        sys.stdout.flush()

    if returncode != 0:
        remove_output()
        sys.exit(returncode)

    provenance = None
    for raw_line in reversed(stdout_text.splitlines()):
        line = raw_line.strip()
        if not line.startswith("{"):
            continue
        try:
            candidate = json.loads(line)
        except json.JSONDecodeError:
            continue
        if isinstance(candidate, dict):
            provenance = candidate
            break

    if provenance is None:
        remove_output()
        print("Error: capture stdout missing valid JSON provenance line (fail-closed).", file=sys.stderr)
        sys.exit(1)

    app_is_active = provenance.get("appIsActive")
    window_is_key = provenance.get("windowIsKey")
    window_number = provenance.get("windowNumber")

    if type(app_is_active) is not bool or app_is_active is not True:
        remove_output()
        print(
            f"Error: capture provenance assertion failed: appIsActive must be true (found {app_is_active!r}).",
            file=sys.stderr,
        )
        sys.exit(1)

    if type(window_is_key) is not bool or window_is_key is not True:
        remove_output()
        print(
            f"Error: capture provenance assertion failed: windowIsKey must be true (found {window_is_key!r}).",
            file=sys.stderr,
        )
        sys.exit(1)

    if type(window_number) is not int or window_number <= 0:
        remove_output()
        print(
            f"Error: capture provenance assertion failed: windowNumber must be > 0 (found {window_number!r}).",
            file=sys.stderr,
        )
        sys.exit(1)
finally:
    try:
        os.remove(stdout_path)
    except OSError:
        pass
PY
}

for scenario_id in "${SCENARIOS[@]}"; do
  for scheme_id in "${SCHEMES[@]}"; do
    out_file="${OUT_DIR}/${scenario_id}-${scheme_id}.png"
    rm -f "${out_file}"
    echo "Capturing ${scenario_id} (${scheme_id}, backdrop=${BACKDROP}, timeout=${TIMEOUT_SECONDS}s) -> ${out_file}" >&2
    run_capture_with_watchdog \
      "${TIMEOUT_SECONDS}" \
      "${out_file}" \
      "${STAGED_APP_BIN}" \
      -ApplePersistenceIgnoreState YES \
      --ui-reference-scenario "${scenario_id}" \
      --ui-reference-scheme "${scheme_id}" \
      --ui-reference-out "${out_file}" \
      --ui-reference-backdrop "${BACKDROP}"
    validate_png "${out_file}"
  done
done
