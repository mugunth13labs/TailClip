# TailClip13 Android Client

> **Prerequisite — Tailscale Required:** TailClip13 relies entirely on your private **Tailscale** network. Before pairing or syncing, install Tailscale on **both your Mac and your Android device** and sign into the **same Tailscale network (tailnet)**.

Package: `com.mugunth13labs.tailclip13` (`minSdk = 26`, `targetSdk = 35`, `compileSdk = 35`)

---

## Which APK Should I Install? (`full` vs `standard`)

TailClip13 ships two release flavors:

| Flavor | CI Artifact | Auto-Copy Accessibility Service | How You Send from Android |
|---|---|---|---|
| **`full`** | `tailclip13-full-release.apk` | Included (`ClipboardAccessibilityService`) | Automatic Copy → Mac sync, plus **Share** menu, **Send Clip** button, and Quick Settings tile |
| **`standard`** | `tailclip13-standard-release.apk` | **Omitted** (zero `BIND_ACCESSIBILITY_SERVICE` in manifest) | **Share** menu (`Send to Mac (TailClip13)`), 1-tap **Send Clip** button, and Quick Settings tile |

If you prefer an APK with **zero Accessibility permissions**, install **`tailclip13-standard-release.apk`**.

### Sideloading Note (Samsung Auto Blocker & Google Play Protect)

- **Samsung Auto Blocker (One UI 6+):** If Samsung Auto Blocker is enabled, it may block sideloading APKs or restrict Accessibility settings. Temporarily disable Auto Blocker (or allow the install once) in **Settings → Security and privacy → Auto Blocker**.
- **Google Play Protect:** Play Protect may prompt a one-time security scan the first time you sideload an APK outside the Play Store.
- **Android 13–15 Restricted Settings (`full` APK only):** If you install `full` and want automatic Copy → Mac sync, Android requires a one-time approval before enabling Accessibility:
  1. Tap **Open App Info** in Step 3 of the Setup Guide → tap `⋮` (top-right) → **Allow restricted settings**.
  2. Tap **Open Accessibility** → enable **TailClip13 Auto-Copy**.

---

## 3-Step First-Time Onboarding

On first launch (when unpaired or onboarding has not been completed), TailClip13 launches a guided 3-step setup flow (re-openable anytime via **Setup Guide** inside Connection Details):

1. **Step 1 — Tailscale Required:** Checks for an active VPN interface (`NetworkCapabilities.TRANSPORT_VPN`) and provides a shortcut to open Tailscale so both Mac and Android are confirmed on the same tailnet.
2. **Step 2 — Pair with Your Mac:** Tap **Scan Mac QR Code** (uses Google Code Scanner with zero camera permission) or expand **Enter Manually** to enter Host / Port / Token / Mac Name.
3. **Step 3 — Enable Background & Auto-Copy:** Live status checklist for **Notifications** (`POST_NOTIFICATIONS` on Android 13+), **Unrestricted Battery**, and (`full` flavor only) the one-time **Restricted Settings + Accessibility** flow.

---

## Building & Testing (`Gradle`)

On a machine with **JDK 17+** and **Android SDK 35** (`ANDROID_HOME` set):

```bash
cd android

# Run unit tests for both flavors (PairingAndProtocolTest)
./gradlew testFullDebugUnitTest testStandardDebugUnitTest

# Build debug APKs
./gradlew assembleFullDebug assembleStandardDebug

# Build minified, non-debuggable release APKs
./gradlew assembleFullRelease assembleStandardRelease
```

Release APKs (`isDebuggable = false`, `isMinifyEnabled = true`, `isShrinkResources = true`) are written to:
- `android/app/build/outputs/apk/full/release/app-full-release.apk`
- `android/app/build/outputs/apk/standard/release/app-standard-release.apk`

GitHub Actions (`.github/workflows/android-apk.yml`) runs both unit test suites and uploads `tailclip13-full-release.apk` and `tailclip13-standard-release.apk` on every push/PR/dispatch.

### Release Signing (`TAILCLIP13_KEYSTORE_*`)

`signingConfigs.create("release")` reads the following optional environment variables and falls back cleanly to `android/app/debug.keystore` when `TAILCLIP13_KEYSTORE_PATH` is unset:

- `TAILCLIP13_KEYSTORE_PATH` — path to release keystore file
- `TAILCLIP13_KEYSTORE_TYPE` — keystore type (defaults to `PKCS12`)
- `TAILCLIP13_KEYSTORE_PASSWORD` — keystore password
- `TAILCLIP13_KEY_ALIAS` — signing key alias
- `TAILCLIP13_KEY_PASSWORD` — signing key password

### Network Security Config (`network_security_config.xml`)

`AndroidManifest.xml` removes legacy `WRITE_EXTERNAL_STORAGE` and replaces global `android:usesCleartextTraffic="true"` with `android:networkSecurityConfig="@xml/network_security_config"`. Inside the Tailscale WireGuard tunnel, TailClip13 connects over HTTP/WS to both MagicDNS hosts (`*.ts.net`) and raw Tailscale CGNAT IPv4 addresses (`100.64.0.0/10`, i.e., `100.x.y.z`). Because Android's `<domain-config>` XML schema does not support CIDR blocks or IP wildcards, `res/xml/network_security_config.xml` declares both `<domain-config cleartextTrafficPermitted="true">` for `ts.net` and `<base-config cleartextTrafficPermitted="true">` so raw `100.x.y.z` Tailscale IPv4 connections continue working cleanly on Android 9+ (`API 28+`).

---

### Note on `gradle-wrapper.jar`

This repository was generated on a host without a local JDK or Android SDK, so `gradle/wrapper/gradle-wrapper.jar` was intentionally not downloaded or checked in.
- If `gradle` is installed on your PATH, `./gradlew assembleFullRelease assembleStandardRelease` automatically falls back to `gradle` (or run `gradle wrapper --gradle-version 8.9` once to materialize `gradle/wrapper/gradle-wrapper.jar`).
- Alternatively, open `android/` directly in Android Studio, which bootstraps the Gradle 8.9 wrapper automatically.
