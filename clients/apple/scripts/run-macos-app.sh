#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APPLE_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
APP_DIR="${APPLE_DIR}/.build/Mumbo.app"
CONTENTS_DIR="${APP_DIR}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"
RESOURCES_DIR="${CONTENTS_DIR}/Resources"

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

BIN_PATH="$(swift build --show-bin-path)/MumboApp"
if [[ ! -x "${BIN_PATH}" ]]; then
  echo "Expected MumboApp binary at ${BIN_PATH}" >&2
  exit 1
fi

rm -rf "${APP_DIR}"
mkdir -p "${MACOS_DIR}" "${RESOURCES_DIR}"

cp "${BIN_PATH}" "${MACOS_DIR}/MumboApp"
chmod +x "${MACOS_DIR}/MumboApp"

# Copy SwiftPM resource bundles (e.g. MumboApple_MumboUI.bundle) into Contents/Resources.
BIN_DIR="$(dirname "${BIN_PATH}")"
for bundle in "${BIN_DIR}"/*.bundle; do
  if [[ -d "${bundle}" ]]; then
    cp -R "${bundle}" "${RESOURCES_DIR}/"
  fi
done

cat > "${CONTENTS_DIR}/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleDisplayName</key>
  <string>Mumbo</string>
  <key>CFBundleExecutable</key>
  <string>MumboApp</string>
  <key>CFBundleIdentifier</key>
  <string>com.hotxiang.mumbo</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>Mumbo</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>0.1.0</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSMicrophoneUsageDescription</key>
  <string>Mumbo needs microphone access so you can speak in voice channels.</string>
</dict>
</plist>
EOF

codesign --force --deep --sign - "${APP_DIR}"
echo "Packaged and signed ${APP_DIR}"

if [[ "${NO_OPEN}" -eq 0 ]]; then
  if [[ "${NEW_INSTANCE}" -eq 1 ]]; then
    open -n "${APP_DIR}"
  else
    open "${APP_DIR}"
  fi
fi
