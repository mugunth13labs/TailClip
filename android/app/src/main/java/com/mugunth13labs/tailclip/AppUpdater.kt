package com.mugunth13labs.tailclip

import android.content.Context
import android.content.Intent
import android.os.Build
import androidx.core.content.FileProvider
import org.json.JSONObject
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL
import java.security.MessageDigest

data class AppUpdateAsset(
    val url: String,
    val sha256: String
)

data class AppUpdateManifest(
    val schemaVersion: Int,
    val tag: String,
    val version: String,
    val buildNumber: Int,
    val publishedAt: String,
    val macos: AppUpdateAsset?,
    val android: AppUpdateAsset?
)

data class AppUpdateCandidate(
    val manifest: AppUpdateManifest,
    val asset: AppUpdateAsset
)

data class ParsedVersion(val versionString: String) : Comparable<ParsedVersion> {
    val cleaned: String = if (versionString.startsWith("v")) versionString.drop(1) else versionString
    val parts: List<String> = cleaned.split("-", limit = 2)
    val corePart: String = parts[0]
    val prerelease: String? = if (parts.size > 1) parts[1] else null
    val coreComponents: List<Int> = corePart.split(".").mapNotNull { it.toIntOrNull() }

    override fun compareTo(other: ParsedVersion): Int {
        val maxLen = maxOf(this.coreComponents.size, other.coreComponents.size)
        for (i in 0 until maxLen) {
            val l = this.coreComponents.getOrNull(i) ?: 0
            val r = other.coreComponents.getOrNull(i) ?: 0
            if (l != r) return l.compareTo(r)
        }
        if (this.prerelease == null && other.prerelease != null) return 1
        if (this.prerelease != null && other.prerelease == null) return -1
        if (this.prerelease != null && other.prerelease != null) {
            return comparePrerelease(this.prerelease, other.prerelease)
        }
        return 0
    }

    private fun comparePrerelease(l: String, r: String): Int {
        val lParts = l.split(".")
        val rParts = r.split(".")
        val maxP = maxOf(lParts.size, rParts.size)
        for (i in 0 until maxP) {
            val lp = lParts.getOrNull(i) ?: ""
            val rp = rParts.getOrNull(i) ?: ""
            val lInt = lp.toIntOrNull()
            val rInt = rp.toIntOrNull()
            val cmp = when {
                lInt != null && rInt != null -> lInt.compareTo(rInt)
                else -> lp.compareTo(rp)
            }
            if (cmp != 0) return cmp
        }
        return 0
    }
}

object AppUpdater {
    private val ALLOWED_HOSTS = setOf(
        "github.com",
        "objects.githubusercontent.com",
        "release-assets.githubusercontent.com",
        "github-releases.githubusercontent.com",
        "api.github.com"
    )

    fun isAllowedURL(urlString: String): Boolean {
        val url = try { URL(urlString) } catch (e: Exception) { return false }
        if (!url.protocol.equals("https", ignoreCase = true)) return false
        val host = url.host?.lowercase() ?: return false
        if (!ALLOWED_HOSTS.contains(host)) return false
        val abs = url.toString()
        if (host == "github.com") {
            return abs.startsWith("https://github.com/mugunth13labs/TailClip/releases/")
        }
        if (host == "api.github.com") {
            return abs.startsWith("https://api.github.com/repos/mugunth13labs/TailClip/releases")
        }
        return true
    }

    fun isNewer(remoteVersion: String, remoteBuild: Int, localVersion: String, localBuild: Int): Boolean {
        val remotePV = ParsedVersion(remoteVersion)
        val localPV = ParsedVersion(localVersion)
        if (remotePV > localPV) return true
        if (remotePV == localPV) return remoteBuild > localBuild
        return false
    }

    fun parseManifest(jsonString: String): AppUpdateManifest {
        val obj = JSONObject(jsonString)
        val schemaVersion = obj.optInt("schema_version", 1)
        val tag = obj.optString("tag", "")
        val version = obj.optString("version", "")
        val buildNumber = obj.optInt("build_number", 1)
        val publishedAt = obj.optString("published_at", "")

        val androidObj = obj.optJSONObject("android")
        val androidAsset = if (androidObj != null) {
            AppUpdateAsset(
                url = androidObj.optString("url", ""),
                sha256 = androidObj.optString("sha256", "")
            )
        } else null

        val macosObj = obj.optJSONObject("macos")
        val macosAsset = if (macosObj != null) {
            AppUpdateAsset(
                url = macosObj.optString("url", ""),
                sha256 = macosObj.optString("sha256", "")
            )
        } else null

        return AppUpdateManifest(schemaVersion, tag, version, buildNumber, publishedAt, macosAsset, androidAsset)
    }

