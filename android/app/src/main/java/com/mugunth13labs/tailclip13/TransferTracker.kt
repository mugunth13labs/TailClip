package com.mugunth13labs.tailclip13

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
    val lastOutcome: TransferOutcome? = null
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

    fun startTransfer(
        id: String,
        direction: TransferDirection,
        filename: String,
        totalBytes: Long
    ) {
        cancelledIds.remove(id)
        _state.update {
            it.copy(
                activeTransfer = ActiveTransfer(
                    id = id,
                    direction = direction,
                    filename = filename,
                    bytesTransferred = 0L,
                    totalBytes = totalBytes
                )
            )
        }
    }

    fun updateProgress(id: String, bytesTransferred: Long, totalBytes: Long) {
        _state.update { current ->
            val active = current.activeTransfer
            if (active != null && active.id == id) {
                current.copy(
                    activeTransfer = active.copy(
                        bytesTransferred = bytesTransferred,
                        totalBytes = if (totalBytes > 0) totalBytes else active.totalBytes
                    )
                )
            } else {
                current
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
