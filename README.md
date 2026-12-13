# TailClip

Native clipboard, image, and file sync between **macOS** (`TailClip.app` / `tailclip`) and **Android** (`TailClip` / `TailClip+`) directly over your private **Tailscale** network. Zero cloud, zero external servers.

> **Prerequisite:** Install [Tailscale](https://tailscale.com) on both your Mac and Android device and sign into the same tailnet.

---

## Showcase



https://github.com/user-attachments/assets/58f63f70-9884-452f-964d-4e9faab745be



---

## Installation

Download the latest release from [GitHub Releases](https://github.com/mugunth13labs/TailClip/releases/latest).

### macOS (`macOS 14+`)

**Option 1 — DMG (Recommended)**
1. Download `TailClip.dmg` from [Releases](https://github.com/mugunth13labs/TailClip/releases/latest).
2. Open the DMG and drag **TailClip.app** into **Applications**.
3. Launch **TailClip** — the `C.` icon appears in your Menu Bar (zero Accessibility permissions required).
   - *First-launch Gatekeeper warning:* Because the DMG is not notarized with a paid Apple Developer ID, run `xattr -cr /Applications/TailClip.app` (or click **Open Anyway** in **System Settings → Privacy & Security**).

**Option 2 — Homebrew**
```bash
brew install --HEAD mugunth13labs/tap/tailclip
```

---

### Android (`Android 8.0+ / minSdk 26`)

Both editions use distinct package IDs and can be installed side-by-side:

| Edition | APK | Accessibility Permission | How You Send from Android |
|---|---|---|---|
| **TailClip** | `tailclip-standard-release.apk` | None | `SendToMac` text selection menu, Android Share sheet, 1-tap button, Quick Settings tile |
| **TailClip+** | `tailclip-full-release.apk` | Optional (Auto-Copy) | Everything in **TailClip** + automatic background Copy → Mac sync |

#### Step-by-Step: Installing `TailClip` (`tailclip-standard-release.apk`)

1. Download `tailclip-standard-release.apk` from [Releases](https://github.com/mugunth13labs/TailClip/releases/latest) on your Android device.
2. Tap the APK to install. If prompted, enable **Install unknown apps** for your browser or file manager.
   - *Samsung One UI 6+:* If blocked, temporarily disable **Settings → Security and privacy → Auto Blocker**, install, then re-enable it.
   - *Google Play Protect:* When prompted, it is completely fine to tap **Scan app** before installing for an error-free install.
3. Open **TailClip** and verify the **Tailscale VPN** row shows connected.
4. On your Mac, click the `C.` Menu Bar icon → **Show Pairing QR…** (or run `tailclip pair`).
5. In **TailClip** on Android, tap **Scan Pairing QR** (uses Google Code Scanner; zero camera permission required).
6. Grant **Notifications** (Android 13+) and set **Battery → Unrestricted** so background sync stays connected.

#### Step-by-Step: Installing `TailClip+` (`tailclip-full-release.apk`)

1. Before installing, explicitly pause **Google Play Protect** (**Play Store → Profile icon → Play Protect → Settings ⚙️ → turn off "Scan apps with Play Protect"**) so Android allows enabling Accessibility settings.
2. Download and install `tailclip-full-release.apk` from [Releases](https://github.com/mugunth13labs/TailClip/releases/latest) *(on Samsung One UI 6+, temporarily disable **Auto Blocker** if blocked)*.
3. Open **TailClip+**, pair via **Scan Pairing QR**, and grant **Notifications** + **Battery → Unrestricted**.
4. *(Android 13–15)* Go to **Settings → Apps → TailClip+ → `⋮` (top-right) → Allow restricted settings**.
5. Go to **Settings → Accessibility → Installed apps → TailClip+** and enable it to activate automatic Copy → Mac sync.

---

## Everyday Usage

- **Mac → Android Text:** Press `⌘C` on any text (`< 256 KB`) — pushes instantly to Android clipboard over WebSocket.
- **Mac → Android Images & Files:** Press `⌘C` in Finder — TailClip's Menu Bar popover appears with preview, target device picker (`All Devices` or specific phone + free space readout), and **Send**.
- **Android → Mac Files:** Select files/photos → **Share → TailClip / TailClip+** — streams straight to `~/Downloads/` and places the file URL on your Mac pasteboard.
- **Android → Mac 2FA / Text:** Highlight any code or text → tap **SendToMac** → press `⌘V` on your Mac.

---

## CLI (`tailclip`)

```bash
tailclip up              # Start background daemon and print status
tailclip down            # Stop daemon
tailclip status          # Show bind/port, pause state, connected Android devices
tailclip pair            # Print pairing URI and terminal QR code
tailclip pair --rotate   # Rotate 256-bit Bearer token and print new QR code
tailclip pause           # Pause outbound Mac clipboard sync
tailclip resume          # Resume outbound Mac clipboard sync
tailclip toggle          # Toggle pause state
tailclip daemon          # Run foreground LSUIElement agent
```

---

## Architecture

Single-port server (`9913`) bound strictly to your host's active Tailscale IPv4 (`100.64.0.0/10` + MagicDNS). See [`PROTOCOL.md`](PROTOCOL.md) for the wire spec.

- `GET /health` — authenticated daemon status (`paused`, `clients`, `host`).
- `GET /ws` — RFC 6455 WebSocket with 30s keepalive for `< 256 KB` text sync, `device_info` free space, and transfer offers.
- `GET /transfer/<id>` — Mac → Android 64 KB chunked download with `StatFs` `size + 50 MB` preflight and 120s idle TTL.
- `POST /clip` — Android → Mac 64 KB chunked upload with `Expect: 100-continue`, `Content-Length + 50 MB` preflight (`HTTP 507`), and atomic `.tmp-<uuid>` cleanup.
- **Auth:** 256-bit Bearer token stored at `<TAILCLIP_HOME>/token` (`0600`) on macOS and encrypted via Android Keystore (`AES/GCM/NoPadding`) + Jetpack `DataStore` on Android.
- **Destinations:**
  - macOS: text (`<= 1 MB`) → pasteboard; images → pasteboard + `~/Downloads/`; files → `~/Downloads/` + file URL on pasteboard.
  - Android: text → clipboard; images → `MediaStore` (`Pictures/TailClip`); files → `Downloads/TailClip`.

---

## Build From Source

### macOS (Swift, zero third-party dependencies)

```bash
./scripts/bundle-app.sh   # Build release binary + build/TailClip.app
./scripts/build-dmg.sh    # Package build/TailClip.dmg
cd macos && swift test    # Run unit tests
```

### Android (JDK 17+, Android SDK 35)

```bash
cd android
./gradlew testFullDebugUnitTest testStandardDebugUnitTest
./gradlew assembleFullRelease assembleStandardRelease
```

Optional signing env vars: `TAILCLIP_KEYSTORE_PATH`, `TAILCLIP_KEYSTORE_TYPE` (default `PKCS12`), `TAILCLIP_KEYSTORE_PASSWORD`, `TAILCLIP_KEY_ALIAS`, `TAILCLIP_KEY_PASSWORD` (falls back to `android/app/debug.keystore`).

### Environment Overrides

| Variable | Purpose | Default |
|---|---|---|
| `TAILCLIP_HOME` | Directory for `token`, `config.json`, `control.sock`, `daemon.log` | `~/Library/Application Support/tailclip` |
| `TAILCLIP_DOWNLOADS` | Directory for received files and temp files | `~/Downloads` |
| `TAILCLIP_BIND` | Explicit IPv4 bind override (e.g. `127.0.0.1`) | Active Tailscale IPv4 |
| `TAILCLIP_PORT` | TCP listen port (`0` = ephemeral) | `9913` |