    private fun httpGet(urlString: String): String {
        if (!isAllowedURL(urlString)) throw SecurityException("Disallowed URL: $urlString")
        val url = URL(urlString)
        val conn = (url.openConnection() as HttpURLConnection).apply {
            requestMethod = "GET"
            setRequestProperty("User-Agent", "TailClip-Android-AppUpdater/2.0")
            setRequestProperty("Accept", "application/vnd.github+json")
            connectTimeout = 30000
            readTimeout = 30000
            instanceFollowRedirects = true
        }
        val code = conn.responseCode
        if (code !in 200..299) {
            throw IOException("HTTP $code fetching $urlString")
        }
        return conn.inputStream.bufferedReader().use { it.readText() }
    }

    fun checkForUpdate(currentVersion: String, currentBuildCode: Int, includePrereleases: Boolean = true): AppUpdateCandidate? {
        var manifest: AppUpdateManifest? = null

        if (includePrereleases) {
            try {
                val apiResponse = httpGet("https://api.github.com/repos/mugunth13labs/TailClip/releases?per_page=10")
                val releases = org.json.JSONArray(apiResponse)
                for (i in 0 until releases.length()) {
                    val rel = releases.optJSONObject(i) ?: continue
                    if (rel.optBoolean("draft", false)) continue
                    val assets = rel.optJSONArray("assets") ?: continue
                    for (j in 0 until assets.length()) {
                        val asset = assets.optJSONObject(j) ?: continue
                        if (asset.optString("name") == "app-update.json") {
                            val downloadUrl = asset.optString("browser_download_url")
                            if (isAllowedURL(downloadUrl)) {
                                try {
                                    val jsonText = httpGet(downloadUrl)
                                    manifest = parseManifest(jsonText)
                                    break
                                } catch (e: Exception) {
                                    // try next release
                                }
                            }
                        }
                    }
                    if (manifest != null) break
                }
            } catch (e: Exception) {
                // Fallback to stable download
            }
        }

        if (manifest == null) {
            val stableUrl = "https://github.com/mugunth13labs/TailClip/releases/latest/download/app-update.json"
            try {
                val jsonText = httpGet(stableUrl)
                manifest = parseManifest(jsonText)
            } catch (e: Exception) {
                return null
            }
        }

        val androidAsset = manifest.android ?: return null
        if (!isAllowedURL(androidAsset.url)) {
            throw SecurityException("Disallowed asset URL: ${androidAsset.url}")
        }

        if (isNewer(manifest.version, manifest.buildNumber, currentVersion, currentBuildCode)) {
            return AppUpdateCandidate(manifest, androidAsset)
        }
        return null
    }

    fun downloadVerifiedApk(
        candidate: AppUpdateCandidate,
        cacheDir: File,
        onProgress: (Int) -> Unit = {}
    ): File {
        val assetUrl = candidate.asset.url
        if (!isAllowedURL(assetUrl)) {
            throw SecurityException("Disallowed APK URL: $assetUrl")
        }

        val updatesDir = File(cacheDir, "updates")
        if (!updatesDir.exists()) updatesDir.mkdirs()
        val apkFile = File(updatesDir, "tailclip-update.apk")
        if (apkFile.exists()) apkFile.delete()

        val url = URL(assetUrl)
        val conn = (url.openConnection() as HttpURLConnection).apply {
            requestMethod = "GET"
            setRequestProperty("User-Agent", "TailClip-Android-AppUpdater/2.0")
            connectTimeout = 30000
            readTimeout = 60000
            instanceFollowRedirects = true
        }
        val code = conn.responseCode
        if (code !in 200..299) {
            throw IOException("HTTP $code downloading APK from $assetUrl")
        }
        val contentLength = conn.contentLengthLong

        val digest = MessageDigest.getInstance("SHA-256")
        conn.inputStream.use { input ->
            FileOutputStream(apkFile).use { output ->
                val buffer = ByteArray(8192)
                var bytesRead: Int
                var totalRead = 0L
                while (input.read(buffer).also { bytesRead = it } != -1) {
                    output.write(buffer, 0, bytesRead)
                    digest.update(buffer, 0, bytesRead)
                    totalRead += bytesRead
                    if (contentLength > 0) {
                        val percent = ((totalRead * 100) / contentLength).toInt().coerceIn(0, 100)
                        onProgress(percent)
                    }
                }
            }
        }

        val computedHash = digest.digest().joinToString("") { "%02x".format(it) }
        if (!computedHash.equals(candidate.asset.sha256, ignoreCase = true)) {
            apkFile.delete()
            throw SecurityException("SHA-256 checksum mismatch: expected ${candidate.asset.sha256}, got $computedHash")
        }
        return apkFile
    }

    fun launchInstaller(context: Context, apkFile: File): Boolean {
        if (Build.VERSION.SDK_INT >= 26) {
            if (!context.packageManager.canRequestPackageInstalls()) {
                return false
            }
        }
        val apkUri = FileProvider.getUriForFile(
            context,
            "${context.packageName}.fileprovider",
            apkFile
        )
        val intent = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(apkUri, "application/vnd.android.package-archive")
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        context.startActivity(intent)
        return true
    }
}
