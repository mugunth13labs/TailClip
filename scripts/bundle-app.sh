#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

MACOS_DIR="${REPO_ROOT}/macos"
BUILD_DIR="${REPO_ROOT}/build"
APP_BUNDLE="${BUILD_DIR}/TailClip.app"
CONTENTS_DIR="${APP_BUNDLE}/Contents"
MACOS_BIN_DIR="${CONTENTS_DIR}/MacOS"
RESOURCES_DIR="${CONTENTS_DIR}/Resources"
INFO_PLIST_SRC="${MACOS_DIR}/Resources/Info.plist"
APP_ICON_SRC="${MACOS_DIR}/Resources/AppIcon.png"
MENU_ICON_1X="${MACOS_DIR}/Resources/MenuBarIcon.png"
MENU_ICON_2X="${MACOS_DIR}/Resources/MenuBarIcon@2x.png"
MENU_ICON_PAUSED_1X="${MACOS_DIR}/Resources/MenuBarIconPaused.png"
MENU_ICON_PAUSED_2X="${MACOS_DIR}/Resources/MenuBarIconPaused@2x.png"
ICONSET_DIR="${BUILD_DIR}/AppIcon.iconset"

cleanup() {
  rm -rf "${ICONSET_DIR}"
}
trap cleanup EXIT

if [[ ! -f "${MACOS_DIR}/Package.swift" ]]; then
  echo "Error: ${MACOS_DIR}/Package.swift not found." >&2
  exit 1
fi

if [[ ! -f "${INFO_PLIST_SRC}" ]]; then
  echo "Error: ${INFO_PLIST_SRC} not found." >&2
  exit 1
fi

if [[ ! -f "${APP_ICON_SRC}" ]]; then
  echo "Error: ${APP_ICON_SRC} not found." >&2
  exit 1
fi

if [[ ! -f "${MENU_ICON_1X}" || ! -f "${MENU_ICON_2X}" || ! -f "${MENU_ICON_PAUSED_1X}" || ! -f "${MENU_ICON_PAUSED_2X}" ]]; then
  echo "Error: MenuBarIcon resources not found in ${MACOS_DIR}/Resources." >&2
  exit 1
fi

echo "==> Building TailClip release binary..."
pushd "${MACOS_DIR}" >/dev/null
swift build -c release --disable-sandbox
BIN_DIR="$(swift build -c release --disable-sandbox --show-bin-path)"
popd >/dev/null

BUILT_BIN="${BIN_DIR}/TailClip"
if [[ ! -x "${BUILT_BIN}" ]]; then
  echo "Error: Release binary not found at ${BUILT_BIN}" >&2
  exit 1
fi

echo "==> Generating AppIcon.icns from ${APP_ICON_SRC}..."
mkdir -p "${BUILD_DIR}"
rm -rf "${ICONSET_DIR}"
mkdir -p "${ICONSET_DIR}"

sips -z 16 16     "${APP_ICON_SRC}" --out "${ICONSET_DIR}/icon_16x16.png" >/dev/null
sips -z 32 32     "${APP_ICON_SRC}" --out "${ICONSET_DIR}/icon_16x16@2x.png" >/dev/null
sips -z 32 32     "${APP_ICON_SRC}" --out "${ICONSET_DIR}/icon_32x32.png" >/dev/null
sips -z 64 64     "${APP_ICON_SRC}" --out "${ICONSET_DIR}/icon_32x32@2x.png" >/dev/null
sips -z 128 128   "${APP_ICON_SRC}" --out "${ICONSET_DIR}/icon_128x128.png" >/dev/null
sips -z 256 256   "${APP_ICON_SRC}" --out "${ICONSET_DIR}/icon_128x128@2x.png" >/dev/null
sips -z 256 256   "${APP_ICON_SRC}" --out "${ICONSET_DIR}/icon_256x256.png" >/dev/null
sips -z 512 512   "${APP_ICON_SRC}" --out "${ICONSET_DIR}/icon_256x256@2x.png" >/dev/null
sips -z 512 512   "${APP_ICON_SRC}" --out "${ICONSET_DIR}/icon_512x512.png" >/dev/null
cp "${APP_ICON_SRC}" "${ICONSET_DIR}/icon_512x512@2x.png"

echo "==> Assembling ${APP_BUNDLE}..."
rm -rf "${APP_BUNDLE}"
mkdir -p "${MACOS_BIN_DIR}" "${RESOURCES_DIR}"

