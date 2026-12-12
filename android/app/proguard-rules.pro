# General R8 / ProGuard attributes
-keepattributes Signature,InnerClasses,EnclosingMethod,RuntimeVisibleAnnotations,AnnotationDefault

# TailClip13 app entrypoints and manifest-declared components
-keep class com.mugunth13labs.tailclip13.MainActivity { *; }
-keep class com.mugunth13labs.tailclip13.OnboardingActivity { *; }
-keep class com.mugunth13labs.tailclip13.ShareActivity { *; }
-keep class com.mugunth13labs.tailclip13.ClipboardReadActivity { *; }
-keep class com.mugunth13labs.tailclip13.SyncService { *; }
-keep class com.mugunth13labs.tailclip13.ClipboardAccessibilityService { *; }
-keep class com.mugunth13labs.tailclip13.QuickTileService { *; }

# OkHttp 4.12.0 & Okio
-dontwarn okhttp3.**
-dontwarn okio.**
-dontwarn org.conscrypt.**
-dontwarn org.bouncycastle.**
-dontwarn org.openjsse.**
-keep class okhttp3.** { *; }
-keep interface okhttp3.** { *; }

# Jetpack DataStore Preferences
-keep class androidx.datastore.** { *; }
-keepclassmembers class * extends androidx.datastore.preferences.protobuf.GeneratedMessageLite {
    <fields>;
}

# ML Kit / Google Play Services Code Scanner
-keep class com.google.mlkit.** { *; }
-keep class com.google.android.gms.** { *; }
-keep @com.google.android.gms.common.annotation.KeepName class *
-keepclassmembers class * {
    @com.google.android.gms.common.annotation.KeepName *;
}
-dontwarn com.google.errorprone.annotations.**
-dontwarn javax.annotation.**

# Kotlin Coroutines
-keepnames class kotlinx.coroutines.android.AndroidExceptionPreHandler
-keepnames class kotlinx.coroutines.internal.MainDispatcherFactory
-keepclassmembers class kotlinx.coroutines.** {
    volatile <fields>;
}
-dontwarn kotlinx.coroutines.**
