#!/usr/bin/env bash
set -euo pipefail

# Mumbo macOS universal Hardened Runtime .app / notarized .dmg packager.
#
# Key guarantees:
# - Inside-out per-Mach-O signing (explicitly avoids `codesign --deep`).
# - Supports `--dry-run` preflight on Linux or macOS with zero secrets.
# - Secret-gated signing & notarization (never commits certs, keys, or Team IDs).
# - Reusable in `--mode app-only --ad-hoc` for unsigned preview builds.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
APPLE_DIR="${REPO_ROOT}/clients/apple"

MODE="release"
DRY_RUN=0
UNIVERSAL=1
UNIVERSAL_SET=0
AD_HOC=0
REQUIRE_SIGNING=0
NOTARIZE=0
VERSION="0.1.0"
BUILD_NUMBER="1"
BUNDLE_ID="io.github.mumboorg.mumbo"
APP_NAME="Mumbo"
EXECUTABLE_NAME="MumboApp"
BIN_DIR=""
OUTPUT_DIR="${REPO_ROOT}/dist"
SIGN_IDENTITY="${APPLE_SIGNING_IDENTITY:-}"

TMP_DIR=""
TEMP_KEYCHAIN=""

usage() {
  cat <<'EOF'
Usage: scripts/package-macos-dmg.sh [options]

Builds/packages Mumbo.app for macOS with inside-out per-Mach-O codesign
(never using `codesign --deep`), Hardened Runtime, optional notarized DMG,
and SHA256SUMS generation.

Options:
  --mode <release|app-only>   Packaging mode (default: release)
  --dry-run                   Validate config, inspect secret readiness, and print plan without executing
  --universal                 Build/verify universal arm64 + x86_64 binary (default in release mode)
  --single-arch               Package single-arch binary (default in app-only mode)
  --bin-dir <path>            Use pre-built SwiftPM release bin directory instead of running swift build
  --output-dir <path>         Output directory for .app, .dmg, and checksums (default: ./dist)
  --version <semver>          CFBundleShortVersionString / DMG version (default: 0.1.0)
  --build-number <int>        CFBundleVersion (default: 1)
  --bundle-id <id>            CFBundleIdentifier (default: io.github.mumboorg.mumbo)
  --sign-identity <id>        Developer ID Application identity (default: $APPLE_SIGNING_IDENTITY)
  --ad-hoc                    Use ad-hoc signing (`-`) without Hardened Runtime or notarization
  --require-signing           Fail if Developer ID signing credentials are missing
  --notarize                  Submit DMG to Apple notarytool and staple ticket
  -h, --help                  Show this help message

Environment variables (release signing & notarization; never commit values):
  APPLE_DEVELOPER_ID_CERT_P12_BASE64  Base64-encoded Developer ID Application .p12 certificate
  APPLE_DEVELOPER_ID_CERT_PASSWORD    Password for the .p12 certificate
  APPLE_SIGNING_IDENTITY              Signing identity (e.g. "Developer ID Application: Org (TEAMID)")
  APPLE_NOTARY_KEY_BASE64             Base64-encoded App Store Connect API .p8 key
  APPLE_NOTARY_KEY_ID                 App Store Connect API Key ID
  APPLE_NOTARY_ISSUER_ID              App Store Connect Issuer ID
EOF
}

log() {
  printf '[package-macos-dmg] %s\n' "$*"
}

die() {
  printf '[package-macos-dmg] ERROR: %s\n' "$*" >&2
  exit 1
}

cleanup() {
  if [[ -n "${TEMP_KEYCHAIN}" && -f "${TEMP_KEYCHAIN}" ]]; then
    security delete-keychain "${TEMP_KEYCHAIN}" >/dev/null 2>&1 || true
  fi
  if [[ -n "${TMP_DIR}" && -d "${TMP_DIR}" ]]; then
    rm -rf "${TMP_DIR}"
  fi
}
trap cleanup EXIT

