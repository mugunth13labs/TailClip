#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

MACOS_DIR="${REPO_ROOT}/macos"
BUILD_DIR="${REPO_ROOT}/build"
APP_BUNDLE="${BUILD_DIR}/TailClip13.app"
CONTENTS_DIR="${APP_BUNDLE}/Contents"
MACOS_BIN_DIR="${CONTENTS_DIR}/MacOS"
RESOURCES_DIR="${CONTENTS_DIR}/Resources"
INFO_PLIST_SRC="${MACOS_DIR}/Resources/Info.plist"
ICONSET_DIR="${BUILD_DIR}/AppIcon.iconset"
BASE_ICON_PNG="${BUILD_DIR}/AppIcon-1024.png"

cleanup() {
  rm -rf "${ICONSET_DIR}" "${BASE_ICON_PNG}"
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

echo "==> Building TailClip13 release binary..."
pushd "${MACOS_DIR}" >/dev/null
swift build -c release --disable-sandbox
BIN_DIR="$(swift build -c release --disable-sandbox --show-bin-path)"
popd >/dev/null

BUILT_BIN="${BIN_DIR}/TailClip13"
if [[ ! -x "${BUILT_BIN}" ]]; then
  echo "Error: Release binary not found at ${BUILT_BIN}" >&2
  exit 1
fi

echo "==> Generating AppIcon.icns..."
mkdir -p "${BUILD_DIR}"
rm -rf "${ICONSET_DIR}" "${BASE_ICON_PNG}"
mkdir -p "${ICONSET_DIR}"

python3 - "${BASE_ICON_PNG}" <<'PYEOF'
import math
import struct
import sys
import zlib

out_path = sys.argv[1]
SIZE = 1024

def clamp(x, lo=0.0, hi=1.0):
    return lo if x < lo else (hi if x > hi else x)

def sd_round_rect(px, py, cx, cy, hw, hh, r):
    dx = abs(px - cx) - (hw - r)
    dy = abs(py - cy) - (hh - r)
    ox = dx if dx > 0.0 else 0.0
    oy = dy if dy > 0.0 else 0.0
    outside = math.hypot(ox, oy)
    inside = min(max(dx, dy), 0.0)
    return outside + inside - r

def blend(dst_r, dst_g, dst_b, dst_a, src_r, src_g, src_b, src_a):
    if src_a <= 0.0:
        return dst_r, dst_g, dst_b, dst_a
    if src_a >= 1.0 and dst_a >= 1.0:
        return src_r, src_g, src_b, 1.0
    out_a = src_a + dst_a * (1.0 - src_a)
    if out_a <= 1e-6:
        return 0.0, 0.0, 0.0, 0.0
    out_r = (src_r * src_a + dst_r * dst_a * (1.0 - src_a)) / out_a
    out_g = (src_g * src_a + dst_g * dst_a * (1.0 - src_a)) / out_a
    out_b = (src_b * src_a + dst_b * dst_a * (1.0 - src_a)) / out_a
    return out_r, out_g, out_b, out_a

rows = []
cx = SIZE * 0.5
cy = SIZE * 0.5

for y in range(SIZE):
    row = bytearray(1 + SIZE * 4)
    row[0] = 0  # filter type 0
    py = y + 0.5
    ty = y / float(SIZE - 1)

    for x in range(SIZE):
        px = x + 0.5
        tx = x / float(SIZE - 1)

        # Outer squircle background (macOS icon margin ~100px each side -> 824x824)
        d_bg = sd_round_rect(px, py, cx, cy, 412.0, 412.0, 184.0)
        bg_cov = clamp(0.5 - d_bg)

        r = g = b = a = 0.0
        if bg_cov > 0.0:
            # Deep slate-navy to cyan-indigo subtle gradient
            t = clamp(0.65 * ty + 0.35 * tx)
            bg_r = 22.0 * (1.0 - t) + 14.0 * t
            bg_g = 36.0 * (1.0 - t) + 72.0 * t
            bg_b = 64.0 * (1.0 - t) + 116.0 * t

            # Subtle inner top-edge highlight
            if d_bg > -8.0:
                rim = clamp((d_bg + 8.0) / 8.0) * (1.0 - ty) * 0.22
                bg_r += (180.0 - bg_r) * rim
                bg_g += (225.0 - bg_g) * rim
                bg_b += (255.0 - bg_b) * rim

            r, g, b, a = bg_r, bg_g, bg_b, bg_cov

            # Clipboard board outer shape
            d_board = sd_round_rect(px, py, cx, 550.0, 212.0, 260.0, 44.0)
            board_cov = clamp(0.5 - d_board)
            if board_cov > 0.0:
                # Board fill (crisp light slate-white)
                r, g, b, a = blend(r, g, b, a, 245.0, 249.0, 255.0, board_cov)

                # Inner recessed paper area
                d_paper = sd_round_rect(px, py, cx, 566.0, 168.0, 206.0, 26.0)
                paper_cov = clamp(0.5 - d_paper)
                if paper_cov > 0.0:
                    r, g, b, a = blend(r, g, b, a, 224.0, 236.0, 248.0, paper_cov)

                    # Three crisp content lines on the clipboard page
                    for line_y, line_hw in ((470.0, 108.0), (545.0, 108.0), (620.0, 74.0)):
                        line_cx = cx if line_hw > 90.0 else (cx - 34.0)
                        d_line = sd_round_rect(px, py, line_cx, line_y, line_hw, 15.0, 15.0)
                        line_cov = clamp(0.5 - d_line)
                        if line_cov > 0.0:
                            r, g, b, a = blend(r, g, b, a, 38.0, 128.0, 200.0, line_cov)

            # Top clipboard clasp collar (dark cutout shadow + sky-cyan clip)
            d_collar = sd_round_rect(px, py, cx, 294.0, 108.0, 46.0, 22.0)
            collar_cov = clamp(0.5 - d_collar)
            if collar_cov > 0.0:
                r, g, b, a = blend(r, g, b, a, 15.0, 32.0, 58.0, collar_cov * 0.45)

            d_clip = sd_round_rect(px, py, cx, 286.0, 96.0, 36.0, 18.0)
            clip_cov = clamp(0.5 - d_clip)
            if clip_cov > 0.0:
                r, g, b, a = blend(r, g, b, a, 56.0, 189.0, 248.0, clip_cov)

            d_ring = sd_round_rect(px, py, cx, 250.0, 40.0, 26.0, 22.0)
            ring_cov = clamp(0.5 - d_ring)
            if ring_cov > 0.0:
                r, g, b, a = blend(r, g, b, a, 56.0, 189.0, 248.0, ring_cov)
                d_hole = sd_round_rect(px, py, cx, 250.0, 18.0, 11.0, 10.0)
                hole_cov = clamp(0.5 - d_hole)
                if hole_cov > 0.0:
                    r, g, b, a = blend(r, g, b, a, 18.0, 48.0, 82.0, hole_cov)

            # Bottom-right sync badge pill
            d_badge = math.hypot(px - 708.0, py - 716.0) - 96.0
            badge_cov = clamp(0.5 - d_badge)
            if badge_cov > 0.0:
                # White outer ring + emerald/cyan core
                r, g, b, a = blend(r, g, b, a, 248.0, 251.0, 255.0, badge_cov)
                d_core = math.hypot(px - 708.0, py - 716.0) - 78.0
                core_cov = clamp(0.5 - d_core)
                if core_cov > 0.0:
                    r, g, b, a = blend(r, g, b, a, 14.0, 165.0, 233.0, core_cov)
                    # Two subtle horizontal transfer arrows / bars inside badge
                    d_arr1 = sd_round_rect(px, py, 708.0, 694.0, 36.0, 8.0, 8.0)
                    d_arr2 = sd_round_rect(px, py, 708.0, 738.0, 36.0, 8.0, 8.0)
                    arr_cov = max(clamp(0.5 - d_arr1), clamp(0.5 - d_arr2))
                    if arr_cov > 0.0:
                        r, g, b, a = blend(r, g, b, a, 255.0, 255.0, 255.0, arr_cov)

        idx = 1 + x * 4
        row[idx] = int(clamp(r / 255.0) * 255.0 + 0.5)
        row[idx + 1] = int(clamp(g / 255.0) * 255.0 + 0.5)
        row[idx + 2] = int(clamp(b / 255.0) * 255.0 + 0.5)
        row[idx + 3] = int(clamp(a) * 255.0 + 0.5)

    rows.append(bytes(row))

raw_data = b"".join(rows)

def chunk(tag, data):
    return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)

