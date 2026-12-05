#!/bin/bash
# ==============================================================================
# File:        build_app.sh
# App:         PhotoPulse
# Version:     2.0.6 (Build 2026.11.26)
# Date/Time:   Thursday, November 26, 2026 at 1:35 PM EST
# Description: Compiles PhotoPulse.swift with explicit arm64-apple-macos15.0
#              target, writes PkgInfo, strips quarantine attributes, signs
#              ad-hoc, installs to /Applications, and registers with
#              LaunchServices so Finder double-click and Dock launches work.
# ==============================================================================
set -e

APP_NAME="PhotoPulse"
BUNDLE_DIR="${APP_NAME}.app"
CONTENTS_DIR="${BUNDLE_DIR}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"
INSTALL_DIR="/Applications/${BUNDLE_DIR}"

echo "Building ${APP_NAME} v2.0.6..."
rm -rf "${BUNDLE_DIR}" "${INSTALL_DIR}"
mkdir -p "${MACOS_DIR}"

cp Info.plist "${CONTENTS_DIR}/Info.plist"
printf "APPL????" > "${CONTENTS_DIR}/PkgInfo"

swiftc -parse-as-library -target arm64-apple-macos15.0 PhotoPulse.swift \
    -o "${MACOS_DIR}/${APP_NAME}" \
    -framework SwiftUI \
    -framework AppKit \
    -framework Photos \
    -framework Vision \
    -O

xattr -cr "${BUNDLE_DIR}" 2>/dev/null || true
codesign --force --deep --sign - "${BUNDLE_DIR}"

echo "Installing to ${INSTALL_DIR}..."
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u "$(pwd)/${BUNDLE_DIR}" 2>/dev/null || true
cp -R "${BUNDLE_DIR}" "${INSTALL_DIR}"
xattr -cr "${INSTALL_DIR}" 2>/dev/null || true
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "${INSTALL_DIR}" || true
touch "${INSTALL_DIR}"

echo "Build & install complete! You can now double-click PhotoPulse in /Applications or pin it to your Dock."
