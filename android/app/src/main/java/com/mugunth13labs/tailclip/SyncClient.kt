package com.mugunth13labs.tailclip

import android.content.Context
import android.net.Uri
import android.os.Build
import android.provider.OpenableColumns
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import okhttp3.MediaType
import okhttp3.MediaType.Companion.toMediaTypeOrNull
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import com.mugunth13labs.tailclip.fs.FsServerInfo
import com.mugunth13labs.tailclip.fs.ShareConfigStore
import com.mugunth13labs.tailclip.photos.PhotoServerInfo
import okio.BufferedSink
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.IOException
import java.io.InputStream
import java.util.UUID
import java.util.concurrent.CancellationException
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

enum class OfferKind {
    IMAGE,
    FILE
}

sealed class ServerMessage {
    data class Text(
        val text: String,
        val sha256: String
    ) : ServerMessage()

    data class Offer(
        val kind: OfferKind,
        val id: String,
        val filename: String,
        val mime: String,
        val size: Long
    ) : ServerMessage()
}

data class InsufficientSpaceError(
    val error: String,
    val availableBytes: Long,
    val requiredBytes: Long
)

sealed class OutboundClip {
    data class Text(val text: String) : OutboundClip()
    data class UriItem(val uri: Uri, val mimeHint: String? = null) : OutboundClip()
}

