# TailClip13

Ultra-lean, native clipboard, image, and file sync connecting **macOS** (`TailClip13.app` / `tailclip13`) and **Android** (`com.mugunth13labs.tailclip13`) directly over your existing **Tailscale** network.

---

## Architecture

TailClip13 reuses your host's active Tailscale interface (`100.64.0.0/10` + MagicDNS) with zero external device registries or duplicate `tsnet` nodes. See [`PROTOCOL.md`](PROTOCOL.md) for the full wire specification.

- **Single-Port Server (`9913`):** One `NWListener` demultiplexes HTTP/1.1 routes and RFC 6455 WebSockets:
  - `GET /health` — authenticated daemon status (`paused`, `clients`, `host`).
  - `GET /ws` — RFC 6455 UTF-8 text frames (`OPCODE 0x1`) with 30s Ping/Pong keepalive for instant `< 256 KB` clipboard text push, `device_info` (`StatFs` free space), `image`/`file` offers, and `transfer_rejected`.
  - `GET /transfer/<id>` — Mac → Android 64 KB chunked streaming download with mandatory `Content-Length`, `StatFs` `size + 50 MB` preflight, and multi-device `All (N)` pinning until every target finishes, rejects, disconnects, or hits the 120s idle TTL.
  - `POST /clip` — Android → Mac 64 KB chunked streaming upload with `Expect: 100-continue`, Mac `Content-Length + 50 MB` preflight (`HTTP 507 Insufficient Storage`), and immediate `.tmp-<uuid>` cleanup on cancel/disconnect.
- **Auth & QR Pairing:** 256-bit Bearer token stored at `<TAILCLIP13_HOME>/token` (`0600`) on macOS and encrypted via Android Keystore (`AES/GCM/NoPadding`) + Jetpack `DataStore` on Android. Scannable via:
  ```text
  tailclip13://pair?host=<magicdns-or-ip>&port=9913&token=<64-hex>&name=<url-encoded-mac-name>
  ```
- **Local IPC:** `tailclip13` CLI talks to the running daemon over `<TAILCLIP13_HOME>/control.sock` (`0600`).

---

## macOS App, MenuBar, HUD & CLI (`macos/`)

Zero third-party Swift dependencies (macOS 14+, Apple frameworks only: `AppKit`, `Network`, `CryptoKit`, `CoreImage`, `Carbon`, `UniformTypeIdentifiers`, `LSUIElement=true`).

### Build & Run (Dev)

```bash
cd macos
swift build
```

### CLI Commands (`tailclip13`)

```bash
tailclip13 up              # Start background daemon if not running & print status
tailclip13 down            # Gracefully stop the daemon
tailclip13 status          # Show bind/port, pause state, and connected Android devices
tailclip13 pair            # Print pairing URI & UTF-8 terminal QR code
tailclip13 pair --rotate   # Rotate 256-bit Bearer token and print new QR code
tailclip13 pause           # Pause outbound Mac clipboard sync
tailclip13 resume          # Resume outbound Mac clipboard sync
tailclip13 toggle          # Toggle pause state
tailclip13 daemon          # Run foreground LSUIElement agent (used by .app / Homebrew service)
```

### Menu Bar & Transfer HUD

- **Menu Bar (`doc.on.clipboard`):** Shows Tailscale/connection status, current RAM usage (updated every 13s), connected Android devices, Pause/Resume toggle, `CoreImage` QR pairing popover, Open Downloads, and Quit.
- **Transfer HUD (`NSPanel`):** Non-activating frosted-glass overlay in the top-right corner with three states:
  1. **Confirm** (~5s auto-dismiss, pauses on hover/device cycling): shows preview/filename/size, `◀ Device ▶` / `All (N)` target chooser with low-space warning and last-target memory, plus global Carbon hotkeys requiring zero Accessibility permissions:
     - `⌃⇧Return` — Send
     - `⌃⇧←` / `⌃⇧→` — Cycle target device / `All (N)`
  2. **Live Progress** (`↑ Sending` / `↓ Receiving` at ~10 Hz with `%`, `MB / Total MB`, and Cancel).
  3. **Done / Error** (~2.5s toast).
- **Inbound Destinations on Mac:**
  - Plain text (`<= 1 MB`) → macOS pasteboard
  - Images → macOS pasteboard **and** saved to `~/Downloads/` (preserving original filename)
  - Files / large text → `~/Downloads/` (preserving original filename) + file URL on pasteboard

---

## Packaging (`scripts/` & `Formula/`)

All local packaging artifacts are written strictly to the gitignored repo-local `build/` directory.

```bash
# 1. Build release binary + procedural AppIcon.icns + build/TailClip13.app
./scripts/bundle-app.sh

# 2. Package build/TailClip13.app + /Applications symlink into build/TailClip13.dmg
./scripts/build-dmg.sh
```

### Homebrew Formula (`Formula/tailclip13.rb`)

Builds `TailClip13.app` from source (`swift build -c release --disable-sandbox`), installs it into `prefix`, symlinks `bin/tailclip13`, and defines a `service` block with `process_type :interactive` so `launchd` runs inside the `Aqua` GUI session with `NSApplication`, `NSPasteboard`, and `NSPanel` access.

```bash
# Validate Formula syntax read-only
ruby -c Formula/tailclip13.rb
```

---

## Android Client (`android/`)

Lean Kotlin Android client (`com.mugunth13labs.tailclip13`, `minSdk 26`, `targetSdk 35`):

- **Dependencies:** OkHttp, Google Code Scanner (`play-services-code-scanner`, zero camera permission), Kotlin Coroutines, and Jetpack `DataStore` + Android Keystore `AES/GCM/NoPadding` (no deprecated `EncryptedSharedPreferences`).
- **Background & Share Trampoline:** `SyncService` (`foregroundServiceType="dataSync"`) maintains the auto-reconnecting WebSocket and ongoing progress notifications (`%`, `MB / Total MB`, Cancel). `ShareActivity` acts as a translucent foreground trampoline for `ACTION_SEND` / `ACTION_SEND_MULTIPLE` (`text/*`, `image/*`, `*/*`), handing URIs directly to `startForegroundService()`.
- **Destinations:** Text → Android clipboard; Images → `MediaStore` `Pictures/TailClip13` + `FileProvider` clipboard URI; Files → `Downloads/TailClip13` + tap-to-open notification. Includes an optional `QuickTileService` for Pause/Resume.

### One-Command APK Build

Requires **JDK 17+** and **Android SDK 35** (`ANDROID_HOME` configured):

```bash
cd android && ./gradlew assembleDebug
```

---

## Environment Overrides & Isolated Testing

All runtime paths and bindings are injectable so tests run with zero side effects on your host Mac:

| Variable | Purpose | Default |
|---|---|---|
| `TAILCLIP13_HOME` | Directory for `token`, `config.json`, `control.sock`, `daemon.log` | `~/Library/Application Support/tailclip13` |
| `TAILCLIP13_DOWNLOADS` | Directory for received files and `.tmp-<uuid>` temps | `~/Downloads` |
| `TAILCLIP13_BIND` | Explicit IPv4 bind override (e.g. `127.0.0.1` for tests) | Active `100.64.0.0/10` Tailscale IPv4 |
| `TAILCLIP13_PORT` | TCP listen port (`0` = ephemeral port) | `9913` |

### Verification Commands

```bash
# macOS unit tests (uses MockPasteboardProvider + mktemp -d + 127.0.0.1:0)
cd macos && swift test

# Shell & Homebrew syntax checks
bash -n scripts/bundle-app.sh scripts/build-dmg.sh
ruby -c Formula/tailclip13.rb
```
