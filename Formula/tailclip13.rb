class Tailclip13 < Formula
  desc "Ultra-lean native clipboard, image, and file sync between macOS and Android over Tailscale"
  homepage "https://github.com/mugunth13labs/tailclip13"
  head "https://github.com/mugunth13labs/tailclip13.git", branch: "main"
  license "MIT"

  depends_on macos: :sonoma

  def install
    built_binary = nil

    cd "macos" do
      system "swift", "build", "-c", "release", "--disable-sandbox"
      bin_dir = Utils.safe_popen_read(
        "swift", "build", "-c", "release", "--disable-sandbox", "--show-bin-path"
      ).strip
      built_binary = Pathname.new(bin_dir)/"TailClip13"
    end

    base_png = buildpath/"AppIcon-1024.png"
    iconset_dir = buildpath/"AppIcon.iconset"
    icns_file = buildpath/"AppIcon.icns"
    iconset_dir.mkpath

    icon_script = buildpath/"generate_icon.py"
    icon_script.write <<~PYEOF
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
          return math.hypot(ox, oy) + min(max(dx, dy), 0.0) - r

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
          row[0] = 0
          py = y + 0.5
          ty = y / float(SIZE - 1)
          for x in range(SIZE):
              px = x + 0.5
              tx = x / float(SIZE - 1)
              d_bg = sd_round_rect(px, py, cx, cy, 412.0, 412.0, 184.0)
              bg_cov = clamp(0.5 - d_bg)
              r = g = b = a = 0.0
              if bg_cov > 0.0:
                  t = clamp(0.65 * ty + 0.35 * tx)
                  bg_r = 22.0 * (1.0 - t) + 14.0 * t
                  bg_g = 36.0 * (1.0 - t) + 72.0 * t
                  bg_b = 64.0 * (1.0 - t) + 116.0 * t
                  r, g, b, a = bg_r, bg_g, bg_b, bg_cov

                  d_board = sd_round_rect(px, py, cx, 550.0, 212.0, 260.0, 44.0)
                  board_cov = clamp(0.5 - d_board)
                  if board_cov > 0.0:
                      r, g, b, a = blend(r, g, b, a, 245.0, 249.0, 255.0, board_cov)
                      d_paper = sd_round_rect(px, py, cx, 566.0, 168.0, 206.0, 26.0)
                      paper_cov = clamp(0.5 - d_paper)
                      if paper_cov > 0.0:
                          r, g, b, a = blend(r, g, b, a, 224.0, 236.0, 248.0, paper_cov)
                          for line_y, line_hw in ((470.0, 108.0), (545.0, 108.0), (620.0, 74.0)):
                              line_cx = cx if line_hw > 90.0 else (cx - 34.0)
                              d_line = sd_round_rect(px, py, line_cx, line_y, line_hw, 15.0, 15.0)
                              line_cov = clamp(0.5 - d_line)
                              if line_cov > 0.0:
                                  r, g, b, a = blend(r, g, b, a, 38.0, 128.0, 200.0, line_cov)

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

                  d_badge = math.hypot(px - 708.0, py - 716.0) - 96.0
                  badge_cov = clamp(0.5 - d_badge)
                  if badge_cov > 0.0:
                      r, g, b, a = blend(r, g, b, a, 248.0, 251.0, 255.0, badge_cov)
                      d_core = math.hypot(px - 708.0, py - 716.0) - 78.0
                      core_cov = clamp(0.5 - d_core)
                      if core_cov > 0.0:
                          r, g, b, a = blend(r, g, b, a, 14.0, 165.0, 233.0, core_cov)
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

      def chunk(tag, data):
          return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)

      png = bytearray(b"\\x89PNG\\r\\n\\x1a\\n")
      png += chunk(b"IHDR", struct.pack(">IIBBBBB", SIZE, SIZE, 8, 6, 0, 0, 0))
      png += chunk(b"IDAT", zlib.compress(b"".join(rows), level=6))
      png += chunk(b"IEND", b"")

      with open(out_path, "wb") as f:
          f.write(png)
    PYEOF

    system "/usr/bin/python3", icon_script, base_png

    [
      [16, "icon_16x16.png"],
      [32, "icon_16x16@2x.png"],
      [32, "icon_32x32.png"],
      [64, "icon_32x32@2x.png"],
      [128, "icon_128x128.png"],
      [256, "icon_128x128@2x.png"],
      [256, "icon_256x256.png"],
      [512, "icon_256x256@2x.png"],
      [512, "icon_512x512.png"],
    ].each do |px, name|
      system "/usr/bin/sips", "-z", px.to_s, px.to_s, base_png, "--out", iconset_dir/name
    end
    cp base_png, iconset_dir/"icon_512x512@2x.png"

    unless system("/usr/bin/iconutil", "-c", "icns", iconset_dir, "-o", icns_file)
      icns_pack = buildpath/"pack_icns.py"
      icns_pack.write <<~PYEOF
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
      system "/usr/bin/python3", icns_pack, iconset_dir, icns_file
      rm_rf icns_pack
    end
    rm_rf [iconset_dir, base_png, icon_script]

    app_dir = prefix/"TailClip13.app"
    (app_dir/"Contents/MacOS").mkpath
    (app_dir/"Contents/Resources").mkpath

    cp built_binary, app_dir/"Contents/MacOS/TailClip13"
    chmod 0755, app_dir/"Contents/MacOS/TailClip13"
    cp "macos/Resources/Info.plist", app_dir/"Contents/Info.plist"
    chmod 0644, app_dir/"Contents/Info.plist"
    cp icns_file, app_dir/"Contents/Resources/AppIcon.icns"
    chmod 0644, app_dir/"Contents/Resources/AppIcon.icns"

    bin.install_symlink prefix/"TailClip13.app/Contents/MacOS/TailClip13" => "tailclip13"
  end

  service do
    run [opt_prefix/"TailClip13.app/Contents/MacOS/TailClip13", "daemon"]
    keep_alive true
    process_type :interactive
    log_path var/"log/tailclip13.log"
    error_log_path var/"log/tailclip13.err.log"
  end

  test do
    assert_predicate prefix/"TailClip13.app/Contents/Info.plist", :exist?
    assert_predicate prefix/"TailClip13.app/Contents/Resources/AppIcon.icns", :exist?
    assert_predicate bin/"tailclip13", :executable?
  end
end
