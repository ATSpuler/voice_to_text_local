#!/bin/bash

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUILD_DIR="${SCRIPT_DIR}/build"
MODULE_CACHE_DIR="${BUILD_DIR}/ModuleCache"
APP_NAME="Voice to Text"
APP_BUNDLE="${BUILD_DIR}/${APP_NAME}.app"
EXECUTABLE="${APP_BUNDLE}/Contents/MacOS/${APP_NAME}"
INSTALL_DIR="${HOME}/Applications"
INSTALLED_APP="${INSTALL_DIR}/${APP_NAME}.app"
LEGACY_APP="${INSTALL_DIR}/VoiceToText.app"
LEGACY_BACKUP="${INSTALL_DIR}/VoiceToText.app.disabled"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/LaunchServices.framework/Versions/A/Support/lsregister"
BUILD_ONLY=false
BUILD_ARCH="$(uname -m)"

while [ "$#" -gt 0 ]; do
    case "$1" in
        --build-only)
            BUILD_ONLY=true
            ;;
        --arch)
            if [ "$#" -lt 2 ]; then
                echo "ERROR: --arch requires x86_64 or arm64." >&2
                exit 64
            fi
            BUILD_ARCH="$2"
            shift
            ;;
        *)
            echo "Usage: $0 [--build-only] [--arch x86_64|arm64]" >&2
            exit 64
            ;;
    esac
    shift
done

case "${BUILD_ARCH}" in
    x86_64)
        MINIMUM_MACOS="10.15"
        ;;
    arm64)
        # Apple silicon was introduced with macOS 11.
        MINIMUM_MACOS="11.0"
        ;;
    *)
        echo "ERROR: unsupported build architecture '${BUILD_ARCH}'. Use x86_64 or arm64." >&2
        exit 64
        ;;
esac

echo "Building ${APP_NAME}.app for ${BUILD_ARCH} (minimum macOS ${MINIMUM_MACOS})..."
mkdir -p "${BUILD_DIR}"
rm -rf "${APP_BUNDLE}"
mkdir -p "${APP_BUNDLE}/Contents/MacOS"
mkdir -p "${MODULE_CACHE_DIR}"

xcrun swiftc \
    -target "${BUILD_ARCH}-apple-macosx${MINIMUM_MACOS}" \
    -sdk "$(xcrun --sdk macosx --show-sdk-path)" \
    -module-cache-path "${MODULE_CACHE_DIR}" \
    -framework AppKit \
    -framework ApplicationServices \
    -framework AVFoundation \
    -framework Carbon \
    "${SCRIPT_DIR}/Sources/main.swift" \
    "${SCRIPT_DIR}/Sources/ManagedSSHTunnel.swift" \
    "${SCRIPT_DIR}/Sources/AppDelegate.swift" \
    -o "${EXECUTABLE}"

cp "${SCRIPT_DIR}/Info.plist" "${APP_BUNDLE}/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :LSMinimumSystemVersion ${MINIMUM_MACOS}" \
    "${APP_BUNDLE}/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Delete :LSArchitecturePriority" \
    "${APP_BUNDLE}/Contents/Info.plist" >/dev/null 2>&1 || true
/usr/libexec/PlistBuddy -c "Add :LSArchitecturePriority array" \
    "${APP_BUNDLE}/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :LSArchitecturePriority:0 string ${BUILD_ARCH}" \
    "${APP_BUNDLE}/Contents/Info.plist"
printf 'APPL????' > "${APP_BUNDLE}/Contents/PkgInfo"

plutil -lint "${APP_BUNDLE}/Contents/Info.plist"
codesign --force --sign - "${APP_BUNDLE}"
codesign --verify --deep --strict --verbose=2 "${APP_BUNDLE}"

if ! file "${EXECUTABLE}" | grep -q "Mach-O 64-bit executable ${BUILD_ARCH}"; then
    echo "ERROR: build did not produce a ${BUILD_ARCH} executable" >&2
    exit 1
fi

echo "Built: ${APP_BUNDLE}"
file "${EXECUTABLE}"
otool -l "${EXECUTABLE}" | awk '
    $1 == "cmd" && $2 == "LC_BUILD_VERSION" { in_version = 1 }
    in_version && $1 == "minos" && !printed { print "Minimum macOS: " $2; printed = 1 }
'

if [ "${BUILD_ONLY}" = true ]; then
    exit 0
fi

mkdir -p "${INSTALL_DIR}"

# The previous AppleScript client used the same bundle identifier as the
# native app. If both bundles remain registered, Catalina may launch the old
# client for a Spotlight search. Preserve it under a non-app extension so it
# can be restored manually, but Launch Services and Spotlight ignore it.
if [ -d "${LEGACY_APP}" ]; then
    if [ -x "${LSREGISTER}" ]; then
        "${LSREGISTER}" -u "${LEGACY_APP}" >/dev/null 2>&1 || true
    fi

    if [ -e "${LEGACY_BACKUP}" ]; then
        LEGACY_BACKUP="${LEGACY_BACKUP}.$(date +%Y%m%d_%H%M%S)"
    fi

    mv "${LEGACY_APP}" "${LEGACY_BACKUP}"
    echo "Preserved legacy client as: ${LEGACY_BACKUP}"
fi

rm -rf "${INSTALLED_APP}"
ditto "${APP_BUNDLE}" "${INSTALLED_APP}"

if [ -x "${LSREGISTER}" ]; then
    "${LSREGISTER}" -f "${INSTALLED_APP}"
fi
mdimport "${INSTALLED_APP}" >/dev/null 2>&1 || true
touch "${INSTALLED_APP}"

echo "Installed: ${INSTALLED_APP}"
echo "Launch with Cmd+Space, search for '${APP_NAME}', and press Enter."
