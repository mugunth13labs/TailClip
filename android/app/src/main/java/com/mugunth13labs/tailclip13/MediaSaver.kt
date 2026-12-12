package com.mugunth13labs.tailclip13

import android.Manifest
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.ClipData
import android.content.ClipboardManager
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.media.MediaScannerConnection
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.os.StatFs
import android.provider.MediaStore
import android.webkit.MimeTypeMap
import androidx.annotation.RequiresApi
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat
import androidx.core.content.FileProvider
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.io.InputStream
import java.util.concurrent.CancellationException

data class SavedMediaResult(
    val uri: Uri,
    val displayName: String,
    val bytesWritten: Long
)

class MediaSaver(private val context: Context) {

    private val appContext = context.applicationContext

    suspend fun saveTextToClipboard(text: String) {
        TransferTracker.recordInboundText(text)
        withContext(Dispatchers.Main.immediate) {
            val clipboard = appContext.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
            clipboard.setPrimaryClip(ClipData.newPlainText("TailClip13", text))
        }
        DebugEventLog.log("CLIP", "Applied text from Mac (${text.length} chars)")
    }

    suspend fun saveImage(
        filename: String,
        mime: String,
        totalBytes: Long,
        inputStream: InputStream,
        onProgress: (Long) -> Unit,
        isCancelled: () -> Boolean
    ): SavedMediaResult = withContext(Dispatchers.IO) {
        val cleanName = sanitizeFilename(filename, "image.png")
        val resolvedMime = mime.takeIf { it.startsWith("image/") } ?: "image/png"
        val sharedDir = File(appContext.cacheDir, "shared_images").apply { mkdirs() }
        pruneOldCacheFiles(sharedDir, keepLatest = 3)
        val cacheImageFile = uniqueFile(sharedDir, cleanName)

        val result = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            saveImageMediaStoreQ(cleanName, resolvedMime, totalBytes, cacheImageFile, inputStream, onProgress, isCancelled)
        } else {
            saveImageLegacy(cleanName, resolvedMime, totalBytes, cacheImageFile, inputStream, onProgress, isCancelled)
        }

