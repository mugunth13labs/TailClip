#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

APP_BUNDLE="${REPO_ROOT}/build/TailClip.app"
PLUGIN_SRC_DIR="${REPO_ROOT}/plugins/file-explorer"
MANIFEST_SRC="${PLUGIN_SRC_DIR}/manifest.json"
PLUGIN_ID="file-explorer"
EXECUTABLE_NAME="tailclip-plugin-fs"
PLUGINS_ROOT="${HOME}/Library/Application Support/tailclip/plugins"
INSTALL_DIR="${PLUGINS_ROOT}/${PLUGIN_ID}"

if [[ ! -f "${MANIFEST_SRC}" ]]; then
  echo "Error: manifest not found at ${MANIFEST_SRC}" >&2
  exit 1
fi

if ! command -v go >/dev/null 2>&1; then
  echo "Error: go toolchain not found in PATH" >&2
  exit 1
fi

# 1. Build TailClip.app bundle.
echo "==> [1/4] Building TailClip.app via scripts/bundle-app.sh..."
"${SCRIPT_DIR}/bundle-app.sh"

# 2. Build plugins/file-explorer locally into a temporary staging directory.
STAGING_DIR="$(mktemp -d)"
cleanup() {
  rm -rf "${STAGING_DIR}"
}
trap cleanup EXIT

STAGED_BIN="${STAGING_DIR}/${EXECUTABLE_NAME}"
echo "==> [2/4] Building ${EXECUTABLE_NAME} locally..."
(
  cd "${PLUGIN_SRC_DIR}"
  go build -trimpath -ldflags="-s -w" -o "${STAGED_BIN}" .
)
chmod 0700 "${STAGED_BIN}"

