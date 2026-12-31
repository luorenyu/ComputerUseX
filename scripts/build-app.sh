#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIST_DIR="${ROOT_DIR}/dist"
APP_BUNDLE="${DIST_DIR}/ComputerUseX.app"
CONTENTS_DIR="${APP_BUNDLE}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"
RESOURCES_DIR="${CONTENTS_DIR}/Resources"

echo "🔨 Building ComputerUseX (Release)..."
cd "${ROOT_DIR}"
swift build -c release

echo "📦 Packaging ${APP_BUNDLE}..."
rm -rf "${APP_BUNDLE}"
mkdir -p "${MACOS_DIR}" "${RESOURCES_DIR}"

cp "${ROOT_DIR}/Info.plist" "${CONTENTS_DIR}/Info.plist"
cp "${ROOT_DIR}/.build/release/ComputerUseXApp" "${MACOS_DIR}/ComputerUseXApp"
cp "${ROOT_DIR}/.build/release/cux" "${MACOS_DIR}/cux"
cp "${ROOT_DIR}/.build/release/cux" "${DIST_DIR}/cux"

chmod +x "${MACOS_DIR}/ComputerUseXApp" "${MACOS_DIR}/cux" "${DIST_DIR}/cux" "${ROOT_DIR}/scripts/generate-icon.swift"

echo "🎨 Generating Google Gemini Aurora AppIcon.icns..."
swift "${ROOT_DIR}/scripts/generate-icon.swift" "${RESOURCES_DIR}/AppIcon.icns" "${RESOURCES_DIR}/app-icon.png"
mkdir -p "${ROOT_DIR}/plugins/codex/plugins/computer-use-x/assets"
cp "${RESOURCES_DIR}/app-icon.png" "${ROOT_DIR}/plugins/codex/plugins/computer-use-x/assets/app-icon.png"

# Prefer an explicit CODESIGN_IDENTITY env var, otherwise preserve the signing certificate of
# the installed /Applications/ComputerUseX.app (or deterministic Apple Development identity)
# so rebuilds keep macOS TCC permissions; fall back to ad-hoc signature (e.g. in CI).
if [[ -n "${CODESIGN_IDENTITY:-}" ]]; then
    DEV_HASH="${CODESIGN_IDENTITY}"
    DEV_IDENTITY_LINE="$(security find-identity -v -p codesigning 2>/dev/null | grep -F "${CODESIGN_IDENTITY}" | head -n 1 || true)"
    DEV_NAME="$(echo "${DEV_IDENTITY_LINE}" | awk -F'"' '{print $2}' || true)"
    if [[ -z "${DEV_NAME}" ]]; then
        DEV_NAME="Custom Identity"
    fi
else
    ALL_DEV_IDENTITIES="$(security find-identity -v -p codesigning 2>/dev/null | grep "Apple Development:" || true)"
    DEV_IDENTITY_LINE=""

    if [[ -d "/Applications/ComputerUseX.app" ]]; then
        INSTALLED_CN="$(codesign -dvvv /Applications/ComputerUseX.app 2>&1 | sed -n 's/^Authority=\(Apple Development:.*\)$/\1/p' | head -n 1 || true)"
        if [[ -n "${INSTALLED_CN}" ]]; then
            DEV_IDENTITY_LINE="$(printf '%s\n' "${ALL_DEV_IDENTITIES}" | grep -F "\"${INSTALLED_CN}\"" | head -n 1 || true)"
        fi
    fi

    if [[ -z "${DEV_IDENTITY_LINE}" ]]; then
        DEV_IDENTITY_LINE="$(printf '%s\n' "${ALL_DEV_IDENTITIES}" | grep -F "DW9L98S364" | head -n 1 || true)"
    fi
    if [[ -z "${DEV_IDENTITY_LINE}" ]]; then
        DEV_IDENTITY_LINE="$(printf '%s\n' "${ALL_DEV_IDENTITIES}" | sort -k3 | head -n 1 || true)"
    fi

    DEV_HASH="$(echo "${DEV_IDENTITY_LINE}" | awk '{print $2}' || true)"
    DEV_NAME="$(echo "${DEV_IDENTITY_LINE}" | awk -F'"' '{print $2}' || true)"
fi

if [[ -n "${DEV_HASH}" ]]; then
    echo "🔏 Signing bundle with stable developer identity: ${DEV_NAME} (${DEV_HASH})"
    codesign --force --sign "${DEV_HASH}" "${MACOS_DIR}/cux"
    codesign --force --deep --sign "${DEV_HASH}" --identifier "org.computerusex.app" "${APP_BUNDLE}"
    codesign --force --sign "${DEV_HASH}" "${DIST_DIR}/cux"
else
    echo "🔏 Signing bundle with ad-hoc signature..."
    codesign --force --sign - "${MACOS_DIR}/cux"
    codesign --force --deep --sign - --identifier "org.computerusex.app" "${APP_BUNDLE}"
    codesign --force --sign - "${DIST_DIR}/cux"
fi

echo "✅ Build complete!"
echo "   • App Bundle : ${APP_BUNDLE}"
echo "   • CLI / MCP  : ${DIST_DIR}/cux"
echo ""
echo "🚀 Launch MenuBar HUD Daemon:"
echo "   open \"${APP_BUNDLE}\""
echo "🩺 Run Diagnostics:"
echo "   \"${DIST_DIR}/cux\" doctor"
