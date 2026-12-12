# TailClip13 Android Client

Package: `com.mugunth13labs.tailclip13` (`minSdk = 26`, `targetSdk = 35`, `compileSdk = 35`)

## Building the APK (1-Command Build)

On a machine with **JDK 17+** and **Android SDK 35** (`ANDROID_HOME` set):

```bash
cd android
./gradlew assembleDebug
```

The debug APK will be written to `android/app/build/outputs/apk/debug/app-debug.apk`.

To run the JVM unit tests (`PairingAndProtocolTest`):

```bash
cd android
./gradlew testDebugUnitTest
```

### Note on `gradle-wrapper.jar`

This repository was generated on a host without a local JDK or Android SDK, so `gradle/wrapper/gradle-wrapper.jar` was intentionally not downloaded or checked in.
- If `gradle` is installed on your PATH, `./gradlew assembleDebug` automatically falls back to `gradle` (or run `gradle wrapper --gradle-version 8.9` once to materialize `gradle/wrapper/gradle-wrapper.jar`).
- Alternatively, open `android/` directly in Android Studio, which bootstraps the Gradle 8.9 wrapper automatically.