# Compute exact SHA-256 of the built plugin binary.
BINARY_SHA256="$(shasum -a 256 "${STAGED_BIN}" | awk '{print $1}' | tr '[:upper:]' '[:lower:]')"
if [[ ${#BINARY_SHA256} -ne 64 ]]; then
  echo "Error: failed to compute valid SHA-256 for ${STAGED_BIN} (got '${BINARY_SHA256}')" >&2
  exit 1
fi

# Extract version from manifest.json and write valid install.json matching InstalledPluginRecord.
INSTALLED_AT="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
PLUGIN_VERSION="$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["version"])' "${MANIFEST_SRC}")"

cp "${MANIFEST_SRC}" "${STAGING_DIR}/manifest.json"
chmod 0644 "${STAGING_DIR}/manifest.json"

python3 - "${STAGING_DIR}/install.json" "${PLUGIN_ID}" "${PLUGIN_VERSION}" "${INSTALLED_AT}" "${BINARY_SHA256}" <<'PYEOF'
import json
import sys

out_path, plugin_id, version, installed_at, binary_sha256 = sys.argv[1:6]
record = {
    "asset_url": "file://local-dev",
    "binary_sha256": binary_sha256,
    "channel": "dev",
    "id": plugin_id,
    "installed_at": installed_at,
    "version": version,
}
with open(out_path, "w", encoding="utf-8") as f:
    json.dump(record, f, indent=2, sort_keys=True)
    f.write("\n")
PYEOF
chmod 0600 "${STAGING_DIR}/install.json"

# 2b. Build and stage plugins/photo-explorer locally on macOS.
if [[ "$(uname -s)" == "Darwin" ]] && command -v swift >/dev/null 2>&1; then
  PHOTO_SRC_DIR="${REPO_ROOT}/plugins/photo-explorer"
  PHOTO_MANIFEST_SRC="${PHOTO_SRC_DIR}/manifest.json"
  PHOTO_PLUGIN_ID="photo-explorer"
  PHOTO_EXECUTABLE_NAME="tailclip-plugin-photos"
  PHOTO_INSTALL_DIR="${PLUGINS_ROOT}/${PHOTO_PLUGIN_ID}"

  if [[ -f "${PHOTO_MANIFEST_SRC}" ]]; then
    echo "==> Building ${PHOTO_EXECUTABLE_NAME} locally via swift build..."
    PHOTO_STAGING_DIR="$(mktemp -d)"
    (
      cd "${PHOTO_SRC_DIR}"
      swift build -c release
    )
    PHOTO_BUILT_BIN="$(swift build --package-path "${PHOTO_SRC_DIR}" -c release --show-bin-path 2>/dev/null || echo "")/${PHOTO_EXECUTABLE_NAME}"
    if [[ -f "${PHOTO_BUILT_BIN}" ]]; then
      PHOTO_STAGED_BIN="${PHOTO_STAGING_DIR}/${PHOTO_EXECUTABLE_NAME}"
      cp "${PHOTO_BUILT_BIN}" "${PHOTO_STAGED_BIN}"
      chmod 0700 "${PHOTO_STAGED_BIN}"

      PHOTO_BINARY_SHA256="$(shasum -a 256 "${PHOTO_STAGED_BIN}" | awk '{print $1}' | tr '[:upper:]' '[:lower:]')"
      PHOTO_INSTALLED_AT="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
      PHOTO_VERSION="$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["version"])' "${PHOTO_MANIFEST_SRC}")"

      cp "${PHOTO_MANIFEST_SRC}" "${PHOTO_STAGING_DIR}/manifest.json"
      chmod 0644 "${PHOTO_STAGING_DIR}/manifest.json"

      python3 - "${PHOTO_STAGING_DIR}/install.json" "${PHOTO_PLUGIN_ID}" "${PHOTO_VERSION}" "${PHOTO_INSTALLED_AT}" "${PHOTO_BINARY_SHA256}" <<'PYEOF'
import json
import sys

out_path, plugin_id, version, installed_at, binary_sha256 = sys.argv[1:6]
record = {
    "asset_url": "file://local-dev",
    "binary_sha256": binary_sha256,
    "channel": "dev",
    "id": plugin_id,
    "installed_at": installed_at,
    "version": version,
}
with open(out_path, "w", encoding="utf-8") as f:
    json.dump(record, f, indent=2, sort_keys=True)
    f.write("\n")
PYEOF
      chmod 0600 "${PHOTO_STAGING_DIR}/install.json"

      mkdir -p "${PHOTO_INSTALL_DIR}"
      chmod 0700 "${PHOTO_INSTALL_DIR}"
      rm -rf "${PHOTO_INSTALL_DIR:?}"/*

      cp "${PHOTO_STAGED_BIN}" "${PHOTO_INSTALL_DIR}/${PHOTO_EXECUTABLE_NAME}"
      cp "${PHOTO_STAGING_DIR}/manifest.json" "${PHOTO_INSTALL_DIR}/manifest.json"
      cp "${PHOTO_STAGING_DIR}/install.json" "${PHOTO_INSTALL_DIR}/install.json"

      chmod 0700 "${PHOTO_INSTALL_DIR}" "${PHOTO_INSTALL_DIR}/${PHOTO_EXECUTABLE_NAME}"
      chmod 0644 "${PHOTO_INSTALL_DIR}/manifest.json"
      chmod 0600 "${PHOTO_INSTALL_DIR}/install.json"

      if command -v xattr >/dev/null 2>&1; then
        xattr -dr com.apple.quarantine "${PHOTO_INSTALL_DIR}" >/dev/null 2>&1 || true
      fi

      echo "    Installed ${PHOTO_PLUGIN_ID} v${PHOTO_VERSION} (sha256=${PHOTO_BINARY_SHA256})"
      echo "    Path: ${PHOTO_INSTALL_DIR}"
    fi
    rm -rf "${PHOTO_STAGING_DIR}"
  fi
fi

# 3. Stop any running TailClip process cleanly so plugin mounts shut down gracefully.
echo "==> [3/4] Stopping any running TailClip instance and installing plugin..."
if pgrep -x TailClip >/dev/null 2>&1; then
  osascript -e 'tell application id "com.mugunth13labs.tailclip" to quit' >/dev/null 2>&1 || true
  pkill -TERM -x TailClip >/dev/null 2>&1 || true
  for _ in 1 2 3 4 5 6; do
    if ! pgrep -x TailClip >/dev/null 2>&1; then
      break
    fi
    sleep 0.5
  done
  if pgrep -x TailClip >/dev/null 2>&1; then
    pkill -KILL -x TailClip >/dev/null 2>&1 || true
    sleep 0.2
  fi
fi

mkdir -p "${PLUGINS_ROOT}"
chmod 0700 "${PLUGINS_ROOT}"
rm -rf "${INSTALL_DIR}"
mkdir -p "${INSTALL_DIR}"
chmod 0700 "${INSTALL_DIR}"

cp "${STAGED_BIN}" "${INSTALL_DIR}/${EXECUTABLE_NAME}"
cp "${STAGING_DIR}/manifest.json" "${INSTALL_DIR}/manifest.json"
cp "${STAGING_DIR}/install.json" "${INSTALL_DIR}/install.json"

chmod 0700 "${INSTALL_DIR}" "${INSTALL_DIR}/${EXECUTABLE_NAME}"
chmod 0644 "${INSTALL_DIR}/manifest.json"
chmod 0600 "${INSTALL_DIR}/install.json"

if command -v xattr >/dev/null 2>&1; then
  xattr -dr com.apple.quarantine "${INSTALL_DIR}" >/dev/null 2>&1 || true
fi

echo "    Installed ${PLUGIN_ID} v${PLUGIN_VERSION} (sha256=${BINARY_SHA256})"
echo "    Path: ${INSTALL_DIR}"

# 4. Launch TailClip.app.
echo "==> [4/4] Launching ${APP_BUNDLE}..."
open "${APP_BUNDLE}"
echo "==> Done! TailClip is running with local ${PLUGIN_ID} plugin."
