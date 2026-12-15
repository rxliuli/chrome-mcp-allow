#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
ROOT_DIR="$(pwd)"
APP_NAME="ChromeMCPAllow"
BUILD_DIR="${ROOT_DIR}/build"
APP_BUNDLE="${BUILD_DIR}/${APP_NAME}.app"

echo "Building ${APP_NAME} (release)..."
swift build -c release --product "${APP_NAME}"
BIN_DIR="$(swift build -c release --show-bin-path)"
BIN_PATH="${BIN_DIR}/${APP_NAME}"
if [ ! -x "${BIN_PATH}" ]; then
    echo "Error: built binary not found at ${BIN_PATH}" >&2
    exit 1
fi

rm -rf "${APP_BUNDLE}"
mkdir -p "${APP_BUNDLE}/Contents/MacOS" "${APP_BUNDLE}/Contents/Resources"
cp "${BIN_PATH}" "${APP_BUNDLE}/Contents/MacOS/${APP_NAME}"
cp "${ROOT_DIR}/Resources/Info.plist" "${APP_BUNDLE}/Contents/Info.plist"
cp "${ROOT_DIR}/Resources/AppIcon.icns" "${APP_BUNDLE}/Contents/Resources/AppIcon.icns"
printf 'APPL????' > "${APP_BUNDLE}/Contents/PkgInfo"

if [ -n "${SIGN_ID:-}" ]; then
    echo "Signing with ${SIGN_ID}..."
    codesign --force --sign "${SIGN_ID}" --options runtime --timestamp "${APP_BUNDLE}"
else
    echo "Signing ad-hoc..."
    codesign --force --sign - "${APP_BUNDLE}"
fi
codesign --verify --verbose=2 "${APP_BUNDLE}"

echo "Built ${APP_BUNDLE}"
