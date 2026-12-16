# TailClip Android Client

> **Prerequisite — Tailscale Required:** TailClip relies entirely on your private **Tailscale** network. Before pairing or syncing, install Tailscale on **both your Mac and your Android device** and sign into the **same Tailscale network (tailnet)**.

Repository: [`https://github.com/mugunth13labs/TailClip`](https://github.com/mugunth13labs/TailClip)  
Namespace: `com.mugunth13labs.tailclip` (`minSdk = 26`, `targetSdk = 35`, `compileSdk = 35`)

---

## Zero Accessibility Services & Android Interaction

TailClip operates with **zero Accessibility Services** (zero `BIND_ACCESSIBILITY_SERVICE` in manifest), meaning it works cleanly and safely alongside strict banking apps and enterprise mobile security policies.

### How You Send from Android to Mac:
- **`SendToMac` Text Selection Context Menu:** Highlight any text or 2FA code in any app → tap **SendToMac** (`ACTION_PROCESS_TEXT`).
- **Persistent Notification:** Use the minimal persistent **"SendToMac"** notification button.
- **In-App Control:** Tap **"Send Clipboard Now"** within the TailClip app or use the Quick Settings tile.
- **Android Share Sheet:** Select files or photos → **Share → TailClip** to stream directly to `~/Downloads/` on your Mac.

### Sideloading Note (Samsung Auto Blocker & Google Play Protect)
- **Samsung Auto Blocker (One UI 6+):** If Samsung Auto Blocker is enabled, it may block sideloading APKs. Temporarily disable Auto Blocker (or allow the install once) in **Settings → Security and privacy → Auto Blocker**.
- **Google Play Protect:** Play Protect may prompt a one-time security scan the first time you sideload an APK outside the Play Store.

---

## Pairing & Quick Setup

TailClip uses a clean Samsung One UI monochrome interface (Light + Pure AMOLED Black Dark). Tap the **`?`** button in the top bar anytime to open the **Quick Setup** sheet:

1. **Tailscale VPN:** The **Status** card checks for an active VPN interface (`NetworkCapabilities.TRANSPORT_VPN`) and provides a 1-tap shortcut to open Tailscale so both Mac and Android are confirmed on the same tailnet.
2. **Pair with Your Mac:** Tap **Scan Pairing QR** (uses Google Code Scanner with zero camera permission) to scan the `tailclip://pair?...` QR code from the Mac menu bar, or tap **Enter Details Manually** to expand the **Connection & Pairing** accordion (Host, Port, Device Name, Token).
3. **Background Sync:** Use the Quick Setup permission pills for **Notifications** (`POST_NOTIFICATIONS` on Android 13+) and **Unrestricted Battery**.

---

## Building & Testing (`Gradle`)

On a machine with **JDK 17+** and **Android SDK 35** (`ANDROID_HOME` set):

```bash
cd android

# Run unit tests
./gradlew testDebugUnitTest

# Build debug APK
./gradlew assembleDebug

# Build minified, non-debuggable release APK
./gradlew assembleRelease
```

Release APK (`isDebuggable = false`, `isMinifyEnabled = true`, `isShrinkResources = true`) is written to:
- `android/app/build/outputs/apk/release/app-release.apk` (`TailClip`)

GitHub Actions (`.github/workflows/android-apk.yml`) runs unit tests and uploads `tailclip-release.apk` on every push/PR/dispatch.

### Release Signing (`TAILCLIP_KEYSTORE_*`)

`signingConfigs.create("release")` reads the following optional environment variables and falls back cleanly to `android/app/debug.keystore` when `TAILCLIP_KEYSTORE_PATH` is unset:

- `TAILCLIP_KEYSTORE_PATH` — path to release keystore file
- `TAILCLIP_KEYSTORE_TYPE` — keystore type (defaults to `PKCS12`)
- `TAILCLIP_KEYSTORE_PASSWORD` — keystore password
- `TAILCLIP_KEY_ALIAS` — signing key alias
- `TAILCLIP_KEY_PASSWORD` — signing key password

### Network Security Config (`network_security_config.xml`)

`AndroidManifest.xml` removes legacy `WRITE_EXTERNAL_STORAGE` and replaces global `android:usesCleartextTraffic="true"` with `android:networkSecurityConfig="@xml/network_security_config"`. Inside the Tailscale WireGuard tunnel, TailClip connects over HTTP/WS to both MagicDNS hosts (`*.ts.net`) and raw Tailscale CGNAT IPv4 addresses (`100.64.0.0/10`, i.e., `100.x.y.z`). Because Android's `<domain-config>` XML schema does not support CIDR blocks or IP wildcards, `res/xml/network_security_config.xml` declares both `<domain-config cleartextTrafficPermitted="true">` for `ts.net` and `<base-config cleartextTrafficPermitted="true">` so raw `100.x.y.z` Tailscale IPv4 connections continue working cleanly on Android 9+ (`API 28+`).

---

### Note on `gradle-wrapper.jar`

If `gradle/wrapper/gradle-wrapper.jar` is not present locally:
- If `gradle` is installed on your PATH, `./gradlew assembleRelease` automatically falls back to `gradle` (or run `gradle wrapper --gradle-version 8.9` once to materialize `gradle/wrapper/gradle-wrapper.jar`).
- Alternatively, open `android/` directly in Android Studio, which bootstraps the Gradle 8.9 wrapper automatically.
