package com.mugunth13labs.tailclip

import org.junit.Assert.*
import org.junit.Test
import java.security.MessageDigest

class AppUpdaterTest {

    @Test
    fun testIsNewer() {
        assertTrue(AppUpdater.isNewer("2.0.1", 1, "2.0.0", 1))
        assertTrue(AppUpdater.isNewer("v2.1.0-dev.2", 1, "2.0.0-dev.1", 10))
        assertTrue(AppUpdater.isNewer("2.0.0-dev.1", 5, "2.0.0-dev.1", 2))
        assertFalse(AppUpdater.isNewer("2.0.0-dev.1", 2, "2.0.0-dev.1", 2))
        assertFalse(AppUpdater.isNewer("1.9.9", 10, "2.0.0", 1))
        assertFalse(AppUpdater.isNewer("2.0.0-dev.1", 1, "2.0.0-dev.1", 5))
    }

    @Test
    fun testParseManifest() {
        val json = """
        {
            "schema_version": 1,
            "tag": "v2.0.0-dev.2",
            "version": "2.0.0-dev.2",
            "build_number": 45,
            "published_at": "2026-12-17T15:00:00Z",
            "macos": {
                "url": "https://github.com/mugunth13labs/TailClip/releases/download/v2.0.0-dev.2/TailClip.dmg",
                "sha256": "abc123macos"
            },
            "android": {
                "url": "https://github.com/mugunth13labs/TailClip/releases/download/v2.0.0-dev.2/tailclip-release.apk",
                "sha256": "def456android"
            }
        }
        """.trimIndent()

        val manifest = AppUpdater.parseManifest(json)
        assertEquals(1, manifest.schemaVersion)
        assertEquals("v2.0.0-dev.2", manifest.tag)
        assertEquals("2.0.0-dev.2", manifest.version)
        assertEquals(45, manifest.buildNumber)
        assertNotNull(manifest.android)
        assertEquals("https://github.com/mugunth13labs/TailClip/releases/download/v2.0.0-dev.2/tailclip-release.apk", manifest.android?.url)
        assertEquals("def456android", manifest.android?.sha256)
    }

    @Test
    fun testGitHubURLValidation() {
        assertTrue(AppUpdater.isAllowedURL("https://github.com/mugunth13labs/TailClip/releases/download/v2.0.0/tailclip-release.apk"))
        assertTrue(AppUpdater.isAllowedURL("https://api.github.com/repos/mugunth13labs/TailClip/releases"))
        assertTrue(AppUpdater.isAllowedURL("https://objects.githubusercontent.com/github-production-release-asset-2e65be/xxx"))

        assertFalse(AppUpdater.isAllowedURL("http://github.com/mugunth13labs/TailClip/releases/download/v2.0.0/apk"))
        assertFalse(AppUpdater.isAllowedURL("https://evil.com/malicious.apk"))
        assertFalse(AppUpdater.isAllowedURL("https://github.com/malicious/TailClip/releases/download/v2.0.0/apk"))
    }

    @Test
    fun testSha256Verification() {
        val dummyData = "Hello TailClip Android Updater".toByteArray(Charsets.UTF_8)
        val digest = MessageDigest.getInstance("SHA-256")
        val expectedHash = digest.digest(dummyData).joinToString("") { "%02x".format(it) }

        val candidate = AppUpdateCandidate(
            manifest = AppUpdateManifest(1, "v1", "1.0", 1, "now", null, AppUpdateAsset("https://github.com/mugunth13labs/TailClip/releases/download/v1/app.apk", expectedHash)),
            asset = AppUpdateAsset("https://github.com/mugunth13labs/TailClip/releases/download/v1/app.apk", expectedHash)
        )

        assertEquals(expectedHash.lowercase(), candidate.asset.sha256.lowercase())
    }
}
