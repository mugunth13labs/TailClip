#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

BUILD_DIR="${REPO_ROOT}/build"
RELEASE_TAG="${TAILCLIP_RELEASE_TAG:-v2.1.0-dev.1}"
CHANNEL=""
FS_ENTRY_PATH="${BUILD_DIR}/plugin-entry-file-explorer.json"
PHOTOS_ENTRY_PATH="${BUILD_DIR}/plugin-entry-photo-explorer.json"
OUTPUT_PATH="${BUILD_DIR}/plugins-registry.json"
ALLOW_MISSING_PHOTOS=false

usage() {
  cat <<'EOF'
Usage: generate-plugins-registry.sh [--tag <release-tag>] [--channel <dev|stable>] [--fs-entry <path>] [--photos-entry <path>] [--output <path>] [--allow-missing-photos]

Generates build/plugins-registry.json combining individual plugin entries with strict channel gating.

Options:
  --tag <release-tag>      GitHub Release tag (default: $TAILCLIP_RELEASE_TAG or v2.1.0-dev.1)
  --channel <dev|stable>   Release channel (default: dev if tag contains '-', else stable)
  --fs-entry <path>        Path to file-explorer entry JSON (default: build/plugin-entry-file-explorer.json)
  --photos-entry <path>    Path to photo-explorer entry JSON (default: build/plugin-entry-photo-explorer.json)
  --output <path>          Output registry JSON path (default: build/plugins-registry.json)
  --allow-missing-photos   Do not fail if photos-entry is missing in dev channel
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
    --fs-entry)
      if [[ $# -lt 2 ]]; then
        echo "Error: --fs-entry requires a value" >&2
        exit 1
      fi
      FS_ENTRY_PATH="$2"
      shift 2
      ;;
    --fs-entry=*)
      FS_ENTRY_PATH="${1#*=}"
      shift
      ;;
    --photos-entry)
      if [[ $# -lt 2 ]]; then
        echo "Error: --photos-entry requires a value" >&2
        exit 1
      fi
      PHOTOS_ENTRY_PATH="$2"
      shift 2
      ;;
    --photos-entry=*)
      PHOTOS_ENTRY_PATH="${1#*=}"
      shift
      ;;
    --output)
      if [[ $# -lt 2 ]]; then
        echo "Error: --output requires a value" >&2
        exit 1
      fi
      OUTPUT_PATH="$2"
      shift 2
      ;;
    --output=*)
      OUTPUT_PATH="${1#*=}"
      shift
      ;;
    --allow-missing-photos)
      ALLOW_MISSING_PHOTOS=true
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

if ! command -v jq >/dev/null 2>&1; then
  echo "Error: jq not found in PATH" >&2
  exit 1
fi

if [[ ! -f "${FS_ENTRY_PATH}" ]]; then
  echo "Error: required file-explorer entry not found at ${FS_ENTRY_PATH}" >&2
  exit 1
fi

mkdir -p "$(dirname "${OUTPUT_PATH}")"
GENERATED_AT="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"

# Strict Channel Gating:
# Stable: ONLY file-explorer
# Dev: file-explorer + photo-explorer (if present or allowed missing)

if [[ "${CHANNEL}" == "stable" ]]; then
  echo "==> Generating stable channel plugins registry (file-explorer only)..."
  jq -n \
    --argjson schema_version 1 \
    --arg channel "stable" \
    --arg generated_at "${GENERATED_AT}" \
    --argjson fs_entry "$(cat "${FS_ENTRY_PATH}")" \
    '{
      schema_version: $schema_version,
      channel: $channel,
      generated_at: $generated_at,
      plugins: [
        $fs_entry
      ]
    }' > "${OUTPUT_PATH}"
else
  echo "==> Generating dev channel plugins registry..."
  if [[ ! -f "${PHOTOS_ENTRY_PATH}" ]]; then
    if [[ "${ALLOW_MISSING_PHOTOS}" == "true" ]]; then
      echo "WARNING: photo-explorer entry not found at ${PHOTOS_ENTRY_PATH}, but --allow-missing-photos is set. Including file-explorer only." >&2
      jq -n \
        --argjson schema_version 1 \
        --arg channel "dev" \
        --arg generated_at "${GENERATED_AT}" \
        --argjson fs_entry "$(cat "${FS_ENTRY_PATH}")" \
        '{
          schema_version: $schema_version,
          channel: $channel,
          generated_at: $generated_at,
          plugins: [
            $fs_entry
          ]
        }' > "${OUTPUT_PATH}"
    else
      echo "Error: photo-explorer entry not found at ${PHOTOS_ENTRY_PATH} (required for dev channel unless --allow-missing-photos is passed)." >&2
      exit 1
    fi
  else
    jq -n \
      --argjson schema_version 1 \
      --arg channel "dev" \
      --arg generated_at "${GENERATED_AT}" \
      --argjson fs_entry "$(cat "${FS_ENTRY_PATH}")" \
      --argjson photos_entry "$(cat "${PHOTOS_ENTRY_PATH}")" \
      '{
        schema_version: $schema_version,
        channel: $channel,
        generated_at: $generated_at,
        plugins: [
          $fs_entry,
          $photos_entry
        ]
      }' > "${OUTPUT_PATH}"
  fi
fi

echo "==> Successfully generated plugins registry: ${OUTPUT_PATH} (channel=${CHANNEL})"
