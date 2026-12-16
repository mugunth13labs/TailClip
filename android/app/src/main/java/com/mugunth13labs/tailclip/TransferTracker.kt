package com.mugunth13labs.tailclip

import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import java.security.MessageDigest
import java.util.concurrent.ConcurrentHashMap

enum class ConnectionState {
    NOT_PAIRED,
    DISCONNECTED,
    CONNECTING,
    CONNECTED,
    PAUSED
}

enum class TransferDirection {
    UPLOAD,
    DOWNLOAD
}

enum class SavedFolderTarget {
    PICTURES,
    DOWNLOADS
}

data class TransferBatch(
    val direction: TransferDirection,
    val totalCount: Int,
    val completedCount: Int = 0,
    val failedCount: Int = 0,
    val cancelledCount: Int = 0,
    val currentFilename: String = "",
    val bytesTransferred: Long = 0L,
    val totalBytes: Long = 0L,
    val folderTarget: SavedFolderTarget = SavedFolderTarget.DOWNLOADS,
    val mimeTypes: List<String> = emptyList()
) {
    val isActive: Boolean
        get() = (completedCount + failedCount + cancelledCount) < totalCount

    val percent: Int
        get() = if (totalBytes > 0) {
            ((bytesTransferred * 100L) / totalBytes).toInt().coerceIn(0, 100)
        } else {
            0
        }
}

data class ActiveTransfer(
    val id: String,
    val direction: TransferDirection,
    val filename: String,
    val bytesTransferred: Long,
    val totalBytes: Long
) {
    val percent: Int
        get() = if (totalBytes > 0) {
            ((bytesTransferred * 100L) / totalBytes).toInt().coerceIn(0, 100)
        } else {
            0
        }
}

data class TransferOutcome(
    val id: String,
    val direction: TransferDirection,
    val filename: String,
    val success: Boolean,
    val message: String,
    val timestampMs: Long = System.currentTimeMillis()
)

data class TrackerState(
    val serviceRunning: Boolean = false,
    val isPaired: Boolean = false,
    val connectionState: ConnectionState = ConnectionState.NOT_PAIRED,
    val paused: Boolean = false,
    val macName: String = "",
    val host: String = "",
    val port: Int = TailClipConfig.DEFAULT_PORT,
    val activeTransfer: ActiveTransfer? = null,
    val lastOutcome: TransferOutcome? = null,
    val transferBatch: TransferBatch? = null
)

object TransferTracker {

    private val _state = MutableStateFlow(TrackerState())
    val state: StateFlow<TrackerState> = _state.asStateFlow()

    private val cancellables = ConcurrentHashMap<String, () -> Unit>()
    private val cancelledIds = ConcurrentHashMap.newKeySet<String>()
    private val clipEchoLock = Any()

    @Volatile
    private var lastInboundTextHash: String? = null

    @Volatile
    private var lastInboundTextAtMs: Long = 0L

    @Volatile
    private var lastSentTextHash: String? = null

    fun sha256Hex(text: String): String {
        val digest = MessageDigest.getInstance("SHA-256").digest(text.toByteArray(Charsets.UTF_8))
        return digest.joinToString("") { "%02x".format(it) }
    }

    fun recordInboundText(text: String) {
        val hash = sha256Hex(text)
        val now = System.currentTimeMillis()
        synchronized(clipEchoLock) {
            lastInboundTextHash = hash
            lastInboundTextAtMs = now
        }
    }

    fun recordSentText(text: String) {
        val hash = sha256Hex(text)
        synchronized(clipEchoLock) {
            lastSentTextHash = hash
        }
    }

    fun shouldSuppressOutboundText(text: String): Boolean {
        val hash = sha256Hex(text)
        synchronized(clipEchoLock) {
            if (hash == lastInboundTextHash) {
                lastInboundTextHash = null
                return true
            }
            if (hash == lastSentTextHash) {
                return true
            }
            return false
        }
    }

    fun isWithinInboundEchoWindow(windowMs: Long = 1200L): Boolean {
        val ts = lastInboundTextAtMs
        if (ts == 0L) return false
        return (System.currentTimeMillis() - ts) <= windowMs
    }

