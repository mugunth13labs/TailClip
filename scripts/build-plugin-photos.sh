#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

PLUGIN_DIR="${REPO_ROOT}/plugins/photo-explorer"
MANIFEST_PATH="${PLUGIN_DIR}/manifest.json"
BUILD_DIR="${REPO_ROOT}/build"
ASSET_NAME="tailclip-plugin-photo-explorer-macos.tar.gz"
TARBALL_PATH="${BUILD_DIR}/${ASSET_NAME}"
SHA256_PATH="${TARBALL_PATH}.sha256"
ENTRY_JSON_PATH="${BUILD_DIR}/plugin-entry-photo-explorer.json"
REPO_SLUG="mugunth13labs/TailClip"
MIN_CORE_VERSION="2.0.0"
PLUGIN_DESCRIPTION="Browse and stream Android photos and videos natively on macOS over Tailscale (read-only)."

RELEASE_TAG="${TAILCLIP_RELEASE_TAG:-v2.1.0-dev.1}"
CHANNEL=""
HOST_ARCH_ONLY=false

usage() {
  cat <<'EOF'
Usage: build-plugin-photos.sh [--tag <release-tag>] [--channel <dev|stable>] [--host-arch-only]

Builds plugins/photo-explorer for macOS (universal arm64 + amd64 or host arch),
packages tailclip-plugin-photo-explorer-macos.tar.gz, and writes its .sha256 and
plugin-entry-photo-explorer.json into build/.

Options:
  --tag <release-tag>      GitHub Release tag (default: $TAILCLIP_RELEASE_TAG or v2.1.0-dev.1)
  --channel <dev|stable>   Release channel (default: dev if tag contains '-', else stable)
  --host-arch-only         Build for current host architecture only (skip lipo cross-build)
  -h, --help               Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --tag)
      if [[ $# -lt 2 ]]; then
        echo "Error: --tag requires a value" >&2
        exit 1
      fi
      RELEASE_TAG="$2"
      shift 2
      ;;
    --tag=*)
      RELEASE_TAG="${1#*=}"
      shift
      ;;
    --channel)
      if [[ $# -lt 2 ]]; then
        echo "Error: --channel requires a value" >&2
        exit 1
      fi
      CHANNEL="$2"
      shift 2
      ;;
    --channel=*)
      CHANNEL="${1#*=}"
      shift
      ;;
    --host-arch-only)
      HOST_ARCH_ONLY=true
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Error: unknown argument: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

if [[ -z "${RELEASE_TAG}" ]]; then
  echo "Error: release tag cannot be empty" >&2
  exit 1
fi

if [[ -z "${CHANNEL}" ]]; then
  if [[ "${RELEASE_TAG}" == *-* ]]; then
    CHANNEL="dev"
  else
    CHANNEL="stable"
  fi
fi

if [[ "${CHANNEL}" != "dev" && "${CHANNEL}" != "stable" ]]; then
  echo "Error: --channel must be 'dev' or 'stable' (got '${CHANNEL}')" >&2
  exit 1
fi

if [[ ! -f "${MANIFEST_PATH}" ]]; then
  echo "Error: manifest not found at ${MANIFEST_PATH}" >&2
  exit 1
fi

if ! command -v jq >/dev/null 2>&1; then
  echo "Error: jq not found in PATH" >&2
  exit 1
fi

PLUGIN_ID="$(jq -er '.id' "${MANIFEST_PATH}")"
PLUGIN_NAME="$(jq -er '.name' "${MANIFEST_PATH}")"
PLUGIN_VERSION="$(jq -er '.version' "${MANIFEST_PATH}")"
EXECUTABLE_NAME="$(jq -er '.executable' "${MANIFEST_PATH}")"
CAPABILITIES_JSON="$(jq -ec '.capabilities // []' "${MANIFEST_PATH}")"

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "Error: build-plugin-photos.sh requires macOS (Darwin) with Swift toolchain." >&2
  exit 1
fi

if ! command -v swift >/dev/null 2>&1; then
  echo "Error: swift toolchain not found in PATH" >&2
  exit 1
fi

STAGING_DIR="$(mktemp -d)"
cleanup() {
  rm -rf "${STAGING_DIR}"
}
trap cleanup EXIT

PACK_DIR="${STAGING_DIR}/pack"
mkdir -p "${PACK_DIR}" "${BUILD_DIR}"

FINAL_BIN="${PACK_DIR}/${EXECUTABLE_NAME}"

if [[ "${HOST_ARCH_ONLY}" == "true" ]]; then
  echo "==> Building ${PLUGIN_ID} (${PLUGIN_VERSION}) for host architecture (release)..."
  (
    cd "${PLUGIN_DIR}"
    swift build -c release
  )
  HOST_BIN_PATH="$(swift build --package-path "${PLUGIN_DIR}" -c release --show-bin-path)/${EXECUTABLE_NAME}"
  if [[ ! -f "${HOST_BIN_PATH}" ]]; then
    echo "Error: built binary not found at ${HOST_BIN_PATH}" >&2
    exit 1
  fi
  cp "${HOST_BIN_PATH}" "${FINAL_BIN}"
  ARCH_LABEL="$(uname -m)"
