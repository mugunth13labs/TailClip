package com.mugunth13labs.tailclip13

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.Uri
import android.os.IBinder
import android.service.quicksettings.TileService
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import androidx.core.content.IntentCompat
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.launch
import java.util.concurrent.atomic.AtomicBoolean

class SyncService : Service() {

    private val serviceScope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)

    private lateinit var config: TailClipConfig
    private lateinit var mediaSaver: MediaSaver
    private lateinit var syncClient: SyncClient
    private lateinit var notificationManager: NotificationManager

    private val isForegroundStarted = AtomicBoolean(false)
    private val isSyncActive = AtomicBoolean(false)
    private val uploadQueue = Channel<OutboundClip>(Channel.UNLIMITED)

    override fun onCreate() {
        super.onCreate()
        config = TailClipConfig(this)
        mediaSaver = MediaSaver(this)
        syncClient = SyncClient(this, mediaSaver)
        notificationManager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager

        createNotificationChannels()

        serviceScope.launch {
            config.configFlow.collectLatest { snapshot ->
                TransferTracker.updateFromConfig(snapshot)
                if (isSyncActive.get()) {
                    syncClient.updateConfig(snapshot)
                }
                runCatching {
                    TileService.requestListeningState(
                        this@SyncService,
                        ComponentName(this@SyncService, QuickTileService::class.java)
                    )
                }
            }
        }

        serviceScope.launch {
            TransferTracker.state.collectLatest { state ->
                if (isForegroundStarted.get()) {
                    notificationManager.notify(NOTIF_SERVICE_ID, buildNotification(state))
                }
            }
        }

        serviceScope.launch(Dispatchers.IO) {
            for (clip in uploadQueue) {
                val snap = config.current()
                syncClient.uploadClip(snap, clip)
            }
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        ensureForeground()

        when (intent?.action) {
            ACTION_STOP -> {
                DebugEventLog.log("SVC", "Stopping sync service")
                shutdownService()
                return START_NOT_STICKY
            }

            ACTION_TOGGLE_PAUSE -> {
                serviceScope.launch {
                    val current = config.current()
                    val nextPaused = !current.paused
                    config.setPaused(nextPaused)
                    DebugEventLog.log("SVC", if (nextPaused) "Sync paused" else "Sync resumed")
                }
            }

            ACTION_CANCEL_TRANSFER -> {
                val transferId = intent.getStringExtra(EXTRA_TRANSFER_ID)
                DebugEventLog.log("SVC", "Cancel transfer requested")
                if (!transferId.isNullOrEmpty()) {
                    TransferTracker.cancelTransfer(transferId)
                } else {
                    TransferTracker.cancelActive()
                }
            }

            ACTION_SEND_CLIPBOARD_TEXT -> {
                startSyncIfNeeded()
                val text = intent.getStringExtra(Intent.EXTRA_TEXT)
                if (!text.isNullOrEmpty()) {
                    DebugEventLog.log("SVC", "Queued clipboard text (${text.length} chars)")
                    uploadQueue.trySend(OutboundClip.Text(text))
                }
            }

            ACTION_SHARE_SEND, ACTION_SHARE_SEND_MULTIPLE -> {
                startSyncIfNeeded()
                val clips = extractOutboundClips(intent)
                DebugEventLog.log("SVC", "Queued ${clips.size} shared item(s)")
                for (clip in clips) {
                    uploadQueue.trySend(clip)
                }
            }

            ACTION_START, null -> {
                DebugEventLog.log("SVC", "Sync service started")
                startSyncIfNeeded()
            }
        }

        return START_STICKY
    }

    override fun onTimeout(startId: Int, fgsType: Int) {
        shutdownService(startId)
    }

    override fun onDestroy() {
        isSyncActive.set(false)
        isForegroundStarted.set(false)
        TransferTracker.setServiceRunning(false)
        syncClient.stop()
        uploadQueue.close()
        serviceScope.cancel()
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    private fun ensureForeground() {
        val notification = buildNotification(TransferTracker.state.value)
        ServiceCompat.startForeground(
            this,
            NOTIF_SERVICE_ID,
            notification,
            ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC
        )
        isForegroundStarted.set(true)
    }

    private fun startSyncIfNeeded() {
        TransferTracker.setServiceRunning(true)
        if (isSyncActive.compareAndSet(false, true)) {
            serviceScope.launch {
                val snap = config.current()
                TransferTracker.updateFromConfig(snap)
                if (snap.isPaired) {
                    syncClient.start(snap)
                } else {
                    TransferTracker.setConnectionState(ConnectionState.NOT_PAIRED)
                }
            }
        }
    }

    private fun shutdownService(stopStartId: Int? = null) {
        isSyncActive.set(false)
        isForegroundStarted.set(false)
        TransferTracker.setServiceRunning(false)
        syncClient.stop()
        ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_REMOVE)
        if (stopStartId != null) {
            stopSelf(stopStartId)
        } else {
            stopSelf()
        }
    }

    private fun extractOutboundClips(intent: Intent): List<OutboundClip> {
        val clips = ArrayList<OutboundClip>()
        val seenUris = LinkedHashSet<Uri>()
        val mimeHint = intent.type

        val clipData = intent.clipData
        if (clipData != null) {
            for (i in 0 until clipData.itemCount) {
                val item = clipData.getItemAt(i)
                val uri = item.uri
                if (uri != null && seenUris.add(uri)) {
                    clips.add(OutboundClip.UriItem(uri, mimeHint))
                }
            }
        }

        if (seenUris.isEmpty()) {
            if (intent.action == ACTION_SHARE_SEND_MULTIPLE) {
                val list = IntentCompat.getParcelableArrayListExtra(
                    intent,
                    Intent.EXTRA_STREAM,
                    Uri::class.java
                )
                list?.forEach { uri ->
                    if (seenUris.add(uri)) {
                        clips.add(OutboundClip.UriItem(uri, mimeHint))
                    }
                }
            } else {
                val single = IntentCompat.getParcelableExtra(
                    intent,
                    Intent.EXTRA_STREAM,
                    Uri::class.java
                )
                if (single != null && seenUris.add(single)) {
                    clips.add(OutboundClip.UriItem(single, mimeHint))
                }
            }
        }

        val sharedText = intent.getStringExtra(Intent.EXTRA_TEXT)
        if (clips.isEmpty() && !sharedText.isNullOrEmpty()) {
            clips.add(OutboundClip.Text(sharedText))
        }
        return clips
    }

    private fun createNotificationChannels() {
        val serviceChannel = NotificationChannel(
            CHANNEL_SERVICE,
            getString(R.string.notif_channel_service),
            NotificationManager.IMPORTANCE_LOW
        ).apply {
            setShowBadge(false)
        }
        val transferChannel = NotificationChannel(
            MediaSaver.CHANNEL_TRANSFERS,
            getString(R.string.notif_channel_transfers),
            NotificationManager.IMPORTANCE_DEFAULT
        )
        notificationManager.createNotificationChannel(serviceChannel)
        notificationManager.createNotificationChannel(transferChannel)
    }

    private fun buildNotification(state: TrackerState): Notification {
        val openAppIntent = PendingIntent.getActivity(
            this,
            0,
            Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )

        val builder = NotificationCompat.Builder(this, CHANNEL_SERVICE)
            .setSmallIcon(R.drawable.ic_stat_sync)
            .setContentIntent(openAppIntent)
            .setOngoing(true)
            .setOnlyAlertOnce(true)

        val active = state.activeTransfer
        if (active != null) {
            val dirPrefix = if (active.direction == TransferDirection.UPLOAD) "Sending" else "Receiving"
            val pct = active.percent
            val currentMb = active.bytesTransferred / (1024.0 * 1024.0)
            val totalMb = active.totalBytes / (1024.0 * 1024.0)
            val stats = if (active.totalBytes > 0) {
                String.format("%.1f / %.1f MB (%d%%)", currentMb, totalMb, pct)
            } else {
                String.format("%.1f MB", currentMb)
            }

            val cancelIntent = PendingIntent.getService(
                this,
                10,
                Intent(this, SyncService::class.java).apply {
                    action = ACTION_CANCEL_TRANSFER
                    putExtra(EXTRA_TRANSFER_ID, active.id)
                },
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            )

            builder.setContentTitle("$dirPrefix ${active.filename}")
                .setContentText(stats)
                .setProgress(100, pct, active.totalBytes <= 0)
                .addAction(0, getString(R.string.cancel_transfer), cancelIntent)
        } else {
            val statusLine = when (state.connectionState) {
                ConnectionState.NOT_PAIRED -> getString(R.string.status_not_paired)
                ConnectionState.DISCONNECTED -> "Disconnected from ${state.macName.ifBlank { "Mac" }}"
                ConnectionState.CONNECTING -> "Connecting to ${state.macName.ifBlank { state.host }}…"
                ConnectionState.CONNECTED -> "Connected to ${state.macName.ifBlank { state.host }}"
                ConnectionState.PAUSED -> "Paused (${state.macName.ifBlank { state.host }})"
            }

            val pauseLabel = if (state.paused) getString(R.string.resume_sync) else getString(R.string.pause_sync)
            val pauseIntent = PendingIntent.getService(
                this,
                11,
                Intent(this, SyncService::class.java).setAction(ACTION_TOGGLE_PAUSE),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            )
            val stopIntent = PendingIntent.getService(
                this,
                12,
                Intent(this, SyncService::class.java).setAction(ACTION_STOP),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            )

            val sendClipIntent = PendingIntent.getActivity(
                this,
                13,
                Intent(this, ClipboardReadActivity::class.java).apply {
                    putExtra(ClipboardReadActivity.EXTRA_FORCE_SEND, true)
                    addFlags(
                        Intent.FLAG_ACTIVITY_NEW_TASK or
                            Intent.FLAG_ACTIVITY_NO_ANIMATION or
                            Intent.FLAG_ACTIVITY_EXCLUDE_FROM_RECENTS
                    )
                },
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            )

            builder.setContentTitle(getString(R.string.app_name))
                .setContentText(statusLine)
                .setProgress(0, 0, false)
                .addAction(0, getString(R.string.send_clip), sendClipIntent)
                .addAction(0, pauseLabel, pauseIntent)
                .addAction(0, getString(R.string.stop_service), stopIntent)
        }

        return builder.build()
    }

    companion object {
        const val ACTION_START = "com.mugunth13labs.tailclip13.action.START"
        const val ACTION_STOP = "com.mugunth13labs.tailclip13.action.STOP"
        const val ACTION_TOGGLE_PAUSE = "com.mugunth13labs.tailclip13.action.TOGGLE_PAUSE"
        const val ACTION_CANCEL_TRANSFER = "com.mugunth13labs.tailclip13.action.CANCEL_TRANSFER"
        const val ACTION_SHARE_SEND = "com.mugunth13labs.tailclip13.action.SHARE_SEND"
        const val ACTION_SHARE_SEND_MULTIPLE = "com.mugunth13labs.tailclip13.action.SHARE_SEND_MULTIPLE"
        const val ACTION_SEND_CLIPBOARD_TEXT = "com.mugunth13labs.tailclip13.action.SEND_CLIPBOARD_TEXT"
        const val EXTRA_TRANSFER_ID = "transfer_id"

        private const val CHANNEL_SERVICE = "tailclip13_service"
        private const val NOTIF_SERVICE_ID = 1001
    }
}
