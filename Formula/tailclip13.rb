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

    base_png = Pathname.new(Dir.pwd)/"macos/Resources/AppIcon.png"
    iconset_dir = buildpath/"AppIcon.iconset"
    icns_file = buildpath/"AppIcon.icns"
    iconset_dir.mkpath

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
    rm_rf iconset_dir

    app_dir = prefix/"TailClip13.app"
    (app_dir/"Contents/MacOS").mkpath
    (app_dir/"Contents/Resources").mkpath

    cp built_binary, app_dir/"Contents/MacOS/TailClip13"
    chmod 0755, app_dir/"Contents/MacOS/TailClip13"
    cp "macos/Resources/Info.plist", app_dir/"Contents/Info.plist"
    chmod 0644, app_dir/"Contents/Info.plist"
    cp icns_file, app_dir/"Contents/Resources/AppIcon.icns"
    chmod 0644, app_dir/"Contents/Resources/AppIcon.icns"
    cp "macos/Resources/MenuBarIcon.png", app_dir/"Contents/Resources/MenuBarIcon.png"
    cp "macos/Resources/MenuBarIcon@2x.png", app_dir/"Contents/Resources/MenuBarIcon@2x.png"
    cp "macos/Resources/MenuBarIconPaused.png", app_dir/"Contents/Resources/MenuBarIconPaused.png"
    cp "macos/Resources/MenuBarIconPaused@2x.png", app_dir/"Contents/Resources/MenuBarIconPaused@2x.png"
    chmod 0644, app_dir/"Contents/Resources/MenuBarIcon.png"
    chmod 0644, app_dir/"Contents/Resources/MenuBarIcon@2x.png"
    chmod 0644, app_dir/"Contents/Resources/MenuBarIconPaused.png"
    chmod 0644, app_dir/"Contents/Resources/MenuBarIconPaused@2x.png"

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
    assert_predicate prefix/"TailClip13.app/Contents/Resources/MenuBarIcon@2x.png", :exist?
    assert_predicate prefix/"TailClip13.app/Contents/Resources/MenuBarIconPaused@2x.png", :exist?
    assert_predicate bin/"tailclip13", :executable?
  end
end