else
  echo "==> Building ${PLUGIN_ID} (${PLUGIN_VERSION}) for darwin/arm64..."
  ARM64_SUCCESS=true
  (
    cd "${PLUGIN_DIR}"
    swift build -c release --arch arm64
  ) || ARM64_SUCCESS=false

  echo "==> Building ${PLUGIN_ID} (${PLUGIN_VERSION}) for darwin/x86_64..."
  X86_64_SUCCESS=true
  (
    cd "${PLUGIN_DIR}"
    swift build -c release --arch x86_64
  ) || X86_64_SUCCESS=false

  ARM64_BIN="$(swift build --package-path "${PLUGIN_DIR}" -c release --arch arm64 --show-bin-path 2>/dev/null || echo "")/${EXECUTABLE_NAME}"
  X86_64_BIN="$(swift build --package-path "${PLUGIN_DIR}" -c release --arch x86_64 --show-bin-path 2>/dev/null || echo "")/${EXECUTABLE_NAME}"

  LIPO_AVAILABLE=false
  if command -v lipo >/dev/null 2>&1; then
    LIPO_AVAILABLE=true
  fi

  if [[ "${ARM64_SUCCESS}" == "true" && "${X86_64_SUCCESS}" == "true" && -f "${ARM64_BIN}" && -f "${X86_64_BIN}" && "${LIPO_AVAILABLE}" == "true" ]]; then
    echo "==> Combining arm64 + x86_64 into universal binary with lipo..."
    lipo -create -output "${FINAL_BIN}" "${ARM64_BIN}" "${X86_64_BIN}"
    ARCH_LABEL="universal"
  else
    echo "WARNING: Cross-architecture swift build or lipo not fully available; falling back to host build." >&2
    (
      cd "${PLUGIN_DIR}"
      swift build -c release
    )
    HOST_BIN_PATH="$(swift build --package-path "${PLUGIN_DIR}" -c release --show-bin-path)/${EXECUTABLE_NAME}"
    cp "${HOST_BIN_PATH}" "${FINAL_BIN}"
    ARCH_LABEL="$(uname -m)"
  fi
fi

chmod 0755 "${FINAL_BIN}"
cp "${MANIFEST_PATH}" "${PACK_DIR}/manifest.json"
chmod 0644 "${PACK_DIR}/manifest.json"

echo "==> Packing ${TARBALL_PATH}..."
COPYFILE_DISABLE=1 tar -czf "${TARBALL_PATH}" -C "${PACK_DIR}" "manifest.json" "${EXECUTABLE_NAME}"

compute_sha256() {
  local target="$1"
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "${target}" | awk '{print $1}'
  elif command -v sha256sum >/dev/null 2>&1; then
    sha256sum "${target}" | awk '{print $1}'
  else
    echo "Error: neither shasum nor sha256sum found in PATH" >&2
    exit 1
  fi
}

TARBALL_SHA256="$(compute_sha256 "${TARBALL_PATH}")"
TARBALL_SIZE="$(wc -c < "${TARBALL_PATH}" | tr -d '[:space:]')"
GENERATED_AT="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
ASSET_URL="https://github.com/${REPO_SLUG}/releases/download/${RELEASE_TAG}/${ASSET_NAME}"

printf '%s  %s\n' "${TARBALL_SHA256}" "${ASSET_NAME}" > "${SHA256_PATH}"

# Write individual plugin entry json for registry generation
jq -n \
  --arg id "${PLUGIN_ID}" \
  --arg name "${PLUGIN_NAME}" \
  --arg description "${PLUGIN_DESCRIPTION}" \
  --arg version "${PLUGIN_VERSION}" \
  --arg min_core_version "${MIN_CORE_VERSION}" \
  --arg arch "${ARCH_LABEL}" \
  --arg asset_url "${ASSET_URL}" \
  --arg sha256 "${TARBALL_SHA256}" \
  --argjson size "${TARBALL_SIZE}" \
  --argjson capabilities "${CAPABILITIES_JSON}" \
  '{
    id: $id,
    name: $name,
    description: $description,
    version: $version,
    min_core_version: $min_core_version,
    arch: $arch,
    asset_url: $asset_url,
    sha256: $sha256,
    size: $size,
    capabilities: $capabilities
  }' > "${ENTRY_JSON_PATH}"

echo "==> Built photo-explorer plugin release artifacts:"
echo "    Tarball: ${TARBALL_PATH} (${TARBALL_SIZE} bytes, arch=${ARCH_LABEL})"
echo "    SHA-256: ${SHA256_PATH} (${TARBALL_SHA256})"
echo "    Entry:   ${ENTRY_JSON_PATH}"