while [[ $# -gt 0 ]]; do
  case "$1" in
    --mode)
      [[ $# -ge 2 ]] || die "--mode requires a value"
      MODE="$2"
      shift 2
      ;;
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    --universal)
      UNIVERSAL=1
      UNIVERSAL_SET=1
      shift
      ;;
    --single-arch)
      UNIVERSAL=0
      UNIVERSAL_SET=1
      shift
      ;;
    --bin-dir)
      [[ $# -ge 2 ]] || die "--bin-dir requires a value"
      BIN_DIR="$2"
      shift 2
      ;;
    --output-dir)
      [[ $# -ge 2 ]] || die "--output-dir requires a value"
      OUTPUT_DIR="$2"
      shift 2
      ;;
    --version)
      [[ $# -ge 2 ]] || die "--version requires a value"
      VERSION="$2"
      shift 2
      ;;
    --build-number)
      [[ $# -ge 2 ]] || die "--build-number requires a value"
      BUILD_NUMBER="$2"
      shift 2
      ;;
    --bundle-id)
      [[ $# -ge 2 ]] || die "--bundle-id requires a value"
      BUNDLE_ID="$2"
      shift 2
      ;;
    --sign-identity)
      [[ $# -ge 2 ]] || die "--sign-identity requires a value"
      SIGN_IDENTITY="$2"
      shift 2
      ;;
    --ad-hoc)
      AD_HOC=1
      shift
      ;;
    --require-signing)
      REQUIRE_SIGNING=1
      shift
      ;;
    --notarize)
      NOTARIZE=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      die "Unknown option: $1"
      ;;
  esac
done

case "${MODE}" in
  release|app-only) ;;
  *) die "Invalid --mode '${MODE}'; expected 'release' or 'app-only'" ;;
esac

if [[ "${MODE}" == "app-only" && "${UNIVERSAL_SET}" -eq 0 ]]; then
  UNIVERSAL=0
fi

# Inspect secret readiness without ever printing secret values.
SIGNING_SECRETS_READY=0
if [[ -n "${SIGN_IDENTITY}" ]]; then
  if [[ -n "${APPLE_DEVELOPER_ID_CERT_P12_BASE64:-}" && -n "${APPLE_DEVELOPER_ID_CERT_PASSWORD:-}" ]]; then
    SIGNING_SECRETS_READY=1
  elif [[ "${DRY_RUN}" -eq 0 && "$(uname -s)" == "Darwin" ]] && security find-identity -v -p codesigning 2>/dev/null | grep -Fq "${SIGN_IDENTITY}"; then
    # Local keychain already has the requested Developer ID identity.
    SIGNING_SECRETS_READY=1
  fi
fi

NOTARY_SECRETS_READY=0
if [[ -n "${APPLE_NOTARY_KEY_BASE64:-}" && -n "${APPLE_NOTARY_KEY_ID:-}" && -n "${APPLE_NOTARY_ISSUER_ID:-}" ]]; then
  NOTARY_SECRETS_READY=1
fi

ARCH_LABEL="universal"
if [[ "${UNIVERSAL}" -eq 0 ]]; then
  ARCH_LABEL="$(uname -m)"
fi

APP_PATH="${OUTPUT_DIR}/${APP_NAME}.app"
DMG_NAME="${APP_NAME}-${VERSION}-macos-${ARCH_LABEL}.dmg"
DMG_PATH="${OUTPUT_DIR}/${DMG_NAME}"
CHECKSUM_FILE="${OUTPUT_DIR}/SHA256SUMS.macos"

if [[ "${DRY_RUN}" -eq 1 ]]; then
  log "=== DRY-RUN PREFLIGHT ==="
  log "Host OS:                $(uname -s) ($(uname -m))"
  log "Mode:                   ${MODE}"
  log "Universal (arm64+x64):  ${UNIVERSAL}"
  log "Bundle ID:              ${BUNDLE_ID}"
  log "Version / Build:        ${VERSION} (${BUILD_NUMBER})"
  log "Output App:             ${APP_PATH}"
  if [[ "${MODE}" == "release" ]]; then
    log "Output DMG:             ${DMG_PATH}"
    log "Checksums:              ${CHECKSUM_FILE}"
  fi
  log "Ad-hoc signing:         ${AD_HOC}"
  log "Developer ID ready:     ${SIGNING_SECRETS_READY}"
  log "Notary API key ready:   ${NOTARY_SECRETS_READY}"

  if [[ "${AD_HOC}" -eq 0 && "${SIGNING_SECRETS_READY}" -eq 0 ]]; then
    log "Notice: Developer ID signing secrets are absent; signing and notarization would be skipped unless configured."
  fi

  log "Planned execution sequence (inside-out per-Mach-O codesign; --deep is PROHIBITED):"
  if [[ -z "${BIN_DIR}" ]]; then
    if [[ "${UNIVERSAL}" -eq 1 ]]; then
      log "  1. swift build -c release --arch arm64 --arch x86_64 --product ${EXECUTABLE_NAME}"
    else
      log "  1. swift build -c release --product ${EXECUTABLE_NAME}"
    fi
  else
    log "  1. Reuse pre-built SwiftPM bin dir: ${BIN_DIR}"
  fi
  log "  2. Assemble ${APP_PATH} (Contents/MacOS, Contents/Frameworks, Contents/Resources, Info.plist, LC_RPATH)"
  if [[ "${UNIVERSAL}" -eq 1 ]]; then
    log "  3. Verify universal slices via: lipo -archs ${APP_PATH}/Contents/MacOS/${EXECUTABLE_NAME} (arm64 + x86_64)"
  fi
  log "  4. Inside-out per-Mach-O codesign (NO --deep):"
  log "     a. Sign every nested Mach-O (*.dylib, *.so, framework binaries, helpers) deepest-path-first"
  log "     b. Sign each nested .framework bundle and Info.plist-backed .bundle individually"
  log "     c. Sign ${APP_PATH}/Contents/MacOS/${EXECUTABLE_NAME} with Hardened Runtime entitlements"
  log "     d. Sign top-level ${APP_PATH} with Hardened Runtime entitlements"
  log "     e. Verify with: codesign --verify --strict --verbose=2 ${APP_PATH}"
  if [[ "${MODE}" == "release" ]]; then
    log "  5. Package DMG via: hdiutil create -volname ${APP_NAME} -srcfolder <stage> -ov -format UDZO ${DMG_PATH}"
    log "  6. Sign DMG via: codesign --force --sign <identity> --timestamp ${DMG_PATH}"
    log "  7. Notarize via: xcrun notarytool submit ${DMG_PATH} --key <ephemeral.p8> --key-id <id> --issuer <issuer> --wait"
    log "  8. Staple & verify via: xcrun stapler staple ${DMG_PATH} && xcrun stapler validate ${DMG_PATH} && spctl --assess --type open --context context:primary-signature --verbose=2 ${DMG_PATH}"
    log "  9. Generate SHA-256 checksums: ${CHECKSUM_FILE}"
  fi

  if [[ "${REQUIRE_SIGNING}" -eq 1 && "${AD_HOC}" -eq 0 && "${SIGNING_SECRETS_READY}" -eq 0 ]]; then
    die "--require-signing was set but Developer ID signing credentials are missing."
  fi
  if [[ "${NOTARIZE}" -eq 1 && "${NOTARY_SECRETS_READY}" -eq 0 ]]; then
    die "--notarize was set but Apple notarytool API key credentials are missing."
  fi

  log "Dry-run preflight passed."
  exit 0
fi

# Non-dry-run execution requires macOS.
if [[ "$(uname -s)" != "Darwin" ]]; then
  die "Non-dry-run macOS packaging must run on macOS (Darwin); current host is $(uname -s). Use --dry-run on Linux."
fi

for cmd in ditto otool install_name_tool codesign file; do
  command -v "${cmd}" >/dev/null 2>&1 || die "Required macOS tool not found: ${cmd}"
done

if [[ "${AD_HOC}" -eq 0 && "${SIGNING_SECRETS_READY}" -eq 0 ]]; then
  if [[ "${REQUIRE_SIGNING}" -eq 1 ]]; then
    die "--require-signing was set but Developer ID signing credentials are not configured."
  fi
  log "Signing secrets not configured; falling back to ad-hoc signing and skipping notarization."
  AD_HOC=1
  NOTARIZE=0
fi

if [[ "${NOTARIZE}" -eq 1 && "${NOTARY_SECRETS_READY}" -eq 0 ]]; then
  if [[ "${REQUIRE_SIGNING}" -eq 1 ]]; then
    die "--notarize was set but Apple notarytool API key credentials are not configured."
  fi
  log "Notarytool secrets not configured; skipping notarization."
  NOTARIZE=0
fi

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mumbo-macos-pkg.XXXXXX")"
ENTITLEMENTS_PATH="${TMP_DIR}/Mumbo.entitlements"

cat > "${ENTITLEMENTS_PATH}" <<'ENTITLEMENTS'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>com.apple.security.device.audio-input</key>
  <true/>
  <key>com.apple.security.network.client</key>
  <true/>
</dict>
</plist>
ENTITLEMENTS

setup_ci_keychain() {
  if [[ "${AD_HOC}" -eq 1 ]]; then
    return 0
  fi
  if [[ -z "${APPLE_DEVELOPER_ID_CERT_P12_BASE64:-}" ]]; then
    log "Using existing Developer ID identity from local keychain."
    return 0
  fi

  local p12_path="${TMP_DIR}/developer_id.p12"
  local keychain_pass
  keychain_pass="$(openssl rand -hex 24)"
  TEMP_KEYCHAIN="${TMP_DIR}/mumbo-signing.keychain-db"

  printf '%s' "${APPLE_DEVELOPER_ID_CERT_P12_BASE64}" | base64 --decode > "${p12_path}"
  chmod 600 "${p12_path}"

  security create-keychain -p "${keychain_pass}" "${TEMP_KEYCHAIN}"
  security set-keychain-settings -lut 21600 "${TEMP_KEYCHAIN}"
  security unlock-keychain -p "${keychain_pass}" "${TEMP_KEYCHAIN}"
  security import "${p12_path}" \
    -P "${APPLE_DEVELOPER_ID_CERT_PASSWORD}" \
    -A -t cert -f pkcs12 \
    -k "${TEMP_KEYCHAIN}"
  security set-key-partition-list \
    -S apple-tool:,apple:,codesign: \
    -s -k "${keychain_pass}" \
    "${TEMP_KEYCHAIN}" >/dev/null

  # Prepend temporary keychain to user search list without dropping existing keychains.
  local existing_keychains=()
  while IFS= read -r kc; do
    kc="${kc#"${kc%%[![:space:]]*}"}"
    kc="${kc%\"}"
    kc="${kc#\"}"
    [[ -n "${kc}" ]] && existing_keychains+=("${kc}")
  done < <(security list-keychains -d user)
  security list-keychains -d user -s "${TEMP_KEYCHAIN}" "${existing_keychains[@]}"

  rm -f "${p12_path}"
  log "Imported Developer ID certificate into ephemeral keychain."
}

is_macho() {
  local target="$1"
  [[ -f "${target}" && ! -L "${target}" ]] || return 1
  file -b "${target}" 2>/dev/null | grep -q "Mach-O"
}

sign_item() {
  local target="$1"
  local with_entitlements="${2:-0}"

  local args=(--force)
  if [[ "${AD_HOC}" -eq 1 ]]; then
    args+=(--sign -)
  else
    args+=(--sign "${SIGN_IDENTITY}" --options runtime --timestamp)
    if [[ -n "${TEMP_KEYCHAIN}" ]]; then
      args+=(--keychain "${TEMP_KEYCHAIN}")
    fi
    if [[ "${with_entitlements}" -eq 1 ]]; then
      args+=(--entitlements "${ENTITLEMENTS_PATH}")
    fi
  fi

  codesign "${args[@]}" "${target}"
}

sign_app_inside_out() {
  local app_dir="$1"
  log "Signing ${app_dir} inside-out per-Mach-O (without --deep)..."

  # 1. Sign all nested Mach-O binaries inside Contents/Frameworks, Contents/PlugIns,
  #    Contents/Helpers, and Contents/Resources deepest-path-first.
  local macho_list="${TMP_DIR}/macho_files.txt"
  : > "${macho_list}"

  local search_roots=(
    "${app_dir}/Contents/Frameworks"
    "${app_dir}/Contents/PlugIns"
    "${app_dir}/Contents/Helpers"
    "${app_dir}/Contents/Resources"
  )
  for root in "${search_roots[@]}"; do
    [[ -d "${root}" ]] || continue
    while IFS= read -r -d '' candidate; do
      if is_macho "${candidate}"; then
        printf '%d\t%s\n' "${#candidate}" "${candidate}" >> "${macho_list}"
      fi
    done < <(find "${root}" -type f -print0)
  done

  if [[ -s "${macho_list}" ]]; then
    while IFS=$'\t' read -r _len macho_path; do
      log "  codesign Mach-O: ${macho_path#"${app_dir}/"}"
      sign_item "${macho_path}" 0
    done < <(sort -rn "${macho_list}")
  fi

  # 2. Sign each nested .framework bundle individually (inner Mach-Os already signed).
  shopt -s nullglob
  for fw in "${app_dir}/Contents/Frameworks/"*.framework; do
    if [[ -d "${fw}" ]]; then
      log "  codesign framework bundle: ${fw#"${app_dir}/"}"
      sign_item "${fw}" 0
    fi
  done

  # 3. Sign Info.plist-backed .bundle directories (skip flat SwiftPM resource bundles).
  for bundle in "${app_dir}/Contents/Resources/"*.bundle; do
    if [[ -d "${bundle}" ]]; then
      if [[ -f "${bundle}/Contents/Info.plist" ]]; then
        log "  codesign resource bundle: ${bundle#"${app_dir}/"}"
        sign_item "${bundle}" 0
      else
        log "  skipping flat resource bundle (no Contents/Info.plist): ${bundle#"${app_dir}/"}"
      fi
    fi
  done
  shopt -u nullglob

  # 4. Sign main executable with Hardened Runtime entitlements.
  log "  codesign executable: Contents/MacOS/${EXECUTABLE_NAME}"
  sign_item "${app_dir}/Contents/MacOS/${EXECUTABLE_NAME}" 1

  # 5. Sign top-level .app bundle with Hardened Runtime entitlements.
  log "  codesign app bundle: ${app_dir}"
  sign_item "${app_dir}" 1

  # 6. Verify signatures strictly without --deep.
  shopt -s nullglob
  for fw in "${app_dir}/Contents/Frameworks/"*.framework; do
    if [[ -d "${fw}" ]]; then
      codesign --verify --strict --verbose=2 "${fw}"
    fi
  done
  shopt -u nullglob
  codesign --verify --strict --verbose=2 "${app_dir}"
  log "Inside-out codesign verification passed."
}

# Step 1: Build SwiftPM executable if --bin-dir was not provided.
if [[ -z "${BIN_DIR}" ]]; then
  if [[ "${UNIVERSAL}" -eq 1 ]]; then
    log "Building universal (arm64 + x86_64) ${EXECUTABLE_NAME}..."
    (cd "${APPLE_DIR}" && swift build -c release --arch arm64 --arch x86_64 --product "${EXECUTABLE_NAME}")
    BIN_DIR="$(cd "${APPLE_DIR}" && swift build -c release --arch arm64 --arch x86_64 --show-bin-path)"
  else
    log "Building single-arch ${EXECUTABLE_NAME}..."
    (cd "${APPLE_DIR}" && swift build -c release --product "${EXECUTABLE_NAME}")
    BIN_DIR="$(cd "${APPLE_DIR}" && swift build -c release --show-bin-path)"
  fi
fi

[[ -x "${BIN_DIR}/${EXECUTABLE_NAME}" ]] || die "Expected executable not found: ${BIN_DIR}/${EXECUTABLE_NAME}"

# Step 2: Assemble Mumbo.app bundle.
mkdir -p "${OUTPUT_DIR}"
rm -rf "${APP_PATH}"
mkdir -p \
  "${APP_PATH}/Contents/MacOS" \
  "${APP_PATH}/Contents/Frameworks" \
  "${APP_PATH}/Contents/Resources"

cp "${BIN_DIR}/${EXECUTABLE_NAME}" "${APP_PATH}/Contents/MacOS/${EXECUTABLE_NAME}"
chmod +x "${APP_PATH}/Contents/MacOS/${EXECUTABLE_NAME}"

shopt -s nullglob
for fw in "${BIN_DIR}"/*.framework; do
  if [[ -d "${fw}" ]]; then
    ditto "${fw}" "${APP_PATH}/Contents/Frameworks/$(basename "${fw}")"
  fi
done
for bundle in "${BIN_DIR}"/*.bundle; do
  if [[ -d "${bundle}" ]]; then
    bundle_name="$(basename "${bundle}")"
    ditto "${bundle}" "${APP_PATH}/Contents/Resources/${bundle_name}"
    chmod -R u+w "${APP_PATH}/Contents/Resources/${bundle_name}"
  fi
done
shopt -u nullglob

if ! otool -l "${APP_PATH}/Contents/MacOS/${EXECUTABLE_NAME}" \
  | awk '/cmd LC_RPATH/{f=1; next} f && $1=="path"{print $2; f=0}' \
  | grep -Fxq '@executable_path/../Frameworks'; then
  install_name_tool -add_rpath '@executable_path/../Frameworks' "${APP_PATH}/Contents/MacOS/${EXECUTABLE_NAME}"
fi

# SwiftPM's swiftbuild backend links via clang --sysroot (not -isysroot), which can stamp
# LC_BUILD_VERSION sdk equal to minos (e.g. 14.0) instead of the active macOS SDK (e.g. 27.3).
# On macOS 26+, Liquid Glass is gated on LC_BUILD_VERSION.sdk >= 26.0, so normalize sdk when lower.
MACOS_SDK_VERSION="$(xcrun --sdk macosx --show-sdk-version 2>/dev/null || true)"
MACOS_SDK_BUILD="$(xcrun --sdk macosx --show-sdk-build-version 2>/dev/null || true)"
if command -v vtool >/dev/null 2>&1 && [[ -n "${MACOS_SDK_VERSION}" ]]; then
  build_info="$(vtool -show-build "${APP_PATH}/Contents/MacOS/${EXECUTABLE_NAME}" 2>/dev/null || true)"
  current_minos="$(awk '/^[[:space:]]*minos[[:space:]]+/ { print $2; exit }' <<<"${build_info}")"
  current_sdk="$(awk '/^[[:space:]]*sdk[[:space:]]+/ { print $2; exit }' <<<"${build_info}")"
  if [[ -n "${current_sdk}" ]] && awk -v a="${current_sdk}" -v b="${MACOS_SDK_VERSION}" '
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
    }'; then
    target_minos="${current_minos:-14.0}"
    vtool -set-build-version macos "${target_minos}" "${MACOS_SDK_VERSION}" \
      -replace \
      -output "${APP_PATH}/Contents/MacOS/${EXECUTABLE_NAME}" \
      "${APP_PATH}/Contents/MacOS/${EXECUTABLE_NAME}"
    log "Normalized LC_BUILD_VERSION sdk ${current_sdk} -> ${MACOS_SDK_VERSION} (minos ${target_minos})"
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

cat > "${APP_PATH}/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleDisplayName</key>
  <string>${APP_NAME}</string>
  <key>CFBundleExecutable</key>
  <string>${EXECUTABLE_NAME}</string>
  <key>CFBundleIdentifier</key>
  <string>${BUNDLE_ID}</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>${APP_NAME}</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>${VERSION}</string>
  <key>CFBundleVersion</key>
  <string>${BUILD_NUMBER}</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
${SDK_PLIST_ENTRIES}  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSMicrophoneUsageDescription</key>
  <string>Mumbo requires microphone access for real-time voice communication.</string>
</dict>
</plist>
PLIST

# Step 3: Verify universal slices if requested.
if [[ "${UNIVERSAL}" -eq 1 ]]; then
  archs="$(lipo -archs "${APP_PATH}/Contents/MacOS/${EXECUTABLE_NAME}")"
  log "Executable architectures: ${archs}"
  grep -qw "arm64" <<<"${archs}" || die "Missing arm64 slice in ${APP_PATH}/Contents/MacOS/${EXECUTABLE_NAME}"
  grep -qw "x86_64" <<<"${archs}" || die "Missing x86_64 slice in ${APP_PATH}/Contents/MacOS/${EXECUTABLE_NAME}"
fi

# Step 4: Setup keychain (if CI Developer ID) and sign inside-out.
setup_ci_keychain
sign_app_inside_out "${APP_PATH}"

if [[ "${MODE}" == "app-only" ]]; then
  log "App-only packaging complete: ${APP_PATH}"
  exit 0
fi

# Step 5: Package compressed DMG.
DMG_STAGE="${TMP_DIR}/dmg-stage"
mkdir -p "${DMG_STAGE}"
ditto "${APP_PATH}" "${DMG_STAGE}/${APP_NAME}.app"
ln -s /Applications "${DMG_STAGE}/Applications"

rm -f "${DMG_PATH}"
hdiutil create \
  -volname "${APP_NAME}" \
  -srcfolder "${DMG_STAGE}" \
  -ov \
  -format UDZO \
  "${DMG_PATH}"

# Step 6: Sign DMG when using Developer ID.
if [[ "${AD_HOC}" -eq 0 ]]; then
  log "Signing DMG: ${DMG_PATH}"
  sign_item "${DMG_PATH}" 0
  codesign --verify --strict --verbose=2 "${DMG_PATH}"
fi

# Step 7 & 8: Notarize and staple DMG when requested and credentials are present.
if [[ "${NOTARIZE}" -eq 1 ]]; then
  notary_key_path="${TMP_DIR}/AuthKey_${APPLE_NOTARY_KEY_ID}.p8"
  printf '%s' "${APPLE_NOTARY_KEY_BASE64}" | base64 --decode > "${notary_key_path}"
  chmod 600 "${notary_key_path}"

  log "Submitting ${DMG_NAME} to Apple notarytool..."
  xcrun notarytool submit "${DMG_PATH}" \
    --key "${notary_key_path}" \
    --key-id "${APPLE_NOTARY_KEY_ID}" \
    --issuer "${APPLE_NOTARY_ISSUER_ID}" \
    --wait

  rm -f "${notary_key_path}"

  log "Stapling notarization ticket to ${DMG_NAME}..."
  xcrun stapler staple "${DMG_PATH}"
  xcrun stapler validate "${DMG_PATH}"

  log "Assessing Gatekeeper policy on ${DMG_NAME}..."
  spctl --assess --type open --context context:primary-signature --verbose=2 "${DMG_PATH}"
fi

# Step 9: Generate SHA-256 checksums.
(
  cd "${OUTPUT_DIR}"
  shasum -a 256 "${DMG_NAME}" > "$(basename "${CHECKSUM_FILE}")"
)
log "Generated checksums: ${CHECKSUM_FILE}"
cat "${CHECKSUM_FILE}"
log "Release packaging complete: ${DMG_PATH}"
