package com.mugunth13labs.tailclip13

import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter

data class DebugLogEntry(
    val timestampMs: Long,
    val tag: String,
    val message: String
)

object DebugEventLog {
    private const val MAX_ENTRIES = 200
    private val timeFormatter: DateTimeFormatter =
        DateTimeFormatter.ofPattern("HH:mm:ss.SSS").withZone(ZoneId.systemDefault())

    private val lock = Any()
    private val buffer = ArrayDeque<DebugLogEntry>(MAX_ENTRIES)
    private val _entries = MutableStateFlow<List<DebugLogEntry>>(emptyList())
    val entries: StateFlow<List<DebugLogEntry>> = _entries.asStateFlow()

    fun log(tag: String, message: String) {
        val entry = DebugLogEntry(
            timestampMs = System.currentTimeMillis(),
            tag = tag,
            message = message
        )
        val snapshot: List<DebugLogEntry>
        synchronized(lock) {
            if (buffer.size >= MAX_ENTRIES) {
                buffer.removeFirst()
            }
            buffer.addLast(entry)
            snapshot = buffer.toList()
        }
        _entries.value = snapshot
    }

    fun clear() {
        synchronized(lock) {
            buffer.clear()
        }
        _entries.value = emptyList()
    }

    fun formatEntry(entry: DebugLogEntry): String {
        val timeStr = timeFormatter.format(Instant.ofEpochMilli(entry.timestampMs))
        return "$timeStr [${entry.tag}] ${entry.message}"
    }

    fun formatAll(list: List<DebugLogEntry> = _entries.value): String {
        if (list.isEmpty()) return ""
        return list.joinToString("\n") { formatEntry(it) }
    }
}
