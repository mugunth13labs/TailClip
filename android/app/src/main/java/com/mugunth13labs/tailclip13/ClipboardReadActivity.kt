package com.mugunth13labs.tailclip13

import android.app.Activity
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import androidx.appcompat.app.AppCompatActivity
import androidx.core.content.ContextCompat
import java.util.concurrent.atomic.AtomicBoolean

class ClipboardReadActivity : AppCompatActivity() {

    private val handled = AtomicBoolean(false)
    private val handler = Handler(Looper.getMainLooper())
    private val timeoutRunnable = Runnable {
        if (handled.compareAndSet(false, true)) {
            DebugEventLog.log("CLIP", "Clipboard read timed out without focus")
            finishSilently()
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        disableTransitions()
        super.onCreate(savedInstanceState)
        handler.postDelayed(timeoutRunnable, 800L)
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (!hasFocus) return
        if (!handled.compareAndSet(false, true)) return
        handler.removeCallbacks(timeoutRunnable)

        val forceSend = intent?.getBooleanExtra(EXTRA_FORCE_SEND, false) == true
        readAndDispatchClipboard(forceSend)
        finishSilently()
    }

    override fun onDestroy() {
        handler.removeCallbacks(timeoutRunnable)
        super.onDestroy()
    }

    private fun readAndDispatchClipboard(forceSend: Boolean) {
        val clipboard = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
        val clip = runCatching { clipboard.primaryClip }.getOrNull()
        if (clip == null || clip.itemCount == 0) {
            DebugEventLog.log("CLIP", "Clipboard empty")
            return
        }

        val item = clip.getItemAt(0)
        val text = item.text?.toString()
            ?: runCatching { item.coerceToText(this)?.toString() }.getOrNull()

        if (text.isNullOrEmpty()) {
            DebugEventLog.log("CLIP", "Clipboard has no plain text")
            return
        }

        if (!forceSend && TransferTracker.shouldSuppressOutboundText(text)) {
            DebugEventLog.log("CLIP", "Suppressed echo/duplicate clipboard text (${text.length} chars)")
            return
        }

        TransferTracker.recordSentText(text)
        DebugEventLog.log("CLIP", "Sending clipboard text (${text.length} chars)")

        val serviceIntent = Intent(this, SyncService::class.java).apply {
            action = SyncService.ACTION_SEND_CLIPBOARD_TEXT
            putExtra(Intent.EXTRA_TEXT, text)
        }
        runCatching {
            ContextCompat.startForegroundService(this, serviceIntent)
        }.onFailure { err ->
            DebugEventLog.log("CLIP", "Failed to dispatch clipboard text: ${err.message}")
        }
    }

    private fun finishSilently() {
        finish()
        disableTransitions()
    }

    private fun disableTransitions() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            overrideActivityTransition(Activity.OVERRIDE_TRANSITION_OPEN, 0, 0)
            overrideActivityTransition(Activity.OVERRIDE_TRANSITION_CLOSE, 0, 0)
        } else {
            @Suppress("DEPRECATION")
            overridePendingTransition(0, 0)
        }
    }

    companion object {
        const val EXTRA_FORCE_SEND = "force_send"
    }
}