    fun updateFromConfig(snapshot: ConfigSnapshot) {
        _state.update { current ->
            val conn = when {
                !snapshot.isPaired -> ConnectionState.NOT_PAIRED
                !current.serviceRunning -> ConnectionState.DISCONNECTED
                snapshot.paused && current.connectionState == ConnectionState.CONNECTED -> ConnectionState.PAUSED
                !snapshot.paused && current.connectionState == ConnectionState.PAUSED -> ConnectionState.CONNECTED
                else -> current.connectionState
            }
            current.copy(
                isPaired = snapshot.isPaired,
                paused = snapshot.paused,
                macName = snapshot.macName,
                host = snapshot.host,
                port = snapshot.port,
                connectionState = conn
            )
        }
    }

    fun setServiceRunning(running: Boolean) {
        _state.update { current ->
            val conn = when {
                !current.isPaired -> ConnectionState.NOT_PAIRED
                !running -> ConnectionState.DISCONNECTED
                else -> current.connectionState
            }
            current.copy(serviceRunning = running, connectionState = conn)
        }
    }

    fun setConnectionState(newState: ConnectionState) {
        _state.update { current ->
            val effective = when {
                !current.isPaired -> ConnectionState.NOT_PAIRED
                !current.serviceRunning -> ConnectionState.DISCONNECTED
                current.paused && newState == ConnectionState.CONNECTED -> ConnectionState.PAUSED
                else -> newState
            }
            current.copy(connectionState = effective)
        }
    }

    private data class FileProgress(val bytes: Long, val total: Long, val mime: String)
    private val fileProgressMap = ConcurrentHashMap<String, FileProgress>()

    fun prepareBatch(direction: TransferDirection, totalCount: Int, trackInBatch: Boolean = true) {
        if (!trackInBatch) return
        fileProgressMap.clear()
        _state.update {
            it.copy(
                transferBatch = TransferBatch(
                    direction = direction,
                    totalCount = totalCount,
                    folderTarget = SavedFolderTarget.DOWNLOADS
                )
            )
        }
    }

    fun clearTransferBatch() {
        fileProgressMap.clear()
        _state.update { it.copy(transferBatch = null) }
    }

    fun startTransfer(
        id: String,
        direction: TransferDirection,
        filename: String,
        totalBytes: Long,
        mime: String = "",
        trackInBatch: Boolean = true
    ) {
        cancelledIds.remove(id)
        _state.update { current ->
            val active = ActiveTransfer(
                id = id,
                direction = direction,
                filename = filename,
                bytesTransferred = 0L,
                totalBytes = totalBytes
            )
            var batch = current.transferBatch
            if (trackInBatch) {
                if (batch == null) {
                    batch = TransferBatch(
                        direction = direction,
                        totalCount = 1,
                        currentFilename = filename,
                        totalBytes = totalBytes,
                        mimeTypes = listOf(mime)
                    )
                } else {
                    batch = batch.copy(currentFilename = filename)
                }
            }
            current.copy(
                activeTransfer = active,
                transferBatch = if (trackInBatch) batch else current.transferBatch
            )
        }
        if (trackInBatch) {
            fileProgressMap[id] = FileProgress(0L, totalBytes, mime)
            recalculateBatch()
        }
    }

    fun updateProgress(id: String, bytesTransferred: Long, totalBytes: Long) {
        _state.update { current ->
            val active = current.activeTransfer
            val updatedActive = if (active != null && active.id == id) {
                active.copy(
                    bytesTransferred = bytesTransferred,
                    totalBytes = if (totalBytes > 0) totalBytes else active.totalBytes
                )
            } else {
                active
            }
            current.copy(activeTransfer = updatedActive)
        }
        if (fileProgressMap.containsKey(id)) {
            val old = fileProgressMap[id]!!
            fileProgressMap[id] = old.copy(
                bytes = bytesTransferred,
                total = if (totalBytes > 0) totalBytes else old.total
            )
            recalculateBatch()
        }
    }