        val clipUri = FileProvider.getUriForFile(
            appContext,
            "${appContext.packageName}.fileprovider",
            cacheImageFile
        )
        withContext(Dispatchers.Main.immediate) {
            val clipboard = appContext.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
            clipboard.setPrimaryClip(ClipData.newUri(appContext.contentResolver, cleanName, clipUri))
        }
        result
    }

    suspend fun saveFile(
        filename: String,
        mime: String,
        totalBytes: Long,
        inputStream: InputStream,
        onProgress: (Long) -> Unit,
        isCancelled: () -> Boolean
    ): SavedMediaResult = withContext(Dispatchers.IO) {
        val cleanName = sanitizeFilename(filename, "file.bin")
        val resolvedMime = mime.ifBlank { "application/octet-stream" }

        val saved = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            saveFileMediaStoreQ(cleanName, resolvedMime, totalBytes, inputStream, onProgress, isCancelled)
        } else {
            saveFileLegacy(cleanName, resolvedMime, totalBytes, inputStream, onProgress, isCancelled)
        }

        postFileSavedNotification(saved, resolvedMime)
        saved
    }

    fun availableStorageBytes(): Long {
        return try {
            val path = Environment.getExternalStorageDirectory()?.absolutePath
                ?: appContext.filesDir.absolutePath
            StatFs(path).availableBytes
        } catch (_: Exception) {
            try {
                StatFs(appContext.filesDir.absolutePath).availableBytes
            } catch (_: Exception) {
                0L
            }
        }
    }

    @RequiresApi(Build.VERSION_CODES.Q)
    private fun saveImageMediaStoreQ(
        cleanName: String,
        mime: String,
        expectedBytes: Long,
        cacheFile: File,
        inputStream: InputStream,
        onProgress: (Long) -> Unit,
        isCancelled: () -> Boolean
    ): SavedMediaResult {
        val resolver = appContext.contentResolver
        val mediaStoreMime = resolveMediaStoreMime(cleanName, fallbackMime = mime)
        val values = ContentValues().apply {
            put(MediaStore.Images.Media.DISPLAY_NAME, cleanName)
            if (mediaStoreMime != null) {
                put(MediaStore.Images.Media.MIME_TYPE, mediaStoreMime)
            }
            put(MediaStore.Images.Media.RELATIVE_PATH, "${Environment.DIRECTORY_PICTURES}/TailClip13")
            put(MediaStore.Images.Media.IS_PENDING, 1)
        }
        val itemUri = resolver.insert(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, values)
            ?: throw IOException("Failed to create MediaStore image entry")

        var bytesWritten = 0L
        try {
            val mediaOut = resolver.openOutputStream(itemUri)
                ?: throw IOException("Failed to open MediaStore image output stream")
            mediaOut.use { out ->
                FileOutputStream(cacheFile).use { cacheOut ->
                    bytesWritten = streamChunks(
                        inputStream = inputStream,
                        expectedBytes = expectedBytes,
                        onProgress = onProgress,
                        isCancelled = isCancelled
                    ) { buf, read ->
                        out.write(buf, 0, read)
                        cacheOut.write(buf, 0, read)
                    }
                    out.flush()
                    cacheOut.flush()
                }
            }
            val doneValues = ContentValues().apply {
                put(MediaStore.Images.Media.IS_PENDING, 0)
            }
            resolver.update(itemUri, doneValues, null, null)
            return SavedMediaResult(itemUri, cleanName, bytesWritten)
        } catch (t: Throwable) {
            runCatching { resolver.delete(itemUri, null, null) }
            runCatching { cacheFile.delete() }
            throw t
        }
    }

    private fun saveImageLegacy(
        cleanName: String,
        mime: String,
        expectedBytes: Long,
        cacheFile: File,
        inputStream: InputStream,
        onProgress: (Long) -> Unit,
        isCancelled: () -> Boolean
    ): SavedMediaResult {
        val targetDir = legacyDir(Environment.DIRECTORY_PICTURES)
        targetDir.mkdirs()
        val destFile = uniqueFile(targetDir, cleanName)
        var bytesWritten = 0L
        try {
            FileOutputStream(destFile).use { out ->
                FileOutputStream(cacheFile).use { cacheOut ->
                    bytesWritten = streamChunks(
                        inputStream = inputStream,
                        expectedBytes = expectedBytes,
                        onProgress = onProgress,
                        isCancelled = isCancelled
                    ) { buf, read ->
                        out.write(buf, 0, read)
                        cacheOut.write(buf, 0, read)
                    }
                    out.flush()
                    cacheOut.flush()
                }
            }
            MediaScannerConnection.scanFile(appContext, arrayOf(destFile.absolutePath), arrayOf(mime), null)
            val uri = FileProvider.getUriForFile(
                appContext,
                "${appContext.packageName}.fileprovider",
                destFile
            )
            return SavedMediaResult(uri, destFile.name, bytesWritten)
        } catch (t: Throwable) {
            runCatching { destFile.delete() }
            runCatching { cacheFile.delete() }
            throw t
        }
    }

    @RequiresApi(Build.VERSION_CODES.Q)
    private fun saveFileMediaStoreQ(
        cleanName: String,
        mime: String,
        expectedBytes: Long,
        inputStream: InputStream,
        onProgress: (Long) -> Unit,
        isCancelled: () -> Boolean
    ): SavedMediaResult {
        val resolver = appContext.contentResolver
        val mediaStoreMime = resolveMediaStoreMime(cleanName, fallbackMime = null)
        val values = ContentValues().apply {
            put(MediaStore.Downloads.DISPLAY_NAME, cleanName)
            if (mediaStoreMime != null) {
                put(MediaStore.Downloads.MIME_TYPE, mediaStoreMime)
            }
            put(MediaStore.Downloads.RELATIVE_PATH, "${Environment.DIRECTORY_DOWNLOADS}/TailClip13")
            put(MediaStore.Downloads.IS_PENDING, 1)
        }
        val itemUri = resolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)
            ?: throw IOException("Failed to create MediaStore download entry")

        var bytesWritten = 0L
        try {
            val mediaOut = resolver.openOutputStream(itemUri)
                ?: throw IOException("Failed to open MediaStore download output stream")
            mediaOut.use { out ->
                bytesWritten = streamChunks(
                    inputStream = inputStream,
                    expectedBytes = expectedBytes,
                    onProgress = onProgress,
                    isCancelled = isCancelled
                ) { buf, read ->
                    out.write(buf, 0, read)
                }
                out.flush()
            }
            val doneValues = ContentValues().apply {
                put(MediaStore.Downloads.IS_PENDING, 0)
            }
            resolver.update(itemUri, doneValues, null, null)
            return SavedMediaResult(itemUri, cleanName, bytesWritten)
        } catch (t: Throwable) {
            runCatching { resolver.delete(itemUri, null, null) }
            throw t
        }
    }

    private fun saveFileLegacy(
        cleanName: String,
        mime: String,
        expectedBytes: Long,
        inputStream: InputStream,
        onProgress: (Long) -> Unit,
        isCancelled: () -> Boolean
    ): SavedMediaResult {
        val targetDir = legacyDir(Environment.DIRECTORY_DOWNLOADS)
        targetDir.mkdirs()
        val destFile = uniqueFile(targetDir, cleanName)
        var bytesWritten = 0L
        try {
            FileOutputStream(destFile).use { out ->
                bytesWritten = streamChunks(
                    inputStream = inputStream,
                    expectedBytes = expectedBytes,
                    onProgress = onProgress,
                    isCancelled = isCancelled
                ) { buf, read ->
                    out.write(buf, 0, read)
                }
                out.flush()
            }
            MediaScannerConnection.scanFile(appContext, arrayOf(destFile.absolutePath), arrayOf(mime), null)
            val uri = FileProvider.getUriForFile(
                appContext,
                "${appContext.packageName}.fileprovider",
                destFile
            )
            return SavedMediaResult(uri, destFile.name, bytesWritten)
        } catch (t: Throwable) {
            runCatching { destFile.delete() }
            throw t
        }
    }

    private fun resolveMediaStoreMime(filename: String, fallbackMime: String?): String? {
        val ext = filename.substringAfterLast('.', "").lowercase()
        if (ext.isNotEmpty()) {
            val mapped = runCatching { MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext) }.getOrNull()
            if (!mapped.isNullOrBlank()) {
                return mapped
            }
        }
        return fallbackMime
    }

    private fun legacyDir(environmentDir: String): File {
        val hasLegacyWrite = ContextCompat.checkSelfPermission(
            appContext,
            Manifest.permission.WRITE_EXTERNAL_STORAGE
        ) == PackageManager.PERMISSION_GRANTED
        return if (hasLegacyWrite) {
            @Suppress("DEPRECATION")
            File(Environment.getExternalStoragePublicDirectory(environmentDir), "TailClip13")
        } else {
            val base = appContext.getExternalFilesDir(environmentDir) ?: appContext.filesDir
            File(base, "TailClip13")
        }
    }

    private inline fun streamChunks(
        inputStream: InputStream,
        expectedBytes: Long = -1L,
        crossinline onProgress: (Long) -> Unit,
        crossinline isCancelled: () -> Boolean,
        crossinline writeChunk: (ByteArray, Int) -> Unit
    ): Long {
        val buffer = ByteArray(CHUNK_SIZE_BYTES)
        var total = 0L
        var lastEmitMs = 0L
        while (true) {
            if (isCancelled()) {
                throw CancellationException("Transfer cancelled")
            }
            val read = inputStream.read(buffer)
            if (read <= 0) break
            writeChunk(buffer, read)
            total += read
            val now = System.currentTimeMillis()
            if (now - lastEmitMs >= PROGRESS_INTERVAL_MS) {
                lastEmitMs = now
                onProgress(total)
            }
        }
        if (expectedBytes > 0L && total < expectedBytes) {
            throw IOException("Incomplete stream: received $total of $expectedBytes bytes")
        }
        onProgress(total)
        return total
    }

    private fun postFileSavedNotification(saved: SavedMediaResult, mime: String) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            val granted = ContextCompat.checkSelfPermission(
                appContext,
                Manifest.permission.POST_NOTIFICATIONS
            ) == PackageManager.PERMISSION_GRANTED
            if (!granted) return
        }
        val manager = appContext.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val channel = NotificationChannel(
            CHANNEL_TRANSFERS,
            appContext.getString(R.string.notif_channel_transfers),
            NotificationManager.IMPORTANCE_DEFAULT
        )
        manager.createNotificationChannel(channel)

        val viewIntent = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(saved.uri, mime)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        val pendingIntent = PendingIntent.getActivity(
            appContext,
            saved.uri.hashCode(),
            viewIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )

        val sizeMb = String.format("%.2f MB", saved.bytesWritten / (1024.0 * 1024.0))
        val notif = NotificationCompat.Builder(appContext, CHANNEL_TRANSFERS)
            .setSmallIcon(R.drawable.ic_stat_sync)
            .setContentTitle("Saved ${saved.displayName}")
            .setContentText("Tap to open ($sizeMb)")
            .setContentIntent(pendingIntent)
            .setAutoCancel(true)
            .build()

        manager.notify(NOTIF_FILE_SAVED_BASE + (saved.uri.hashCode() and 0x0FFF), notif)
    }

    private fun pruneOldCacheFiles(dir: File, keepLatest: Int) {
        val files = dir.listFiles()?.sortedByDescending { it.lastModified() } ?: return
        files.drop(keepLatest).forEach { runCatching { it.delete() } }
    }

    private fun uniqueFile(dir: File, name: String): File {
        val candidate = File(dir, name)
        if (!candidate.exists()) return candidate
        val dot = name.lastIndexOf('.')
        val base = if (dot > 0) name.substring(0, dot) else name
        val ext = if (dot > 0) name.substring(dot) else ""
        var counter = 1
        while (true) {
            val next = File(dir, "${base}_$counter$ext")
            if (!next.exists()) return next
            counter++
        }
    }

    companion object {
        const val CHUNK_SIZE_BYTES = 65_536
        const val STORAGE_HEADROOM_BYTES = 52_428_800L // 50 MB
        const val CHANNEL_TRANSFERS = "tailclip13_transfers"
        private const val PROGRESS_INTERVAL_MS = 100L
        private const val NOTIF_FILE_SAVED_BASE = 2000

        fun sanitizeFilename(raw: String, fallback: String): String {
            val trimmed = raw.trim()
                .replace('/', '_')
                .replace('\\', '_')
                .replace("\u0000", "_")
            if (trimmed.isEmpty() || trimmed == "." || trimmed == "..") return fallback
            return trimmed.take(255)
        }
    }
}
