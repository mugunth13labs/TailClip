package com.mugunth13labs.tailclip

import android.app.Activity
import android.content.Intent
import android.os.Build
import android.os.Bundle
import android.widget.Toast
import androidx.appcompat.app.AppCompatActivity
import androidx.core.content.ContextCompat
import androidx.lifecycle.lifecycleScope
import kotlinx.coroutines.launch

class ProcessTextActivity : AppCompatActivity() {

    override fun onCreate(savedInstanceState: Bundle?) {
        disableTransitions()
        super.onCreate(savedInstanceState)

        val selectedText = intent?.getCharSequenceExtra(Intent.EXTRA_PROCESS_TEXT)?.toString()
        if (selectedText.isNullOrEmpty()) {
            finishSilently()
            return
        }

        lifecycleScope.launch {
            val snapshot = TailClipConfig(this@ProcessTextActivity).current()
            if (!snapshot.isPaired) {
                Toast.makeText(
                    this@ProcessTextActivity,
                    getString(R.string.pair_first_toast),
                    Toast.LENGTH_SHORT
                ).show()
                finishSilently()
                return@launch
            }

            TransferTracker.recordSentText(selectedText)
            DebugEventLog.log("PROC", "SendToMac dispatched (${selectedText.length} chars)")

            val serviceIntent = Intent(this@ProcessTextActivity, SyncService::class.java).apply {
                action = SyncService.ACTION_SEND_CLIPBOARD_TEXT
                putExtra(Intent.EXTRA_TEXT, selectedText)
            }
            runCatching {
                ContextCompat.startForegroundService(this@ProcessTextActivity, serviceIntent)
                Toast.makeText(
                    this@ProcessTextActivity,
                    "Sent to Mac",
                    Toast.LENGTH_SHORT
                ).show()
            }.onFailure { err ->
                DebugEventLog.log("PROC", "SendToMac failed: ${err.message}")
                Toast.makeText(
                    this@ProcessTextActivity,
                    "Failed to send to Mac",
                    Toast.LENGTH_SHORT
                ).show()
            }

            finishSilently()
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
}
