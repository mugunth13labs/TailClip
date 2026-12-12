#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

BUILD_DIR="${REPO_ROOT}/build"
APP_BUNDLE="${BUILD_DIR}/TailClip13.app"
DMG_PATH="${BUILD_DIR}/TailClip13.dmg"

if [[ ! -d "${APP_BUNDLE}" ]]; then
  echo "==> ${APP_BUNDLE} missing; running bundle-app.sh..."
  "${SCRIPT_DIR}/bundle-app.sh"
fi

STAGING_DIR="$(mktemp -d)"
cleanup() {
  rm -rf "${STAGING_DIR}"
}
trap cleanup EXIT

echo "==> Staging TailClip13.app and /Applications symlink in temporary folder..."
mkdir -p "${BUILD_DIR}"
ditto "${APP_BUNDLE}" "${STAGING_DIR}/TailClip13.app"
ln -s /Applications "${STAGING_DIR}/Applications"
if [[ -f "${APP_BUNDLE}/Contents/Resources/AppIcon.icns" ]]; then
  cp "${APP_BUNDLE}/Contents/Resources/AppIcon.icns" "${STAGING_DIR}/.VolumeIcon.icns"
  if command -v SetFile >/dev/null 2>&1; then
    SetFile -a C "${STAGING_DIR}" || true
  fi
fi

echo "==> Creating compressed disk image ${DMG_PATH}..."
hdiutil create \
  -volname "TailClip13" \
  -srcfolder "${STAGING_DIR}" \
  -ov \
  -format UDZO \
  "${DMG_PATH}" >/dev/null

echo "==> Created ${DMG_PATH}"