    fun finishTransfer(
        id: String,
        direction: TransferDirection,
        filename: String,
        success: Boolean,
        message: String
    ) {
        cancellables.remove(id)
        cancelledIds.remove(id)
        _state.update { current ->
            val nextActive = if (current.activeTransfer?.id == id) null else current.activeTransfer
            current.copy(
                activeTransfer = nextActive,
                lastOutcome = TransferOutcome(
                    id = id,
                    direction = direction,
                    filename = filename,
                    success = success,
                    message = message
                )
            )
        }
        if (fileProgressMap.containsKey(id)) {
            val old = fileProgressMap[id]!!
            fileProgressMap[id] = old.copy(bytes = old.total.coerceAtLeast(old.bytes))
            recalculateBatchFinished(id, success)
        }
    }

    private fun recalculateBatch() {
        val map = fileProgressMap
        var totalBytesSum = 0L
        var transferredSum = 0L
        val allMimes = mutableListOf<String>()
        for ((_, fp) in map) {
            transferredSum += fp.bytes
            totalBytesSum += fp.total
            allMimes.add(fp.mime)
        }

        _state.update { current ->
            val batch = current.transferBatch ?: return@update current
            val allImages = allMimes.isNotEmpty() && allMimes.all { it.startsWith("image/") }
            val folderTarget = if (allImages) SavedFolderTarget.PICTURES else SavedFolderTarget.DOWNLOADS
            current.copy(
                transferBatch = batch.copy(
                    bytesTransferred = transferredSum,
                    totalBytes = totalBytesSum,
                    folderTarget = folderTarget,
                    mimeTypes = allMimes
                )
            )
        }
    }

    private fun recalculateBatchFinished(id: String, success: Boolean) {
        _state.update { current ->
            val batch = current.transferBatch ?: return@update current
            val cancelled = cancelledIds.contains(id) || isCancelled(id)
            val completed = batch.completedCount + if (success && !cancelled) 1 else 0
            val failed = batch.failedCount + if (!success && !cancelled) 1 else 0
            val canc = batch.cancelledCount + if (cancelled) 1 else 0

            val map = fileProgressMap
            var totalBytesSum = 0L
            var transferredSum = 0L
            val allMimes = mutableListOf<String>()
            for ((_, fp) in map) {
                transferredSum += fp.bytes
                totalBytesSum += fp.total
                allMimes.add(fp.mime)
            }
            val allImages = allMimes.isNotEmpty() && allMimes.all { it.startsWith("image/") }
            val folderTarget = if (allImages) SavedFolderTarget.PICTURES else SavedFolderTarget.DOWNLOADS

            current.copy(
                transferBatch = batch.copy(
                    completedCount = completed,
                    failedCount = failed,
                    cancelledCount = canc,
                    bytesTransferred = transferredSum.coerceAtMost(totalBytesSum.takeIf { it > 0 } ?: transferredSum),
                    totalBytes = totalBytesSum,
                    folderTarget = folderTarget,
                    mimeTypes = allMimes
                )
            )
        }
    }

    fun recordMessage(message: String, success: Boolean = true) {
        _state.update { current ->
            current.copy(
                lastOutcome = TransferOutcome(
                    id = "status",
                    direction = TransferDirection.DOWNLOAD,
                    filename = "",
                    success = success,
                    message = message
                )
            )
        }
    }

    fun registerCancellable(id: String, onCancel: () -> Unit) {
        cancellables[id] = onCancel
    }

    fun unregisterCancellable(id: String) {
        cancellables.remove(id)
    }

    fun isCancelled(id: String): Boolean = cancelledIds.contains(id)

    fun cancelTransfer(id: String) {
        cancelledIds.add(id)
        cancellables.remove(id)?.invoke()
    }

    fun cancelActive() {
        val activeId = _state.value.activeTransfer?.id ?: return
        cancelTransfer(activeId)
    }

    fun cancelAll() {
        cancellables.keys.toList().forEach { cancelTransfer(it) }
    }
}
