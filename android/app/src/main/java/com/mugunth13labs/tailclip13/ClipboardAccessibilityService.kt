package com.mugunth13labs.tailclip13

import android.accessibilityservice.AccessibilityService
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.provider.Settings
import android.view.accessibility.AccessibilityEvent

class ClipboardAccessibilityService : AccessibilityService() {

    private var lastTriggerMs: Long = 0L

    override fun onServiceConnected() {
        super.onServiceConnected()
        isRunning = true
        DebugEventLog.log("A11Y", "Auto-Copy accessibility service connected")
    }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {
        if (event == null) return

        val state = TransferTracker.state.value
        if (!state.isPaired || state.paused) return
        if (TransferTracker.isWithinInboundEchoWindow(1200L)) return

        val pkg = event.packageName?.toString().orEmpty()
        if (pkg == packageName) return

        val matched = when (event.eventType) {
            AccessibilityEvent.TYPE_NOTIFICATION_STATE_CHANGED,
            AccessibilityEvent.TYPE_ANNOUNCEMENT -> {
                val joined = event.text.joinToString(" ") { it?.toString().orEmpty() }
                joined.contains("copied", ignoreCase = true) ||
                    (joined.contains("clipboard", ignoreCase = true) && joined.contains("copy", ignoreCase = true))
            }

            AccessibilityEvent.TYPE_VIEW_CLICKED -> {
                val textJoined = event.text.joinToString(" ") { it?.toString().orEmpty() }
                val desc = event.contentDescription?.toString().orEmpty()
                val combined = "$textJoined $desc".trim()
                combined.isNotEmpty() &&
                    !combined.contains("tailclip", ignoreCase = true) &&
                    (COPY_WORD_REGEX.containsMatchIn(combined) || CUT_WORD_REGEX.containsMatchIn(combined))
            }

            else -> false
        }

        if (!matched) return

        val now = System.currentTimeMillis()
        if (now - lastTriggerMs < DEBOUNCE_MS) return
        lastTriggerMs = now

        val eventName = AccessibilityEvent.eventTypeToString(event.eventType)
        DebugEventLog.log("A11Y", "Copy trigger detected ($eventName from ${pkg.ifBlank { "system" }})")

        val readIntent = Intent(this, ClipboardReadActivity::class.java).apply {
            addFlags(
                Intent.FLAG_ACTIVITY_NEW_TASK or
                    Intent.FLAG_ACTIVITY_NO_ANIMATION or
                    Intent.FLAG_ACTIVITY_EXCLUDE_FROM_RECENTS
            )
        }
        runCatching {
            startActivity(readIntent)
        }.onFailure { err ->
            DebugEventLog.log("A11Y", "Failed to launch clipboard reader: ${err.message}")
        }
    }

    override fun onInterrupt() {
        DebugEventLog.log("A11Y", "Auto-Copy accessibility service interrupted")
    }

    override fun onUnbind(intent: Intent?): Boolean {
        isRunning = false
        DebugEventLog.log("A11Y", "Auto-Copy accessibility service unbound")
        return super.onUnbind(intent)
    }

    override fun onDestroy() {
        isRunning = false
        super.onDestroy()
    }

    companion object {
        private const val DEBOUNCE_MS = 350L
        private val COPY_WORD_REGEX = Regex("\\bcopy\\b", RegexOption.IGNORE_CASE)
        private val CUT_WORD_REGEX = Regex("\\bcut\\b", RegexOption.IGNORE_CASE)

        @Volatile
        var isRunning: Boolean = false
            private set

        fun isEnabledInSettings(context: Context): Boolean {
            if (isRunning) return true
            val enabled = Settings.Secure.getString(
                context.contentResolver,
                Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES
            ) ?: return false
            val component = ComponentName(context, ClipboardAccessibilityService::class.java)
            val fullName = component.flattenToString()
            val shortName = component.flattenToShortString()
            return enabled.split(':').any { entry ->
                entry.equals(fullName, ignoreCase = true) ||
                    entry.equals(shortName, ignoreCase = true)
            }
        }
    }
}
