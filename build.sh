#!/bin/bash
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_NAME="ChromiumGPUFix"
VERSION="${VERSION:-1.0.0}"
VERSION="${VERSION#v}"
BUILD_NUMBER="${BUILD_NUMBER:-1}"
UNIVERSAL="${UNIVERSAL:-0}"

APP_BUNDLE="${PROJECT_DIR}/${APP_NAME}.app"
CONTENTS_DIR="${APP_BUNDLE}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"

rm -rf "${APP_BUNDLE}"
mkdir -p "${MACOS_DIR}"

COMMON_FLAGS=(
  -O
  -parse-as-library
  -framework AppKit
  -framework CoreGraphics
  -framework SwiftUI
  "${PROJECT_DIR}/Sources/ChromiumGPUFixApp.swift"
)

if [[ "${UNIVERSAL}" == "1" ]]; then
  TMP_DIR="$(mktemp -d)"
  trap 'rm -rf "${TMP_DIR}"' EXIT

  swiftc "${COMMON_FLAGS[@]}" -target arm64-apple-macos14.0 -o "${TMP_DIR}/${APP_NAME}-arm64"
  swiftc "${COMMON_FLAGS[@]}" -target x86_64-apple-macos14.0 -o "${TMP_DIR}/${APP_NAME}-x86_64"
  lipo -create \
    "${TMP_DIR}/${APP_NAME}-arm64" \
    "${TMP_DIR}/${APP_NAME}-x86_64" \
    -output "${MACOS_DIR}/${APP_NAME}"
else
  swiftc "${COMMON_FLAGS[@]}" -o "${MACOS_DIR}/${APP_NAME}"
fi

cat > "${CONTENTS_DIR}/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleDisplayName</key>
    <string>ChromiumGPUFix</string>
    <key>CFBundleExecutable</key>
    <string>ChromiumGPUFix</string>
    <key>CFBundleIdentifier</key>
    <string>local.marin.ChromiumGPUFix</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>ChromiumGPUFix</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${BUILD_NUMBER}</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
PLIST

codesign --force --deep --sign - "${APP_BUNDLE}"

echo "Built: ${APP_BUNDLE} (v${VERSION}, universal=${UNIVERSAL})"
