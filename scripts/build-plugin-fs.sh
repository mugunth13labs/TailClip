#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

PLUGIN_DIR="${REPO_ROOT}/plugins/file-explorer"
MANIFEST_PATH="${PLUGIN_DIR}/manifest.json"
BUILD_DIR="${REPO_ROOT}/build"
ASSET_NAME="tailclip-plugin-file-explorer-macos.tar.gz"
TARBALL_PATH="${BUILD_DIR}/${ASSET_NAME}"
SHA256_PATH="${TARBALL_PATH}.sha256"
REGISTRY_PATH="${BUILD_DIR}/plugins-registry.json"
REPO_SLUG="mugunth13labs/TailClip"
MIN_CORE_VERSION="2.0.0"
PLUGIN_DESCRIPTION="Browse and edit Android SAF folders natively in macOS Finder over Tailscale (zero kernel extensions)."

RELEASE_TAG="${TAILCLIP_RELEASE_TAG:-v2.0.0-dev.1}"
CHANNEL=""

usage() {
  cat <<'EOF'
Usage: build-plugin-fs.sh [--tag <release-tag>] [--channel <dev|stable>]

Cross-compiles plugins/file-explorer for macOS (darwin/arm64 + darwin/amd64),
packages tailclip-plugin-file-explorer-macos.tar.gz, and writes its .sha256 and
plugins-registry.json into build/.

Options:
  --tag <release-tag>      GitHub Release tag (default: $TAILCLIP_RELEASE_TAG or v2.0.0-dev.1)
  --channel <dev|stable>   Release channel (default: dev if tag contains '-', else stable)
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

if ! command -v go >/dev/null 2>&1; then
  echo "Error: go toolchain not found in PATH" >&2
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

STAGING_DIR="$(mktemp -d)"
cleanup() {
  rm -rf "${STAGING_DIR}"
}
trap cleanup EXIT

ARM64_BIN="${STAGING_DIR}/${EXECUTABLE_NAME}-darwin-arm64"
AMD64_BIN="${STAGING_DIR}/${EXECUTABLE_NAME}-darwin-amd64"
PACK_DIR="${STAGING_DIR}/pack"
mkdir -p "${PACK_DIR}" "${BUILD_DIR}"

echo "==> Building ${PLUGIN_ID} (${PLUGIN_VERSION}) for darwin/arm64..."
(
  cd "${PLUGIN_DIR}"
  CGO_ENABLED=0 GOOS=darwin GOARCH=arm64 \
    go build -trimpath -ldflags="-s -w" -o "${ARM64_BIN}" .
)

echo "==> Building ${PLUGIN_ID} (${PLUGIN_VERSION}) for darwin/amd64..."
(
  cd "${PLUGIN_DIR}"
  CGO_ENABLED=0 GOOS=darwin GOARCH=amd64 \
    go build -trimpath -ldflags="-s -w" -o "${AMD64_BIN}" .
)

FINAL_BIN="${PACK_DIR}/${EXECUTABLE_NAME}"
if command -v lipo >/dev/null 2>&1; then
  echo "==> Combining arm64 + amd64 into universal binary with lipo..."
  lipo -create -output "${FINAL_BIN}" "${ARM64_BIN}" "${AMD64_BIN}"
  ARCH_LABEL="universal"
else
  echo "WARNING: 'lipo' is not available on this host ($(uname -s)); packaging darwin/arm64 binary only (dry-run mode)." >&2
  cp "${ARM64_BIN}" "${FINAL_BIN}"
  ARCH_LABEL="arm64"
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

jq -n \
  --argjson schema_version 1 \
  --arg channel "${CHANNEL}" \
  --arg generated_at "${GENERATED_AT}" \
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
    schema_version: $schema_version,
    channel: $channel,
    generated_at: $generated_at,
    plugins: [
      {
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
      }
    ]
  }' > "${REGISTRY_PATH}"

ENTRY_JSON_PATH="${BUILD_DIR}/plugin-entry-file-explorer.json"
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

echo "==> Built plugin release artifacts:"
echo "    Tarball:  ${TARBALL_PATH} (${TARBALL_SIZE} bytes, arch=${ARCH_LABEL})"
echo "    SHA-256:  ${SHA256_PATH} (${TARBALL_SHA256})"
echo "    Registry: ${REGISTRY_PATH} (channel=${CHANNEL}, tag=${RELEASE_TAG})"
echo "    Entry:    ${ENTRY_JSON_PATH}"