png = bytearray(b"\x89PNG\r\n\x1a\n")
png += chunk(b"IHDR", struct.pack(">IIBBBBB", SIZE, SIZE, 8, 6, 0, 0, 0))
png += chunk(b"IDAT", zlib.compress(raw_data, level=6))
png += chunk(b"IEND", b"")

with open(out_path, "wb") as f:
    f.write(png)
PYEOF

sips -z 16 16     "${BASE_ICON_PNG}" --out "${ICONSET_DIR}/icon_16x16.png" >/dev/null
sips -z 32 32     "${BASE_ICON_PNG}" --out "${ICONSET_DIR}/icon_16x16@2x.png" >/dev/null
sips -z 32 32     "${BASE_ICON_PNG}" --out "${ICONSET_DIR}/icon_32x32.png" >/dev/null
sips -z 64 64     "${BASE_ICON_PNG}" --out "${ICONSET_DIR}/icon_32x32@2x.png" >/dev/null
sips -z 128 128   "${BASE_ICON_PNG}" --out "${ICONSET_DIR}/icon_128x128.png" >/dev/null
sips -z 256 256   "${BASE_ICON_PNG}" --out "${ICONSET_DIR}/icon_128x128@2x.png" >/dev/null
sips -z 256 256   "${BASE_ICON_PNG}" --out "${ICONSET_DIR}/icon_256x256.png" >/dev/null
sips -z 512 512   "${BASE_ICON_PNG}" --out "${ICONSET_DIR}/icon_256x256@2x.png" >/dev/null
sips -z 512 512   "${BASE_ICON_PNG}" --out "${ICONSET_DIR}/icon_512x512.png" >/dev/null
cp "${BASE_ICON_PNG}" "${ICONSET_DIR}/icon_512x512@2x.png"

