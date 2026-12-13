# TailClip

> **Prerequisite — Tailscale Required:** TailClip communicates exclusively over your private **Tailscale** network. Before using TailClip, install Tailscale on **both your Mac and your Android device** and sign into the **same Tailscale network (tailnet)**.

Ultra-lean, native clipboard, image, and file sync connecting **macOS** (`TailClip.app` / `tailclip`) and **Android** (`TailClip` / `TailClip+`) directly over your existing **Tailscale** network.

Repository: [`https://github.com/mugunth13labs/TailClip`](https://github.com/mugunth13labs/TailClip)

---

## Architecture

TailClip reuses your host's active Tailscale interface (`100.64.0.0/10` + MagicDNS) with zero external device registries or duplicate `tsnet` nodes. See [`PROTOCOL.md`](PROTOCOL.md) for the full wire specification.

- **Single-Port Server (`9913`):** One `NWListener` demultiplexes HTTP/1.1 routes and RFC 6455 WebSockets:
  - `GET /health` — authenticated daemon status (`paused`, `clients`, `host`).
  - `GET /ws` — RFC 6455 UTF-8 text frames (`OPCODE 0x1`) with 30s Ping/Pong keepalive for instant `< 256 KB` clipboard text push, `device_info` (`StatFs` free space), `image`/`file` offers, and `transfer_rejected`.
  - `GET /transfer/<id>` — Mac → Android 64 KB chunked streaming download with mandatory `Content-Length`, `StatFs` `size + 50 MB` preflight, and multi-device `All (N)` pinning until every target finishes, rejects, disconnects, or hits the 120s idle TTL.
  - `POST /clip` — Android → Mac 64 KB chunked streaming upload with `Expect: 100-continue`, Mac `Content-Length + 50 MB` preflight (`HTTP 507 Insufficient Storage`), and immediate `.tmp-<uuid>` cleanup on cancel/disconnect.
- **Auth & QR Pairing:** 256-bit Bearer token stored at `<TAILCLIP_HOME>/token` (`0600`) on macOS and encrypted via Android Keystore (`AES/GCM/NoPadding`) + Jetpack `DataStore` on Android. Scannable via:
  ```text
  tailclip://pair?host=<magicdns-or-ip>&port=9913&token=<64-hex>&name=<url-encoded-mac-name>
  ```
- **Local IPC:** `tailclip` CLI talks to the running daemon over `<TAILCLIP_HOME>/control.sock` (`0600`).

---

## macOS App, Menu Bar, Unified Popover & CLI (`macos/`)

Zero third-party Swift dependencies (macOS 14+, Apple frameworks only: `AppKit`, `Network`, `CryptoKit`, `CoreImage`, `UniformTypeIdentifiers`, `LSUIElement=true`), requiring zero Accessibility permissions on macOS.

### Build & Run (Dev)

```bash
cd macos
swift build
```

### CLI Commands (`tailclip`)

```bash
tailclip up              # Start background daemon if not running & print status
tailclip down            # Gracefully stop the daemon
tailclip status          # Show bind/port, pause state, and connected Android devices
tailclip pair            # Print pairing URI & UTF-8 terminal QR code
tailclip pair --rotate   # Rotate 256-bit Bearer token and print new QR code
tailclip pause           # Pause outbound Mac clipboard sync
tailclip resume          # Resume outbound Mac clipboard sync
tailclip toggle          # Toggle pause state
tailclip daemon          # Run foreground LSUIElement agent (used by .app / Homebrew service)
```

### Menu Bar & Unified `NSPopover`

- **Menu Bar (`C.` icon, `NSMenu`):** Shows Tailscale/connection status (including a clear `"Tailscale required — connect this Mac to Tailscale"` notice whenever Tailscale is disconnected), current RAM usage (updated every 13s), connected Android devices with free storage space, Pause/Resume toggle, **Show Pairing QR…**, Open Downloads, and Quit.
- **Unified `NSPopover` (anchored to the Menu Bar `C.` icon):** Handles all interactive states in one native macOS popover:
  1. **Confirm Send** (~6s auto-dismiss, pausing on mouse hover or while the destination dropdown / `NSMenu` is open): displays a rounded preview thumbnail + filename + size, a full-width `"To:"` `NSPopUpButton` device dropdown (`All Devices (N)` plus each connected Android device, with free-space readout / orange low-space warning and remembered target), and **Dismiss** / primary **Send** buttons with a native `NSAnimationContext` send transition.
  2. **Live Progress** (`↑ Sending` / `↓ Receiving` at ~10 Hz with `%`, `MB / Total MB`, and Cancel; remains open until completion or cancellation).
  3. **Done / Error Toast** (auto-closes cleanly after ~2.5s).
  4. **Pairing QR** (`210x210` `CoreImage` QR code, selectable monospaced URI, Copy Pairing URI, Rotate Token, and `"Both devices must be on the same Tailscale network"` footer).
- **Inbound Destinations on Mac:**
  - Plain text (`<= 1 MB`) → macOS pasteboard
  - Images → macOS pasteboard **and** saved to `~/Downloads/` (preserving original filename)
  - Files / large text → `~/Downloads/` (preserving original filename) + file URL on pasteboard

---

## Packaging (`scripts/` & `Formula/`)

All local packaging artifacts are written strictly to the gitignored repo-local `build/` directory.

```bash
# 1. Build release binary + AppIcon.icns + build/TailClip.app
./scripts/bundle-app.sh

# 2. Package build/TailClip.app + /Applications symlink into build/TailClip.dmg
./scripts/build-dmg.sh
```

### Homebrew Formula (`Formula/tailclip.rb`)

Builds `TailClip.app` from source (`swift build -c release --disable-sandbox`), installs it into `prefix`, symlinks `bin/tailclip`, and defines a `service` block with `process_type :interactive` so `launchd` runs inside the `Aqua` GUI session with `NSApplication`, `NSPasteboard`, and `NSPopover` access.

```bash
# Install via Homebrew
brew install --HEAD mugunth13labs/tap/tailclip

# Or install directly from the local formula
brew install --HEAD ./Formula/tailclip.rb

# Validate Formula syntax read-only
ruby -c Formula/tailclip.rb
```

---

## Android Client (`android/`)

Lean Kotlin Android client (`minSdk 26`, `targetSdk 35`) styled in a monochrome Samsung One UI aesthetic (Light + Pure AMOLED Black Dark) with collapsible Connection & Pairing details, Recent Activity logs, and a Quick Setup bottom sheet (`?` button in the top bar):

- **Dependencies:** OkHttp, Google Code Scanner (`play-services-code-scanner`, zero camera permission), Kotlin Coroutines, `androidx.dynamicanimation`, and Jetpack `DataStore` + Android Keystore `AES/GCM/NoPadding` (no deprecated `EncryptedSharedPreferences`).
- **Two Side-by-Side Editions (`TailClip` vs `TailClip+`):** Both editions use distinct `applicationId`s so they can be installed side-by-side on the same device:
  - **`TailClip`** (`standard` flavor, `com.mugunth13labs.tailclip`, `tailclip-standard-release.apk`): Zero Accessibility permissions (`ClipboardAccessibilityService` and `BIND_ACCESSIBILITY_SERVICE` omitted). Send text from any app via the **"SendToMac"** text selection context menu (`ACTION_PROCESS_TEXT`), plus Android's **Share** menu, 1-tap **Send Clipboard Now** button, and Quick Settings tile.
  - **`TailClip+`** (`full` flavor, `com.mugunth13labs.tailclip.full`, `tailclip-full-release.apk`): Everything in `TailClip` (including **"SendToMac"**) plus `ClipboardAccessibilityService` for automatic Copy → Mac sync for advanced users.
- **Quick Setup & Pairing:** Open the **Quick Setup** sheet (`?`) anytime or pair right from the main screen:
  1. **Tailscale VPN:** Live `TRANSPORT_VPN` status row with 1-tap shortcut to open Tailscale.
  2. **Pair with Your Mac:** 1-tap **Scan Pairing QR** (zero camera permission) or **Enter Details Manually** in the Connection & Pairing accordion.
  3. **Permissions & Auto-Copy:** Quick shortcuts for **Notifications** (`POST_NOTIFICATIONS` on Android 13+), **Unrestricted Battery**, and (`TailClip+` only) the 2-step **Restricted Settings + Accessibility** guide.
- **Sideloading Note (Samsung Auto Blocker & Google Play Protect):**
  - On Samsung Galaxy devices (One UI 6+), **Auto Blocker** can prevent APK sideloading or Restricted Settings access until temporarily disabled or allowed.
  - On Android 13–15, **Google Play Protect** may prompt a one-time scan when sideloading, and enabling Auto-Copy in **`TailClip+`** (`tailclip-full-release.apk`) requires one-time **Allow restricted settings** (App Info → `⋮` top-right). Prefer zero Accessibility permissions? Install **`TailClip`** (`tailclip-standard-release.apk`).
- **Background, Share & Destinations:** `SyncService` (`foregroundServiceType="dataSync"`) maintains the auto-reconnecting WebSocket and ongoing progress notifications (`%`, `MB / Total MB`, Cancel). `ProcessTextActivity` handles `ACTION_PROCESS_TEXT` (`SendToMac`) for instant selected-text sending, and `ShareActivity` handles `ACTION_SEND` / `ACTION_SEND_MULTIPLE` (`text/*`, `image/*`, `*/*`). Legacy `WRITE_EXTERNAL_STORAGE` is removed; destinations use Android clipboard, `MediaStore` (`Pictures/TailClip`), and `Downloads/TailClip`.
- **Network Security Config (`network_security_config.xml`):** Replaces global `usesCleartextTraffic="true"` with `android:networkSecurityConfig="@xml/network_security_config"`, explicitly allowing `*.ts.net` MagicDNS and pairing `<base-config cleartextTrafficPermitted="true">` because Android's `<domain-config>` XML does not support CIDR blocks (`100.64.0.0/10`) or wildcard IPs (`100.*`) for raw Tailscale IPv4 (`100.x.y.z`) HTTP/WS connections.

### Build, Test & Release Signing

Requires **JDK 17+** and **Android SDK 35** (`ANDROID_HOME` configured):

```bash
cd android
./gradlew testFullDebugUnitTest testStandardDebugUnitTest
./gradlew assembleFullRelease assembleStandardRelease
```

Release builds (`isDebuggable = false`, R8 `isMinifyEnabled = true`, `isShrinkResources = true`) read optional signing environment variables (`TAILCLIP_KEYSTORE_PATH`, `TAILCLIP_KEYSTORE_TYPE` defaulting to `PKCS12`, `TAILCLIP_KEYSTORE_PASSWORD`, `TAILCLIP_KEY_ALIAS`, `TAILCLIP_KEY_PASSWORD`) and fall back cleanly to `android/app/debug.keystore` when unset.

See [`android/README.md`](android/README.md) for full Android setup, edition comparison, and CI artifact outputs.

---

## Environment Overrides & Isolated Testing

All runtime paths and bindings are injectable so tests run with zero side effects on your host Mac:

| Variable | Purpose | Default |
|---|---|---|
| `TAILCLIP_HOME` | Directory for `token`, `config.json`, `control.sock`, `daemon.log` | `~/Library/Application Support/tailclip` |
| `TAILCLIP_DOWNLOADS` | Directory for received files and `.tmp-<uuid>` temps | `~/Downloads` |
| `TAILCLIP_BIND` | Explicit IPv4 bind override (e.g. `127.0.0.1` for tests) | Active `100.64.0.0/10` Tailscale IPv4 |
| `TAILCLIP_PORT` | TCP listen port (`0` = ephemeral port) | `9913` |

### Verification Commands

```bash
# macOS unit tests (uses MockPasteboardProvider + mktemp -d + 127.0.0.1:0)
cd macos && swift test

# Shell & Homebrew syntax checks
bash -n scripts/bundle-app.sh scripts/build-dmg.sh
ruby -c Formula/tailclip.rb
```