class SyncClient(
    private val context: Context,
    private val mediaSaver: MediaSaver
) {
    private val appContext = context.applicationContext
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    private val client: OkHttpClient = OkHttpClient.Builder()
        .pingInterval(30, TimeUnit.SECONDS)
        .connectTimeout(15, TimeUnit.SECONDS)
        .readTimeout(0, TimeUnit.MILLISECONDS)
        .writeTimeout(0, TimeUnit.MILLISECONDS)
        .build()

    private val running = AtomicBoolean(false)
    private val lock = Any()

    @Volatile
    private var currentConfig: ConfigSnapshot = ConfigSnapshot()

    @Volatile
    private var activeWebSocket: WebSocket? = null

    @Volatile
    private var currentFsServerInfo: FsServerInfo? = null

    @Volatile
    private var currentPhotoServerInfo: PhotoServerInfo? = null

    fun updatePhotoServerInfo(photoServer: PhotoServerInfo?) {
        currentPhotoServerInfo = photoServer
        sendDeviceInfo(activeWebSocket)
    }

    private var reconnectJob: Job? = null
    private var backoffMs: Long = INITIAL_BACKOFF_MS

    fun updateFsServerInfo(fsServer: FsServerInfo?) {
        currentFsServerInfo = fsServer
        sendDeviceInfo(activeWebSocket)
    }

    fun start(config: ConfigSnapshot) {
        synchronized(lock) {
            currentConfig = config
            running.set(true)
            backoffMs = INITIAL_BACKOFF_MS
        }
        connectWebSocket()
    }

    fun updateConfig(config: ConfigSnapshot) {
        val needsReconnect: Boolean
        val prevWs: WebSocket?
        synchronized(lock) {
            val prev = currentConfig
            currentConfig = config
            needsReconnect = running.get() && (
                prev.host != config.host ||
                    prev.port != config.port ||
                    prev.token != config.token ||
                    activeWebSocket == null
                )
            prevWs = if (needsReconnect) {
                val ws = activeWebSocket
                activeWebSocket = null
                backoffMs = INITIAL_BACKOFF_MS
                ws
            } else {
                null
            }
        }
        prevWs?.close(1000, "Reconfiguring")
        if (needsReconnect) {
            connectWebSocket()
        }
    }

    fun stop() {
        val prevWs: WebSocket?
        synchronized(lock) {
            running.set(false)
            reconnectJob?.cancel()
            reconnectJob = null
            prevWs = activeWebSocket
            activeWebSocket = null
        }
        prevWs?.close(1000, "Service stopped")
        TransferTracker.cancelAll()
        TransferTracker.setConnectionState(ConnectionState.DISCONNECTED)
    }

    private fun connectWebSocket() {
        val prevWsToCancel: WebSocket?
        synchronized(lock) {
            if (!running.get()) return
            val cfg = currentConfig
            if (!cfg.isPaired) {
                TransferTracker.setConnectionState(ConnectionState.NOT_PAIRED)
                return
            }
            reconnectJob?.cancel()
            reconnectJob = null
            prevWsToCancel = activeWebSocket
            activeWebSocket = null

            TransferTracker.setConnectionState(ConnectionState.CONNECTING)
            val request = Request.Builder()
                .url(buildWsUrl(cfg.host, cfg.port))
                .header("Authorization", "Bearer ${cfg.token}")
                .header("X-Device-Name", encodeHeaderValue(deviceDisplayName()))
                .build()

            activeWebSocket = client.newWebSocket(request, object : WebSocketListener() {
                override fun onOpen(webSocket: WebSocket, response: Response) {
                    val isCurrent: Boolean
                    synchronized(lock) {
                        isCurrent = activeWebSocket === webSocket && running.get()
                        if (isCurrent) {
                            backoffMs = INITIAL_BACKOFF_MS
                        }
                    }
                    if (!isCurrent) {
                        webSocket.close(1000, "Stale socket")
                        return
                    }
                    TransferTracker.setConnectionState(ConnectionState.CONNECTED)
                    DebugEventLog.log("WS", "Connected to ${cfg.macName.ifBlank { cfg.host }}")
                    sendDeviceInfo(webSocket)
                }

                override fun onMessage(webSocket: WebSocket, text: String) {
                    val msg = parseServerMessage(text) ?: return
                    val cfgNow = currentConfig
                    if (cfgNow.paused) {
                        DebugEventLog.log("WS", "Ignored message while paused")
                        return
                    }
                    when (msg) {
                        is ServerMessage.Text -> {
                            scope.launch {
                                runCatching {
                                    mediaSaver.saveTextToClipboard(msg.text)
                                    TransferTracker.recordMessage("Clipboard updated from Mac")
                                }.onFailure { err ->
                                    DebugEventLog.log("WS", "Clipboard write error: ${err.message}")
                                    TransferTracker.recordMessage(
                                        "Clipboard error: ${err.message ?: "unknown"}",
                                        success = false
                                    )
                                }
                            }
                        }

                        is ServerMessage.Offer -> {
                            DebugEventLog.log("WS", "Offer received: ${msg.filename} (${formatMb(msg.size)})")
                            scope.launch {
                                handleIncomingOffer(webSocket, cfgNow, msg)
                            }
                        }
                    }
                }

                override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
                    DebugEventLog.log("WS", "Closing ($code): ${reason.ifBlank { "no reason" }}")
                    webSocket.close(1000, null)
                }

                override fun onClosed(webSocket: WebSocket, code: Int, reason: String) {
                    DebugEventLog.log("WS", "Disconnected ($code)")
                    handleDisconnect(webSocket)
                }

                override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                    DebugEventLog.log("WS", "Connection failure: ${t.message ?: response?.code ?: "unknown"}")
                    handleDisconnect(webSocket)
                }
            })
        }
        prevWsToCancel?.cancel()
    }

    private fun handleDisconnect(webSocket: WebSocket) {
        synchronized(lock) {
            if (activeWebSocket !== webSocket) {
                return
            }
            activeWebSocket = null
            if (!running.get()) {
                TransferTracker.setConnectionState(ConnectionState.DISCONNECTED)
                return
            }
            TransferTracker.setConnectionState(ConnectionState.DISCONNECTED)
            val delayMs = backoffMs
            backoffMs = (backoffMs * 2L).coerceAtMost(MAX_BACKOFF_MS)
            if (reconnectJob?.isActive == true) return
            reconnectJob = scope.launch {
                delay(delayMs)
                connectWebSocket()
            }
        }
    }

    private fun sendDeviceInfo(webSocket: WebSocket? = activeWebSocket) {
        val ws = webSocket ?: return
        val freeBytes = mediaSaver.availableStorageBytes()
        ws.send(buildDeviceInfoJson(freeBytes, currentFsServerInfo, currentPhotoServerInfo))
    }

    private suspend fun handleIncomingOffer(
        webSocket: WebSocket,
        cfg: ConfigSnapshot,
        offer: ServerMessage.Offer
    ) {
        val availableBytes = mediaSaver.availableStorageBytes()
        if (!hasSufficientStorage(availableBytes, offer.size)) {
            val requiredBytes = safeRequiredBytes(offer.size)
            webSocket.send(
                buildTransferRejectedJson(
                    id = offer.id,
                    reason = "insufficient_space",
                    availableBytes = availableBytes,
                    requiredBytes = requiredBytes
                )
            )
            TransferTracker.finishTransfer(
                id = offer.id,
                direction = TransferDirection.DOWNLOAD,
                filename = offer.filename,
                success = false,
                message = "Insufficient device storage for ${offer.filename}"
            )
            sendDeviceInfo(webSocket)
            return
        }

        downloadOffer(cfg, offer)
        sendDeviceInfo(activeWebSocket)
    }

    private suspend fun downloadOffer(cfg: ConfigSnapshot, offer: ServerMessage.Offer) {
        val url = "${buildHttpBaseUrl(cfg.host, cfg.port)}/transfer/${offer.id}"
        val request = Request.Builder()
            .url(url)
            .get()
            .header("Authorization", "Bearer ${cfg.token}")
            .build()

        val call = client.newCall(request)
        TransferTracker.startTransfer(
            id = offer.id,
            direction = TransferDirection.DOWNLOAD,
            filename = offer.filename,
            totalBytes = offer.size,
            mime = offer.mime,
            trackInBatch = true,
            folderTarget = if (offer.kind == OfferKind.IMAGE) SavedFolderTarget.PICTURES else SavedFolderTarget.DOWNLOADS
        )
        TransferTracker.registerCancellable(offer.id) {
            call.cancel()
        }

        try {
            val response = withContext(Dispatchers.IO) { call.execute() }
            response.use { resp ->
                if (!resp.isSuccessful) {
                    throw IOException("HTTP ${resp.code} downloading ${offer.filename}")
                }
                val body = resp.body ?: throw IOException("Empty response body")
                val totalBytes = body.contentLength().takeIf { it > 0 } ?: offer.size
                val stream = body.byteStream()
                val saved = when (offer.kind) {
                    OfferKind.IMAGE -> mediaSaver.saveImage(
                        filename = offer.filename,
                        mime = offer.mime,
                        totalBytes = totalBytes,
                        inputStream = stream,
                        onProgress = { bytes ->
                            TransferTracker.updateProgress(offer.id, bytes, totalBytes)
                        },
                        isCancelled = {
                            TransferTracker.isCancelled(offer.id) || call.isCanceled()
                        }
                    )

                    OfferKind.FILE -> mediaSaver.saveFile(
                        filename = offer.filename,
                        mime = offer.mime,
                        totalBytes = totalBytes,
                        inputStream = stream,
                        onProgress = { bytes ->
                            TransferTracker.updateProgress(offer.id, bytes, totalBytes)
                        },
                        isCancelled = {
                            TransferTracker.isCancelled(offer.id) || call.isCanceled()
                        }
                    )
                }

                val actionText = if (offer.kind == OfferKind.IMAGE) {
                    "Copied image ${saved.displayName}"
                } else {
                    "Saved ${saved.displayName}"
                }
                TransferTracker.finishTransfer(
                    id = offer.id,
                    direction = TransferDirection.DOWNLOAD,
                    filename = saved.displayName,
                    success = true,
                    message = actionText
                )
            }
        } catch (t: Throwable) {
            val cancelled = t is CancellationException ||
                TransferTracker.isCancelled(offer.id) ||
                call.isCanceled()
            val message = if (cancelled) {
                "Cancelled ${offer.filename}"
            } else {
                "Download failed: ${t.message ?: "network error"}"
            }
            TransferTracker.finishTransfer(
                id = offer.id,
                direction = TransferDirection.DOWNLOAD,
                filename = offer.filename,
                success = false,
                message = message
            )
        } finally {
            TransferTracker.unregisterCancellable(offer.id)
        }
    }

    suspend fun uploadClip(config: ConfigSnapshot, clip: OutboundClip) {
        if (!config.isPaired) {
            TransferTracker.recordMessage("Pair TailClip with your Mac first", success = false)
            return
        }
        val transferId = UUID.randomUUID().toString()
        val url = "${buildHttpBaseUrl(config.host, config.port)}/clip"
        val deviceHeader = encodeHeaderValue(deviceDisplayName())

        when (clip) {
            is OutboundClip.Text -> {
                val bytes = clip.text.toByteArray(Charsets.UTF_8)
                val totalBytes = bytes.size.toLong()
                val label = "Clipboard text"
                TransferTracker.startTransfer(
                    transferId,
                    TransferDirection.UPLOAD,
                    label,
                    totalBytes,
                    trackInBatch = false
                )
                val body = CountingStreamRequestBody(
                    mediaType = "text/plain; charset=utf-8".toMediaTypeOrNull(),
                    exactLength = totalBytes,
                    openStream = { bytes.inputStream() },
                    onProgress = { sent -> TransferTracker.updateProgress(transferId, sent, totalBytes) },
                    isCancelled = { TransferTracker.isCancelled(transferId) }
                )
                val reqBuilder = Request.Builder()
                    .url(url)
                    .post(body)
                    .header("Authorization", "Bearer ${config.token}")
                    .header("X-Device-Name", deviceHeader)
                if (totalBytes > 0) {
                    reqBuilder.header("Expect", "100-continue")
                }
                executeUpload(transferId, label, reqBuilder.build())
            }

            is OutboundClip.UriItem -> {
                var tempCacheFile: File? = null
                var displayName = "shared_file"
                try {
                    val resolved = resolveUriMetadata(clip.uri, clip.mimeHint)
                    displayName = resolved.filename
                    val exactSize: Long
                    val streamOpener: () -> InputStream

                    if (resolved.size > 0L) {
                        exactSize = resolved.size
                        streamOpener = {
                            appContext.contentResolver.openInputStream(clip.uri)
                                ?: throw IOException("Unable to open shared URI")
                        }
                    } else {
                        val tmpDir = File(appContext.cacheDir, "upload_tmp").apply { mkdirs() }
                        val tmp = File(tmpDir, "upload-$transferId.tmp")
                        tempCacheFile = tmp
                        exactSize = copyUriToTempFile(clip.uri, tmp)
                        streamOpener = { FileInputStream(tmp) }
                    }

                    TransferTracker.startTransfer(
                        transferId,
                        TransferDirection.UPLOAD,
                        displayName,
                        exactSize,
                        mime = resolved.mime,
                        trackInBatch = true
                    )
                    val body = CountingStreamRequestBody(
                        mediaType = resolved.mime.toMediaTypeOrNull(),
                        exactLength = exactSize,
                        openStream = streamOpener,
                        onProgress = { sent -> TransferTracker.updateProgress(transferId, sent, exactSize) },
                        isCancelled = { TransferTracker.isCancelled(transferId) }
                    )
                    val req = Request.Builder()
                        .url(url)
                        .post(body)
                        .header("Authorization", "Bearer ${config.token}")
                        .header("X-Device-Name", deviceHeader)
                        .header("X-Filename", encodeHeaderValue(displayName))
                        .header("Expect", "100-continue")
                        .build()
                    executeUpload(transferId, displayName, req)
                } catch (t: Throwable) {
                    TransferTracker.finishTransfer(
                        id = transferId,
                        direction = TransferDirection.UPLOAD,
                        filename = displayName,
                        success = false,
                        message = "Upload failed: ${t.message ?: "cannot read file"}"
                    )
                } finally {
                    tempCacheFile?.let { runCatching { it.delete() } }
                }
            }
        }
    }

    private suspend fun executeUpload(
        transferId: String,
        displayName: String,
        request: Request
    ) {
        val call = client.newCall(request)
        TransferTracker.registerCancellable(transferId) {
            call.cancel()
        }
        try {
            val response = withContext(Dispatchers.IO) { call.execute() }
            response.use { resp ->
                val rawBody = resp.body?.string().orEmpty()
                if (resp.isSuccessful) {
                    DebugEventLog.log("HTTP", "Uploaded $displayName")
                    TransferTracker.finishTransfer(
                        id = transferId,
                        direction = TransferDirection.UPLOAD,
                        filename = displayName,
                        success = true,
                        message = "Sent $displayName to Mac"
                    )
                } else if (resp.code == 507) {
                    val err = parseInsufficientSpaceError(rawBody)
                    val detail = if (err != null) {
                        "Mac storage full (${formatMb(err.availableBytes)} free, need ${formatMb(err.requiredBytes)})"
                    } else {
                        "Mac storage full (HTTP 507)"
                    }
                    DebugEventLog.log("HTTP", "Upload rejected (507): $detail")
                    TransferTracker.finishTransfer(
                        id = transferId,
                        direction = TransferDirection.UPLOAD,
                        filename = displayName,
                        success = false,
                        message = detail
                    )
                } else {
                    DebugEventLog.log("HTTP", "Upload rejected (HTTP ${resp.code}) for $displayName")
                    TransferTracker.finishTransfer(
                        id = transferId,
                        direction = TransferDirection.UPLOAD,
                        filename = displayName,
                        success = false,
                        message = "Upload rejected (HTTP ${resp.code})"
                    )
                }
            }
        } catch (t: Throwable) {
            val cancelled = t is CancellationException ||
                TransferTracker.isCancelled(transferId) ||
                call.isCanceled()
            val message = if (cancelled) {
                "Cancelled $displayName"
            } else {
                "Upload failed: ${t.message ?: "network error"}"
            }
            TransferTracker.finishTransfer(
                id = transferId,
                direction = TransferDirection.UPLOAD,
                filename = displayName,
                success = false,
                message = message
            )
        } finally {
            TransferTracker.unregisterCancellable(transferId)
        }
    }

    private data class UriMetadata(
        val filename: String,
        val mime: String,
        val size: Long
    )

    private fun resolveUriMetadata(uri: Uri, mimeHint: String?): UriMetadata {
        val resolver = appContext.contentResolver
        var name: String? = null
        var size = -1L

        if (uri.scheme == "content") {
            resolver.query(
                uri,
                arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE),
                null,
                null,
                null
            )?.use { cursor ->
                if (cursor.moveToFirst()) {
                    val nameIdx = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                    if (nameIdx >= 0 && !cursor.isNull(nameIdx)) {
                        name = cursor.getString(nameIdx)
                    }
                    val sizeIdx = cursor.getColumnIndex(OpenableColumns.SIZE)
                    if (sizeIdx >= 0 && !cursor.isNull(sizeIdx)) {
                        size = cursor.getLong(sizeIdx)
                    }
                }
            }
        } else if (uri.scheme == "file") {
            val file = uri.path?.let { File(it) }
            if (file != null && file.exists()) {
                name = file.name
                size = file.length()
            }
        }

        val decodedSegment = uri.lastPathSegment
            ?.let { Uri.decode(it) }
            ?.substringAfterLast('/')
            ?.substringAfterLast(':')
            ?.takeIf { it.isNotBlank() }
        val fallbackName = decodedSegment ?: "shared_file"
        val cleanName = MediaSaver.sanitizeFilename(name ?: fallbackName, "shared_file")
        val resolvedMime = resolver.getType(uri)
            ?: mimeHint?.takeIf { it.isNotBlank() && it != "*/*" }
            ?: "application/octet-stream"
        return UriMetadata(cleanName, resolvedMime, size)
    }

    private fun copyUriToTempFile(uri: Uri, tempFile: File): Long {
        val input = appContext.contentResolver.openInputStream(uri)
            ?: throw IOException("Unable to open shared URI")
        var total = 0L
        input.use { stream ->
            FileOutputStream(tempFile).use { out ->
                val buffer = ByteArray(MediaSaver.CHUNK_SIZE_BYTES)
                while (true) {
                    val read = stream.read(buffer)
                    if (read <= 0) break
                    out.write(buffer, 0, read)
                    total += read
                }
                out.flush()
            }
        }
        return total
    }

    private fun deviceDisplayName(): String {
        val manufacturer = Build.MANUFACTURER?.trim().orEmpty()
        val model = Build.MODEL?.trim().orEmpty()
        return when {
            model.isEmpty() -> "Android"
            manufacturer.isNotEmpty() && !model.startsWith(manufacturer, ignoreCase = true) ->
                "$manufacturer $model"
            else -> model
        }
    }

    private class CountingStreamRequestBody(
        private val mediaType: MediaType?,
        private val exactLength: Long,
        private val openStream: () -> InputStream,
        private val onProgress: (Long) -> Unit,
        private val isCancelled: () -> Boolean
    ) : RequestBody() {

        override fun contentType(): MediaType? = mediaType

        override fun contentLength(): Long = exactLength

        override fun isOneShot(): Boolean = true

        override fun writeTo(sink: BufferedSink) {
            val buffer = ByteArray(MediaSaver.CHUNK_SIZE_BYTES)
            var sent = 0L
            var lastEmitMs = 0L
            openStream().use { input ->
                while (true) {
                    if (isCancelled()) {
                        throw IOException("Upload cancelled")
                    }
                    val read = input.read(buffer)
                    if (read <= 0) break
                    sink.write(buffer, 0, read)
                    sent += read
                    val now = System.currentTimeMillis()
                    if (now - lastEmitMs >= 100L) {
                        lastEmitMs = now
                        onProgress(sent)
                    }
                }
                sink.flush()
                onProgress(sent)
            }
        }
    }

    companion object {
        private const val INITIAL_BACKOFF_MS = 1_000L
        private const val MAX_BACKOFF_MS = 30_000L

        fun buildWsUrl(host: String, port: Int): String =
            "ws://${formatHost(host)}:$port/ws"

        fun buildHttpBaseUrl(host: String, port: Int): String =
            "http://${formatHost(host)}:$port"

        fun encodeHeaderValue(value: String): String =
            TailClipConfig.percentEncodeUtf8(value)

        fun buildDeviceInfoJson(
            freeBytes: Long,
            fsServer: FsServerInfo? = null,
            photoServer: PhotoServerInfo? = null
        ): String {
            val activeShares = fsServer?.shares?.filter { it.isActive }.orEmpty()
            val caps = JSONArray().put("clipboard")
            val obj = JSONObject()
                .put("type", "device_info")
                .put("free_bytes", freeBytes)

            if (fsServer != null && activeShares.isNotEmpty()) {
                caps.put("fs-explorer")
                val sharesArr = JSONArray()
                for (share in activeShares) {
                    sharesArr.put(
                        JSONObject()
                            .put("id", share.id)
                            .put("name", share.name)
                            .put("mode", ShareConfigStore.coerceMode(share.id, share.mode).wireValue)
                    )
                }
                obj.put(
                    "fs_server",
                    JSONObject()
                        .put("host", fsServer.host)
                        .put("port", fsServer.port)
                        .put("shares", sharesArr)
                )
            }

            val photoInfo = photoServer
            if (photoInfo != null && photoInfo.host.isNotBlank() && photoInfo.port > 0) {
                caps.put("photo-explorer")
                obj.put(
                    "photo_server",
                    JSONObject()
                        .put("host", photoInfo.host)
                        .put("port", photoInfo.port)
                        .put("access_mode", photoInfo.accessMode)
                )
            }

            obj.put("capabilities", caps)
            return obj.toString()
        }

        fun buildTransferRejectedJson(
            id: String,
            reason: String,
            availableBytes: Long,
            requiredBytes: Long
        ): String {
            return JSONObject()
                .put("type", "transfer_rejected")
                .put("id", id)
                .put("reason", reason)
                .put("available_bytes", availableBytes)
                .put("required_bytes", requiredBytes)
                .toString()
        }

        fun parseServerMessage(rawJson: String): ServerMessage? {
            return try {
                val obj = JSONObject(rawJson)
                when (obj.optString("type")) {
                    "text" -> {
                        if (!obj.has("text")) return null
                        ServerMessage.Text(
                            text = obj.getString("text"),
                            sha256 = obj.optString("sha256", "")
                        )
                    }

                    "image" -> {
                        val id = obj.optString("id", "")
                        val size = obj.optLong("size", -1L)
                        if (id.isEmpty() || size < 0L) return null
                        ServerMessage.Offer(
                            kind = OfferKind.IMAGE,
                            id = id,
                            filename = obj.optString("filename", "image.png"),
                            mime = obj.optString("mime", "image/png"),
                            size = size
                        )
                    }

                    "file" -> {
                        val id = obj.optString("id", "")
                        val size = obj.optLong("size", -1L)
                        if (id.isEmpty() || size < 0L) return null
                        ServerMessage.Offer(
                            kind = OfferKind.FILE,
                            id = id,
                            filename = obj.optString("filename", "file.bin"),
                            mime = obj.optString("mime", "application/octet-stream"),
                            size = size
                        )
                    }

                    else -> null
                }
            } catch (_: Exception) {
                null
            }
        }

        fun parseInsufficientSpaceError(rawJson: String): InsufficientSpaceError? {
            return try {
                val obj = JSONObject(rawJson)
                val err = obj.optString("error", "")
                if (err.isEmpty()) return null
                InsufficientSpaceError(
                    error = err,
                    availableBytes = obj.optLong("available_bytes", 0L),
                    requiredBytes = obj.optLong("required_bytes", 0L)
                )
            } catch (_: Exception) {
                null
            }
        }

        fun hasSufficientStorage(availableBytes: Long, payloadSize: Long): Boolean {
            if (payloadSize < 0L) return false
            if (payloadSize > Long.MAX_VALUE - MediaSaver.STORAGE_HEADROOM_BYTES) return false
            return availableBytes >= payloadSize + MediaSaver.STORAGE_HEADROOM_BYTES
        }

        fun safeRequiredBytes(payloadSize: Long): Long {
            val safeSize = payloadSize.coerceAtLeast(0L)
            return if (safeSize > Long.MAX_VALUE - MediaSaver.STORAGE_HEADROOM_BYTES) {
                Long.MAX_VALUE
            } else {
                safeSize + MediaSaver.STORAGE_HEADROOM_BYTES
            }
        }

        fun formatMb(bytes: Long): String =
            String.format("%.1f MB", bytes / (1024.0 * 1024.0))

        private fun formatHost(host: String): String {
            val clean = host.trim()
            return if (clean.contains(':') && !clean.startsWith("[")) "[$clean]" else clean
        }
    }
}
