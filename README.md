# TailClip

Native clipboard, image, and file sync between **macOS** (`TailClip.app` / `tailclip`) and **Android** (`TailClip`) directly over your private **Tailscale** network. Zero cloud, zero external servers.

> **Prerequisite:** Install [Tailscale](https://tailscale.com) on both your Mac and Android device and sign into the same tailnet.

---

## Showcase



https://github.com/user-attachments/assets/58f63f70-9884-452f-964d-4e9faab745be



---
# Installation

> [!IMPORTANT]
> **Before you begin (Required):**
> TailClip connects your devices over a free, private **Tailscale** network. Before installing TailClip:
> 1. Install Tailscale on your [Mac](https://tailscale.com/docs/install/mac) and [Android](https://tailscale.com/docs/install/android) device.
> 2. Sign in to **both** devices using the **same Google account** *(recommended for the fastest 1-click setup)*.
> 3. Make sure Tailscale is **connected / running** on both devices before proceeding.

---

## On your Mac

> [!NOTE]
> Requires **macOS 14 (Sonoma) or later** and **Tailscale** running on your Mac. No Accessibility permissions are required.

1. Download **`TailClip.dmg`** from the [Releases page](https://github.com/mugunth13labs/TailClip/releases/latest).
2. Double-click the downloaded file and drag **TailClip** into your **Applications** folder.
3. Open **TailClip** from your Applications folder (or via Spotlight). Look for the **`C.`** icon in your top Menu Bar.

> [!IMPORTANT]
> **If macOS blocks the app on first launch ("TailClip is damaged" or "Unidentified Developer"):**
> Because the app isn't notarized through a paid Apple Developer account, macOS may block it. To bypass this:
> 1. Open the **Terminal** app *(press `Cmd + Space`, type `Terminal`, and hit Enter)*.
> 2. Paste the following command and press **Enter**:
>    ```bash
>    xattr -cr /Applications/TailClip.app
>    ```
> 3. Launch **TailClip** again.

---

## On your Android

### How to Install the companion app: TailClip

> [!NOTE]
> **Zero Accessibility Services:** TailClip requires **zero Accessibility permissions**, meaning it works cleanly and safely alongside strict banking apps and enterprise mobile security policies.

#### Step 1: Temporarily pause Android’s app scanner
Android blocks background companion features on apps downloaded outside the Play Store unless you pause its scanner first.

1. Open the **Google Play Store** and tap your **profile picture** (top-right).
2. Tap **Play Protect** → **Settings** (gear icon ⚙️).
3. Turn **off** *"Scan apps with Play Protect"*.

> [!NOTE]
> **Additionally, for Samsung users:** Open your phone's **Settings** → **Security and privacy** → **Auto Blocker** and temporarily turn it **off**.

#### Step 2: Download and install the app
1. Download **`tailclip-release.apk`** from the [Releases page](https://github.com/mugunth13labs/TailClip/releases/latest).
2. Tap the downloaded file to install it.
3. If your phone asks for permission to install apps from your browser (e.g., Chrome), tap **Settings** and toggle **Allow from this source** on, then go back and tap **Install**.
<img width="960" height="540" alt="20261214_224253" src="https://github.com/user-attachments/assets/26ccf6ce-316f-42f7-b0c9-e3edb0843c52" />

> [!TIP]
> Once setup is complete, you can safely go back to the Play Store and turn **Play Protect** — and Samsung **Auto Blocker** — back on.

---

## After Installing on Both Devices

1. **Pair your devices:**
   * On your **Mac**, click the **`C.`** icon in the top Menu Bar to display your pairing QR code.
   * On your **Android**, open **TailClip**, tap **Scan Pairing QR**, and allow **Notifications**.

<img width="615" height="825" alt="20261214_225015" src="https://github.com/user-attachments/assets/6371d93b-0c8f-4b71-9557-745ac83d896a" />

2. **Keep sync running smoothly:**
   * Set battery usage to **Unrestricted** so Android doesn't close the app in the background *(usually found under **Settings → Apps → TailClip → Battery** or **App battery usage**)*.


<img width="960" height="540" alt="20261214_225558" src="https://github.com/user-attachments/assets/04825315-9e08-4aed-adf9-af333f520dad" />


> [!TIP]
> **Tadaa — You're done! 🎉** The friction is removed for good. Copy anything on your phone and it's instantly ready to paste on your Mac.


---

## Everyday Usage

TailClip operates with **zero Accessibility Services**, utilizing native Android interaction channels:
- **Mac → Android Text:** Press `⌘C` on any text (`< 256 KB`) — pushes instantly to Android clipboard over WebSocket.
- **Mac → Android Images & Files:** Press `⌘C` in Finder — TailClip's Menu Bar popover appears with preview, target device picker (`All Devices` or specific phone + free space readout), and **Send**.
- **Android → Mac Files & Images:** Select files/photos → **Share → TailClip** — streams straight to `~/Downloads/` and places the file URL on your Mac pasteboard.
- **Android → Mac Text / 2FA:** Highlight any text or code → tap **SendToMac** in the text-selection context menu (`ACTION_PROCESS_TEXT`), use the minimal persistent notification **"SendToMac"** button, then press `⌘V` on your Mac.
  
<img width="750" alt="Send to Mac in One Click feature drop" src="https://github.com/user-attachments/assets/1e69f4c4-f089-410b-9e93-e119441be2f9" />



---

## v2 Plugins & Native Finder File Explorer

TailClip v2 adds an optional, GitHub-verified plugin ecosystem — starting with the **File Explorer** plugin for browsing Android folders natively in macOS Finder over Tailscale (zero kernel extensions, zero FUSE).

- **1-Click Install from Menu Bar:** Open the TailClip Menu Bar (`C.`) → **`Plugins ▸ Install File Explorer`** to download, SHA-256 verify, and start the official plugin directly from GitHub Releases (supports `stable` and `dev` channels).
- **Android SAF Controls (Zero Extra Permissions):** On Android, pick only the folders you want to share via Android's Storage Access Framework (`SAF`) and toggle each share between **`Off`**, **`Read-Only`**, and **`Read-Write`** — no `MANAGE_EXTERNAL_STORAGE` or broad storage permissions required.
- **Automatic Finder Favorites Sidebar:** Mounted Android devices appear under `~/TailClip/<Device Name>` and are automatically pinned to your **Finder Favorites** sidebar while connected (and cleaned up on unmount/disconnect).
- **Plugin & Browse CLI:** Manage plugins or jump straight into Finder from your terminal with `tailclip plugin` and `tailclip browse`.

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

# v2 Plugins & Native Finder File Explorer
tailclip browse [device]                              # Mount & open connected Android device in Finder
tailclip plugin list                                  # List installed and available GitHub plugins
tailclip plugin install <id> [--channel stable|dev]   # Install a plugin from GitHub Releases
tailclip plugin update <id> [--channel stable|dev]    # Update an installed plugin from GitHub Releases
tailclip plugin enable <id>                           # Enable an installed plugin
tailclip plugin disable <id>                          # Disable an installed plugin
tailclip plugin remove <id>                           # Uninstall a plugin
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
./scripts/bundle-app.sh                        # Build release binary + build/TailClip.app
./scripts/build-dmg.sh                         # Package build/TailClip.dmg
./scripts/build-plugin-fs.sh --tag v2.0.0-dev.1 # Cross-compile File Explorer plugin + plugins-registry.json
cd macos && swift test                         # Run unit tests
```

### Android (JDK 17+, Android SDK 35)

```bash
cd android
./gradlew testDebugUnitTest
./gradlew assembleDebug
./gradlew assembleRelease
```

Optional signing env vars: `TAILCLIP_KEYSTORE_PATH`, `TAILCLIP_KEYSTORE_TYPE` (default `PKCS12`), `TAILCLIP_KEYSTORE_PASSWORD`, `TAILCLIP_KEY_ALIAS`, `TAILCLIP_KEY_PASSWORD` (falls back to `android/app/debug.keystore`).

### Environment Overrides

| Variable | Purpose | Default |
|---|---|---|
| `TAILCLIP_HOME` | Directory for `token`, `config.json`, `control.sock`, `daemon.log` | `~/Library/Application Support/tailclip` |
| `TAILCLIP_DOWNLOADS` | Directory for received files and temp files | `~/Downloads` |
| `TAILCLIP_BIND` | Explicit IPv4 bind override (e.g. `127.0.0.1`) | Active Tailscale IPv4 |
| `TAILCLIP_PORT` | TCP listen port (`0` = ephemeral) | `9913` |