echo "==> Assembling ${APP_BUNDLE}..."
rm -rf "${APP_BUNDLE}"
mkdir -p "${MACOS_BIN_DIR}" "${RESOURCES_DIR}"

cp "${BUILT_BIN}" "${MACOS_BIN_DIR}/TailClip13"
cp "${INFO_PLIST_SRC}" "${CONTENTS_DIR}/Info.plist"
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

chmod 0755 "${APP_BUNDLE}" "${CONTENTS_DIR}" "${MACOS_BIN_DIR}" "${RESOURCES_DIR}" "${MACOS_BIN_DIR}/TailClip13"
chmod 0644 "${CONTENTS_DIR}/Info.plist" "${RESOURCES_DIR}/AppIcon.icns"

plutil -lint "${CONTENTS_DIR}/Info.plist"

BUNDLE_ID="$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "${CONTENTS_DIR}/Info.plist")"
LS_UI_ELEMENT="$(/usr/libexec/PlistBuddy -c "Print :LSUIElement" "${CONTENTS_DIR}/Info.plist")"

if [[ "${BUNDLE_ID}" != "com.mugunth13labs.tailclip13" ]]; then
  echo "Error: Unexpected CFBundleIdentifier '${BUNDLE_ID}' in Info.plist" >&2
  exit 1
fi

if [[ "${LS_UI_ELEMENT}" != "true" && "${LS_UI_ELEMENT}" != "1" ]]; then
  echo "Error: Expected LSUIElement=true in Info.plist, got '${LS_UI_ELEMENT}'" >&2
  exit 1
fi

echo "==> Bundled ${APP_BUNDLE} (${BUNDLE_ID}, LSUIElement=${LS_UI_ELEMENT})"
