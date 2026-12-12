package com.mugunth13labs.tailclip13

import android.content.ClipData
import android.content.Intent
import android.net.Uri
import android.os.Bundle
import android.widget.Toast
import androidx.appcompat.app.AppCompatActivity
import androidx.core.content.ContextCompat
import androidx.core.content.IntentCompat
import androidx.lifecycle.lifecycleScope
import kotlinx.coroutines.launch

class ShareActivity : AppCompatActivity() {

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)

        val incoming = intent
        if (incoming == null) {
            finish()
            return
        }

        lifecycleScope.launch {
            val snapshot = TailClipConfig(this@ShareActivity).current()
            if (!snapshot.isPaired) {
                Toast.makeText(
                    this@ShareActivity,
                    getString(R.string.pair_first_toast),
                    Toast.LENGTH_LONG
                ).show()
                finish()
                return@launch
            }

            val uris = collectSharedUris(incoming)
            val sharedText = incoming.getStringExtra(Intent.EXTRA_TEXT)
            if (uris.isEmpty() && sharedText.isNullOrEmpty()) {
                finish()
                return@launch
            }

            val serviceAction = if (incoming.action == Intent.ACTION_SEND_MULTIPLE) {
                SyncService.ACTION_SHARE_SEND_MULTIPLE
            } else {
                SyncService.ACTION_SHARE_SEND
            }

            val serviceIntent = Intent(this@ShareActivity, SyncService::class.java).apply {
                action = serviceAction
                type = incoming.type
                if (!sharedText.isNullOrEmpty()) {
                    putExtra(Intent.EXTRA_TEXT, sharedText)
                }
                incoming.getStringExtra(Intent.EXTRA_SUBJECT)?.let {
                    putExtra(Intent.EXTRA_SUBJECT, it)
                }
                if (uris.isNotEmpty()) {
                    val clip = ClipData.newRawUri("tailclip13_share", uris.first())
                    for (i in 1 until uris.size) {
                        clip.addItem(ClipData.Item(uris[i]))
                    }
                    clipData = clip
                    addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                }
            }

            DebugEventLog.log("SHARE", "Dispatching ${uris.size} URI(s) / text=${!sharedText.isNullOrEmpty()} to SyncService")
            ContextCompat.startForegroundService(this@ShareActivity, serviceIntent)
            finish()
        }
    }

    private fun collectSharedUris(intent: Intent): List<Uri> {
        val result = ArrayList<Uri>()
        val seen = LinkedHashSet<Uri>()

        val clipData = intent.clipData
        if (clipData != null) {
            for (i in 0 until clipData.itemCount) {
                val uri = clipData.getItemAt(i).uri
                if (uri != null && seen.add(uri)) {
                    result.add(uri)
                }
            }
        }

        if (intent.action == Intent.ACTION_SEND_MULTIPLE) {
            val list = IntentCompat.getParcelableArrayListExtra(
                intent,
                Intent.EXTRA_STREAM,
                Uri::class.java
            )
            list?.forEach { uri ->
                if (seen.add(uri)) result.add(uri)
            }
        } else {
            val single = IntentCompat.getParcelableExtra(
                intent,
                Intent.EXTRA_STREAM,
                Uri::class.java
            )
            if (single != null && seen.add(single)) {
                result.add(single)
            }
        }

        return result
    }
}
