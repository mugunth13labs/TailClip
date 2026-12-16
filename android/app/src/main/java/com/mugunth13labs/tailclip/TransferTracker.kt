package com.mugunth13labs.tailclip

import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import java.security.MessageDigest
import java.util.concurrent.ConcurrentHashMap

import java.util.concurrent.atomic.AtomicLong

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
    val batchId: Long = 0L,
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
    private val batchLock = Any()
    private val batchIdGenerator = AtomicLong(0L)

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

    private data class FileProgress(
        val bytes: Long,
        val total: Long,
        val mime: String,
        val folderTarget: SavedFolderTarget
    )

    private val fileProgressMap = LinkedHashMap<String, FileProgress>()

    private fun resolveFolderTarget(mime: String, explicitTarget: SavedFolderTarget?): SavedFolderTarget {
        if (explicitTarget != null) return explicitTarget
        return if (mime.startsWith("image/")) SavedFolderTarget.PICTURES else SavedFolderTarget.DOWNLOADS
    }

    private fun computeBatchMetrics(): Triple<Long, Long, Pair<SavedFolderTarget, List<String>>> {
        var totalBytesSum = 0L
        var transferredSum = 0L
        val allMimes = ArrayList<String>(fileProgressMap.size)
        var allPictures = fileProgressMap.isNotEmpty()
        for ((_, fp) in fileProgressMap) {
            transferredSum += fp.bytes
            totalBytesSum += fp.total
            allMimes.add(fp.mime)
            if (fp.folderTarget != SavedFolderTarget.PICTURES) {
                allPictures = false
            }
        }
        val folderTarget = if (allPictures) SavedFolderTarget.PICTURES else SavedFolderTarget.DOWNLOADS
        return Triple(transferredSum, totalBytesSum, folderTarget to allMimes)
    }

    fun prepareBatch(direction: TransferDirection, totalCount: Int, trackInBatch: Boolean = true) {
        if (!trackInBatch) return
        synchronized(batchLock) {
            fileProgressMap.clear()
            val batchId = batchIdGenerator.incrementAndGet()
            _state.update {
                it.copy(
                    transferBatch = TransferBatch(
                        batchId = batchId,
                        direction = direction,
                        totalCount = totalCount.coerceAtLeast(1),
                        folderTarget = SavedFolderTarget.DOWNLOADS
                    )
                )
            }
        }
    }

    fun clearTransferBatch() {
        synchronized(batchLock) {
            fileProgressMap.clear()
            _state.update { it.copy(transferBatch = null) }
        }
    }

    fun startTransfer(
        id: String,
        direction: TransferDirection,
        filename: String,
        totalBytes: Long,
        mime: String = "",
        trackInBatch: Boolean = true,
        folderTarget: SavedFolderTarget? = null
    ) {
        cancelledIds.remove(id)
        val active = ActiveTransfer(
            id = id,
            direction = direction,
            filename = filename,
            bytesTransferred = 0L,
            totalBytes = totalBytes
        )
        if (!trackInBatch) {
            _state.update { it.copy(activeTransfer = active) }
            return
        }

        synchronized(batchLock) {
            val existing = _state.value.transferBatch
            val startingFresh = existing == null || !existing.isActive || existing.direction != direction
            if (startingFresh) {
                fileProgressMap.clear()
            }
            val resolvedTarget = resolveFolderTarget(mime, folderTarget)
            fileProgressMap[id] = FileProgress(0L, totalBytes, mime, resolvedTarget)

            val (transferredSum, totalBytesSum, targetAndMimes) = computeBatchMetrics()
            val (batchTarget, allMimes) = targetAndMimes

            val updatedBatch = if (startingFresh) {
                TransferBatch(
                    batchId = batchIdGenerator.incrementAndGet(),
                    direction = direction,
                    totalCount = 1,
                    currentFilename = filename,
                    bytesTransferred = transferredSum,
                    totalBytes = totalBytesSum,
                    folderTarget = batchTarget,
                    mimeTypes = allMimes
                )
            } else {
                existing!!.copy(
                    totalCount = maxOf(existing.totalCount, fileProgressMap.size),
                    currentFilename = filename,
                    bytesTransferred = transferredSum,
                    totalBytes = totalBytesSum,
                    folderTarget = batchTarget,
                    mimeTypes = allMimes
                )
            }

            _state.update { current ->
                current.copy(
                    activeTransfer = active,
                    transferBatch = updatedBatch
                )
            }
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
        synchronized(batchLock) {
            val old = fileProgressMap[id] ?: return
            fileProgressMap[id] = old.copy(
                bytes = bytesTransferred,
                total = if (totalBytes > 0) totalBytes else old.total
            )
            val (transferredSum, totalBytesSum, targetAndMimes) = computeBatchMetrics()
            val (batchTarget, allMimes) = targetAndMimes
            _state.update { current ->
                val batch = current.transferBatch ?: return@update current
                current.copy(
                    transferBatch = batch.copy(
                        bytesTransferred = transferredSum,
                        totalBytes = totalBytesSum,
                        folderTarget = batchTarget,
                        mimeTypes = allMimes
                    )
                )
            }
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
        val wasCancelled = cancelledIds.remove(id)
        synchronized(batchLock) {
            val tracked = fileProgressMap[id]
            if (tracked != null && success && !wasCancelled) {
                fileProgressMap[id] = tracked.copy(bytes = tracked.total.coerceAtLeast(tracked.bytes))
            }
            val metrics = if (tracked != null) computeBatchMetrics() else null

            _state.update { current ->
                val nextActive = if (current.activeTransfer?.id == id) null else current.activeTransfer
                val nextBatch = if (tracked != null && metrics != null) {
                    val batch = current.transferBatch
                    if (batch != null) {
                        val completed = batch.completedCount + if (success && !wasCancelled) 1 else 0
                        val failed = batch.failedCount + if (!success && !wasCancelled) 1 else 0
                        val canc = batch.cancelledCount + if (wasCancelled) 1 else 0
                        val (transferredSum, totalBytesSum, targetAndMimes) = metrics
                        val (batchTarget, allMimes) = targetAndMimes
                        batch.copy(
                            completedCount = completed,
                            failedCount = failed,
                            cancelledCount = canc,
                            currentFilename = filename.ifBlank { batch.currentFilename },
                            bytesTransferred = transferredSum.coerceAtMost(totalBytesSum.takeIf { it > 0 } ?: transferredSum),
                            totalBytes = totalBytesSum,
                            folderTarget = batchTarget,
                            mimeTypes = allMimes
                        )
                    } else {
                        null
                    }
                } else {
                    current.transferBatch
                }
                current.copy(
                    activeTransfer = nextActive,
                    lastOutcome = TransferOutcome(
                        id = id,
                        direction = direction,
                        filename = filename,
                        success = success,
                        message = message
                    ),
                    transferBatch = nextBatch
                )
            }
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