cp "${BUILT_BIN}" "${MACOS_BIN_DIR}/TailClip"
cp "${INFO_PLIST_SRC}" "${CONTENTS_DIR}/Info.plist"
if [ -x /usr/libexec/PlistBuddy ]; then
  VERSION_VAL="${RELEASE_TAG#v}"
  if [ -z "${VERSION_VAL:-}" ]; then
    if [ -f "${REPO_ROOT}/VERSION" ]; then
      VERSION_VAL="$(tr -d '[:space:]' < "${REPO_ROOT}/VERSION")"
    fi
  fi
  if [ -z "${VERSION_VAL:-}" ]; then
    VERSION_VAL="2.0.0-dev.1"
  fi

  BUILD_VAL="${GITHUB_RUN_NUMBER:-}"
  if [ -z "${BUILD_VAL:-}" ]; then
    BUILD_VAL="$(git -C "${REPO_ROOT}" rev-list --count HEAD 2>/dev/null || echo "1")"
  fi
  if [ -z "${BUILD_VAL:-}" ]; then
    BUILD_VAL="1"
  fi

  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString ${VERSION_VAL}" "${CONTENTS_DIR}/Info.plist"
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion ${BUILD_VAL}" "${CONTENTS_DIR}/Info.plist"
fi
if ! iconutil -c icns "${ICONSET_DIR}" -o "${RESOURCES_DIR}/AppIcon.icns" 2>/dev/null; then
  echo "    (iconutil restricted in current environment; assembling .icns container directly)"
  python3 - "${ICONSET_DIR}" "${RESOURCES_DIR}/AppIcon.icns" <<'PYEOF'
import os
import struct
import sys

iconset_dir, out_icns = sys.argv[1], sys.argv[2]
mapping = [
    (b"icp4", "icon_16x16.png"),
    (b"ic11", "icon_16x16@2x.png"),
    (b"icp5", "icon_32x32.png"),
    (b"ic12", "icon_32x32@2x.png"),
    (b"ic07", "icon_128x128.png"),
    (b"ic13", "icon_128x128@2x.png"),
    (b"ic08", "icon_256x256.png"),
    (b"ic14", "icon_256x256@2x.png"),
    (b"ic09", "icon_512x512.png"),
    (b"ic10", "icon_512x512@2x.png"),
]
chunks = []
for ostype, filename in mapping:
    with open(os.path.join(iconset_dir, filename), "rb") as f:
        data = f.read()
    chunks.append(ostype + struct.pack(">I", 8 + len(data)) + data)
body = b"".join(chunks)
with open(out_icns, "wb") as f:
    f.write(b"icns" + struct.pack(">I", 8 + len(body)) + body)
PYEOF
fi

cp "${MENU_ICON_1X}" "${RESOURCES_DIR}/MenuBarIcon.png"
cp "${MENU_ICON_2X}" "${RESOURCES_DIR}/MenuBarIcon@2x.png"
cp "${MENU_ICON_PAUSED_1X}" "${RESOURCES_DIR}/MenuBarIconPaused.png"
cp "${MENU_ICON_PAUSED_2X}" "${RESOURCES_DIR}/MenuBarIconPaused@2x.png"

chmod 0755 "${APP_BUNDLE}" "${CONTENTS_DIR}" "${MACOS_BIN_DIR}" "${RESOURCES_DIR}" "${MACOS_BIN_DIR}/TailClip"
chmod 0644 "${CONTENTS_DIR}/Info.plist" "${RESOURCES_DIR}/AppIcon.icns" "${RESOURCES_DIR}/MenuBarIcon.png" "${RESOURCES_DIR}/MenuBarIcon@2x.png" "${RESOURCES_DIR}/MenuBarIconPaused.png" "${RESOURCES_DIR}/MenuBarIconPaused@2x.png"

codesign --force --deep --sign - "${APP_BUNDLE}"

plutil -lint "${CONTENTS_DIR}/Info.plist"

BUNDLE_ID="$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "${CONTENTS_DIR}/Info.plist")"
LS_UI_ELEMENT="$(/usr/libexec/PlistBuddy -c "Print :LSUIElement" "${CONTENTS_DIR}/Info.plist")"

if [[ "${BUNDLE_ID}" != "com.mugunth13labs.tailclip" ]]; then
  echo "Error: Unexpected CFBundleIdentifier '${BUNDLE_ID}' in Info.plist" >&2
  exit 1
fi

if [[ "${LS_UI_ELEMENT}" != "true" && "${LS_UI_ELEMENT}" != "1" ]]; then
  echo "Error: Expected LSUIElement=true in Info.plist, got '${LS_UI_ELEMENT}'" >&2
  exit 1
fi

echo "==> Bundled ${APP_BUNDLE} (${BUNDLE_ID}, LSUIElement=${LS_UI_ELEMENT})"
