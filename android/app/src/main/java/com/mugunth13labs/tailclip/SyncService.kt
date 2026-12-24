package com.mugunth13labs.tailclip

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.net.Uri
import android.os.Build
import android.os.IBinder
import android.os.SystemClock
import android.service.quicksettings.TileService
import android.widget.RemoteViews
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat
import androidx.core.content.IntentCompat
import com.mugunth13labs.tailclip.fs.FileExplorerServer
import com.mugunth13labs.tailclip.fs.FsServerInfo
import com.mugunth13labs.tailclip.fs.SafReadOnlyBackend
import com.mugunth13labs.tailclip.fs.SafShareStore
import com.mugunth13labs.tailclip.fs.SafTailclipWritableBackend
import com.mugunth13labs.tailclip.fs.ShareConfigStore
import com.mugunth13labs.tailclip.fs.ShareEntry
import com.mugunth13labs.tailclip.photos.MediaAccessState
import com.mugunth13labs.tailclip.photos.MediaStorePhotoRepository
import com.mugunth13labs.tailclip.photos.PhotoExplorerConfigStore
import com.mugunth13labs.tailclip.photos.PhotoExplorerServer
import com.mugunth13labs.tailclip.photos.PhotoServerInfo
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
    private lateinit var shareConfigStore: ShareConfigStore
    private lateinit var safShareStore: SafShareStore
    private lateinit var fileExplorerServer: FileExplorerServer
    private lateinit var photoConfigStore: PhotoExplorerConfigStore
    private lateinit var photoRepository: MediaStorePhotoRepository
    private lateinit var photoExplorerServer: PhotoExplorerServer
    private lateinit var mediaSaver: MediaSaver
    private lateinit var syncClient: SyncClient
    private lateinit var notificationManager: NotificationManager

    private val isForegroundStarted = AtomicBoolean(false)
    private val isSyncActive = AtomicBoolean(false)
    private val fsLifecycleLock = Any()
    private val photoLifecycleLock = Any()
    private val uploadQueue = Channel<OutboundClip>(Channel.UNLIMITED)

    @Volatile
    private var latestEnabledShares: List<ShareEntry> = emptyList()

    @Volatile
    private var latestPhotoEnabled: Boolean = false

    @Volatile
    private var latestToken: String = ""

    @Volatile
    private var latestPaused: Boolean = false

    private var lastPersistentStatusKey: String? = null
    private var lastActiveBatchId: Long = -1L
    private var lastCompletedBatchId: Long = -1L
    private var lastProgressNotifyMs: Long = 0L
    private var lastProgressPercent: Int = -1
    private var lastProgressTitle: String? = null

    override fun onCreate() {
        super.onCreate()
        config = TailClipConfig(this)
        shareConfigStore = ShareConfigStore(this)
        val readOnlyBackend = SafReadOnlyBackend(this) { latestEnabledShares }
        val tailclipWritableBackend = SafTailclipWritableBackend(this) {
            latestEnabledShares.filter { it.id == ShareConfigStore.TAILCLIP_ID }
        }
        safShareStore = SafShareStore(
            backend = readOnlyBackend,
            writableBackend = tailclipWritableBackend
        )
        fileExplorerServer = FileExplorerServer(
            store = safShareStore,
            tokenProvider = { latestToken }
        )
        photoConfigStore = PhotoExplorerConfigStore(this)
        photoRepository = MediaStorePhotoRepository(this)
        photoExplorerServer = PhotoExplorerServer(
            repository = photoRepository,
            configStore = photoConfigStore,
            tokenProvider = { latestToken }
        )
        mediaSaver = MediaSaver(this)
        syncClient = SyncClient(this, mediaSaver)
        notificationManager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager

        createNotificationChannels()

        serviceScope.launch {
            config.configFlow.collectLatest { snapshot ->
                latestToken = snapshot.token
                latestPaused = snapshot.paused
                TransferTracker.updateFromConfig(snapshot)
                if (isSyncActive.get()) {
                    syncClient.updateConfig(snapshot)
                }
                scheduleReconcileFileExplorerServer()
                scheduleReconcilePhotoExplorerServer()
                runCatching {
                    TileService.requestListeningState(
                        this@SyncService,
                        ComponentName(this@SyncService, QuickTileService::class.java)
                    )
                }
            }
        }

        serviceScope.launch {
            shareConfigStore.enabledSharesFlow.collectLatest { enabledShares ->
                latestEnabledShares = enabledShares
                safShareStore.clearCache()
                scheduleReconcileFileExplorerServer()
            }
        }

        serviceScope.launch {
            photoConfigStore.enabledFlow.collectLatest { enabled ->
                latestPhotoEnabled = enabled
                scheduleReconcilePhotoExplorerServer()
            }
        }

        serviceScope.launch {
            TransferTracker.state.collectLatest { state ->
                if (isForegroundStarted.get()) {
                    val statusKey = persistentStatusKey(state)
                    if (statusKey != lastPersistentStatusKey) {
                        lastPersistentStatusKey = statusKey
                        notificationManager.notify(NOTIF_SERVICE_ID, buildPersistentNotification(state))
                    }
                }
                if (state.connectionState == ConnectionState.CONNECTED &&
                    !latestPaused &&
                    latestEnabledShares.isNotEmpty() &&
                    !fileExplorerServer.isRunning
                ) {
                    scheduleReconcileFileExplorerServer()
                }
                if (state.connectionState == ConnectionState.CONNECTED &&
                    !latestPaused &&
                    latestPhotoEnabled &&
                    !photoExplorerServer.isRunning
                ) {
                    scheduleReconcilePhotoExplorerServer()
                }

                handleTransferBatchNotification(state.transferBatch)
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
        if (intent?.action == ACTION_RESTORE_NOTIFICATION) {
            if (isSyncActive.get() || isForegroundStarted.get()) {
                val state = TransferTracker.state.value
                val notification = buildPersistentNotification(state)
                ServiceCompat.startForeground(
                    this,
                    NOTIF_SERVICE_ID,
                    notification,
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC
                )
                lastPersistentStatusKey = persistentStatusKey(state)
                isForegroundStarted.set(true)
                notificationManager.notify(NOTIF_SERVICE_ID, notification)
                return START_STICKY
            }
            stopSelf(startId)
            return START_NOT_STICKY
        }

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
                    DebugEventLog.log("SVC", if (nextPaused) "TailClip paused" else "TailClip resumed")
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
                val uriCount = clips.count { it is OutboundClip.UriItem }
                if (uriCount > 0) {
                    TransferTracker.prepareBatch(TransferDirection.UPLOAD, uriCount)
                }
                DebugEventLog.log("SVC", "Queued ${clips.size} shared item(s)")
                for (clip in clips) {
                    uploadQueue.trySend(clip)
                }
            }

            ACTION_START, null -> {
                DebugEventLog.log("SVC", "Sync service started")
                startSyncIfNeeded()
            }

            ACTION_RECONCILE_PHOTO_SERVER -> {
                scheduleReconcilePhotoExplorerServer()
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
        lastPersistentStatusKey = null
        TransferTracker.setServiceRunning(false)
        TransferTracker.clearTransferBatch()
        notificationManager.cancel(NOTIF_TRANSFER_PROGRESS_ID)
        synchronized(fsLifecycleLock) {
            fileExplorerServer.stop()
        }
        syncClient.updateFsServerInfo(null)
        synchronized(photoLifecycleLock) {
            photoExplorerServer.stop()
        }
        syncClient.updatePhotoServerInfo(null)
        syncClient.stop()
        uploadQueue.close()
        serviceScope.cancel()
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    private fun ensureForeground() {
        val state = TransferTracker.state.value
        val notification = buildPersistentNotification(state)
        ServiceCompat.startForeground(
            this,
            NOTIF_SERVICE_ID,
            notification,
            ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC
        )
        lastPersistentStatusKey = persistentStatusKey(state)
        isForegroundStarted.set(true)
    }

    private fun startSyncIfNeeded() {
        TransferTracker.setServiceRunning(true)
        if (isSyncActive.compareAndSet(false, true)) {
            serviceScope.launch {
                val snap = config.current()
                latestToken = snap.token
                latestPaused = snap.paused
                latestEnabledShares = shareConfigStore.enabledShares()
                TransferTracker.updateFromConfig(snap)
                scheduleReconcileFileExplorerServer()
                scheduleReconcilePhotoExplorerServer()
                if (snap.isPaired) {
                    syncClient.start(snap)
                } else {
                    TransferTracker.setConnectionState(ConnectionState.NOT_PAIRED)
                }
            }
        }
    }

    private fun scheduleReconcileFileExplorerServer() {
        serviceScope.launch(Dispatchers.IO) {
            reconcileFileExplorerServer()
        }
    }

    private fun reconcileFileExplorerServer() {
        synchronized(fsLifecycleLock) {
            val shares = latestEnabledShares
            val shouldRun = isSyncActive.get() && !latestPaused && shares.isNotEmpty() && latestToken.isNotBlank()
            if (!shouldRun) {
                fileExplorerServer.stop()
                syncClient.updateFsServerInfo(null)
                return
            }

            val endpoint = runCatching { fileExplorerServer.start() }.getOrNull()
            if (endpoint != null) {
                syncClient.updateFsServerInfo(
                    FsServerInfo(
                        host = endpoint.host,
                        port = endpoint.port,
                        shares = shares
                    )
                )
            } else {
                syncClient.updateFsServerInfo(null)
            }
        }
    }

    private fun scheduleReconcilePhotoExplorerServer() {
        serviceScope.launch(Dispatchers.IO) {
            reconcilePhotoExplorerServer()
        }
    }

    private fun reconcilePhotoExplorerServer() {
        val accessState = photoConfigStore.resolveMediaAccessState()
        val shouldRun = isSyncActive.get() && !latestPaused && latestToken.isNotBlank() && latestPhotoEnabled && accessState != MediaAccessState.NONE
        synchronized(photoLifecycleLock) {
            if (shouldRun) {
                val endpoint = runCatching { photoExplorerServer.start() }.getOrNull()
                if (endpoint != null) {
                    syncClient.updatePhotoServerInfo(
                        PhotoServerInfo(
                            host = endpoint.host,
                            port = endpoint.port,
                            accessMode = if (accessState == MediaAccessState.PARTIAL) "partial" else "full"
                        )
                    )
                } else {
                    syncClient.updatePhotoServerInfo(null)
                }
            } else {
                if (photoExplorerServer.isRunning) {
                    photoExplorerServer.stop()
                }
                syncClient.updatePhotoServerInfo(null)
            }
        }
    }

    private fun shutdownService(stopStartId: Int? = null) {
        isSyncActive.set(false)
        isForegroundStarted.set(false)
        lastPersistentStatusKey = null
        TransferTracker.setServiceRunning(false)
        TransferTracker.clearTransferBatch()
        notificationManager.cancel(NOTIF_TRANSFER_PROGRESS_ID)
        synchronized(fsLifecycleLock) {
            fileExplorerServer.stop()
        }
        syncClient.updateFsServerInfo(null)
        synchronized(photoLifecycleLock) {
            photoExplorerServer.stop()
        }
        syncClient.updatePhotoServerInfo(null)
        syncClient.stop()
        ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_REMOVE)
        if (stopStartId != null) {
            stopSelf(stopStartId)
        } else {
            stopSelf()
        }
    }

    private fun persistentStatusKey(state: TrackerState): String =
        "${state.connectionState}|${state.macName}|${state.host}"

    private fun canPostNotifications(): Boolean {
        return Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU ||
            ContextCompat.checkSelfPermission(
                this,
                Manifest.permission.POST_NOTIFICATIONS
            ) == PackageManager.PERMISSION_GRANTED
    }

    private fun handleTransferBatchNotification(batch: TransferBatch?) {
        if (batch == null) {
            notificationManager.cancel(NOTIF_TRANSFER_PROGRESS_ID)
            lastActiveBatchId = -1L
            lastProgressNotifyMs = 0L
            lastProgressPercent = -1
            lastProgressTitle = null
            return
        }

        if (batch.isActive) {
            val now = SystemClock.elapsedRealtime()
            val dirPrefix = if (batch.direction == TransferDirection.UPLOAD) "Sending" else "Receiving"
            val inProgressIndex = (batch.completedCount + batch.failedCount + batch.cancelledCount + 1)
                .coerceAtMost(batch.totalCount)
            val title = if (batch.totalCount > 1) {
                "$dirPrefix $inProgressIndex of ${batch.totalCount} files"
            } else {
                "$dirPrefix ${batch.currentFilename}"
            }

            val isNewBatch = batch.batchId != lastActiveBatchId
            val titleChanged = title != lastProgressTitle
            val intervalElapsed = (now - lastProgressNotifyMs) >= PROGRESS_NOTIFY_INTERVAL_MS
            val percentChanged = batch.percent != lastProgressPercent

            if (isNewBatch || titleChanged || (intervalElapsed && percentChanged)) {
                lastActiveBatchId = batch.batchId
                lastProgressNotifyMs = now
                lastProgressPercent = batch.percent
                lastProgressTitle = title
                if (canPostNotifications()) {
                    notificationManager.notify(
                        NOTIF_TRANSFER_PROGRESS_ID,
                        buildActiveTransferNotification(batch, title)
                    )
                }
            }
        } else {
            // Transfer finished: always dismiss the active progress notification immediately
            notificationManager.cancel(NOTIF_TRANSFER_PROGRESS_ID)
            lastActiveBatchId = -1L
            lastProgressNotifyMs = 0L
            lastProgressPercent = -1
            lastProgressTitle = null

            if (batch.batchId != lastCompletedBatchId) {
                lastCompletedBatchId = batch.batchId
                if (canPostNotifications()) {
                    notificationManager.notify(
                        NOTIF_TRANSFER_SUMMARY_ID,
                        buildCompletedTransferNotification(batch)
                    )
                }
            }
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

    private fun buildPersistentNotification(state: TrackerState): Notification {
        val openAppIntent = PendingIntent.getActivity(
            this,
            0,
            Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )

        val mac = state.macName.ifBlank { state.host.ifBlank { "Mac" } }
        val compactStatus = when (state.connectionState) {
            ConnectionState.NOT_PAIRED -> getString(R.string.status_not_paired)
            ConnectionState.DISCONNECTED -> "Disconnected"
            ConnectionState.CONNECTING -> "Connecting to $mac…"
            ConnectionState.CONNECTED -> "Connected to $mac"
            ConnectionState.PAUSED -> "Paused ($mac)"
        }
        val statusLine = "${getString(R.string.app_name)} · $compactStatus"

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

        val restoreIntent = PendingIntent.getService(
            this,
            14,
            Intent(this, SyncService::class.java).setAction(ACTION_RESTORE_NOTIFICATION),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )

        val helpText = getString(R.string.notif_send_to_mac_help)
        val contentView = RemoteViews(packageName, R.layout.notification_persistent).apply {
            setTextViewText(R.id.notif_title, compactStatus)
            setTextViewText(R.id.notif_subtitle, helpText)
            setOnClickPendingIntent(R.id.notif_send_button, sendClipIntent)
        }

        return NotificationCompat.Builder(this, CHANNEL_SERVICE)
            .setSmallIcon(R.drawable.ic_stat_sync)
            .setContentTitle(statusLine)
            .setContentText(helpText)
            .setContentIntent(openAppIntent)
            .setDeleteIntent(restoreIntent)
            .setStyle(NotificationCompat.DecoratedCustomViewStyle())
            .setCustomContentView(contentView)
            .setCustomBigContentView(contentView)
            .setCategory(NotificationCompat.CATEGORY_SERVICE)
            .setForegroundServiceBehavior(NotificationCompat.FOREGROUND_SERVICE_IMMEDIATE)
            .setOngoing(true)
            .setAutoCancel(false)
            .setOnlyAlertOnce(true)
            .setSilent(true)
            .build().apply {
                flags = flags or Notification.FLAG_ONGOING_EVENT or Notification.FLAG_NO_CLEAR
            }
    }

    private fun buildActiveTransferNotification(batch: TransferBatch, title: String): Notification {
        val openAppIntent = PendingIntent.getActivity(
            this,
            20,
            Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )

        val currentMb = batch.bytesTransferred / (1024.0 * 1024.0)
        val totalMb = batch.totalBytes / (1024.0 * 1024.0)
        val text = if (batch.totalBytes > 0) {
            String.format("%.1f / %.1f MB (%d%%)", currentMb, totalMb, batch.percent)
        } else {
            "${batch.completedCount}/${batch.totalCount} completed"
        }

        val cancelIntent = PendingIntent.getService(
            this,
            21,
            Intent(this, SyncService::class.java).setAction(ACTION_CANCEL_TRANSFER),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )

        return NotificationCompat.Builder(this, MediaSaver.CHANNEL_TRANSFERS)
            .setSmallIcon(R.drawable.ic_stat_sync)
            .setContentIntent(openAppIntent)
            .setOngoing(true)
            .setAutoCancel(false)
            .setOnlyAlertOnce(true)
            .setSilent(true)
            .setProgress(100, batch.percent, batch.totalBytes <= 0)
            .setContentTitle(title)
            .setContentText(text)
            .addAction(0, getString(R.string.cancel_transfer), cancelIntent)
            .build()
    }

    private fun buildCompletedTransferNotification(batch: TransferBatch): Notification {
        val openAppIntent = PendingIntent.getActivity(
            this,
            20,
            Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )

        val builder = NotificationCompat.Builder(this, MediaSaver.CHANNEL_TRANSFERS)
            .setSmallIcon(R.drawable.ic_stat_sync)
            .setOngoing(false)
            .setAutoCancel(true)
            .setProgress(0, 0, false)

        val folderLabel = if (batch.folderTarget == SavedFolderTarget.PICTURES) "Pictures/TailClip" else "Downloads/TailClip"

        if (batch.direction == TransferDirection.DOWNLOAD) {
            val folderParam = if (batch.folderTarget == SavedFolderTarget.PICTURES) "pictures" else "downloads"
            val openFolderIntent = if (batch.completedCount > 0) {
                PendingIntent.getActivity(
                    this,
                    22,
                    Intent(this, OpenFolderActivity::class.java).apply {
                        putExtra(OpenFolderActivity.EXTRA_FOLDER_TARGET, folderParam)
                        addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                    },
                    PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
                )
            } else {
                openAppIntent
            }
            builder.setContentIntent(openFolderIntent)

            when {
                batch.failedCount == 0 && batch.cancelledCount == 0 -> {
                    val title = if (batch.totalCount <= 1) "Saved ${batch.currentFilename}" else "Saved ${batch.completedCount} files"
                    builder.setContentTitle(title).setContentText("Tap to open $folderLabel")
                }
                batch.completedCount == 0 && batch.cancelledCount > 0 -> {
                    builder.setContentTitle("Transfer cancelled").setContentText("No files saved")
                    builder.setContentIntent(openAppIntent)
                }
                batch.completedCount > 0 -> {
                    builder.setContentTitle("Saved ${batch.completedCount} of ${batch.totalCount} files").setContentText("Tap to open $folderLabel")
                }
                else -> {
                    builder.setContentTitle("Transfer failed").setContentText("No files saved")
                    builder.setContentIntent(openAppIntent)
                }
            }
        } else {
            // UPLOAD
            builder.setContentIntent(openAppIntent)
            when {
                batch.failedCount == 0 && batch.cancelledCount == 0 -> {
                    val title = if (batch.totalCount <= 1) "Sent ${batch.currentFilename} to Mac" else "Sent ${batch.completedCount} files to Mac"
                    builder.setContentTitle(title).setContentText("Transfer complete")
                }
                batch.completedCount > 0 -> {
                    builder.setContentTitle("Sent ${batch.completedCount} of ${batch.totalCount} files to Mac").setContentText("Transfer complete")
                }
                batch.cancelledCount > 0 -> {
                    builder.setContentTitle("Transfer cancelled").setContentText("No files sent")
                }
                else -> {
                    builder.setContentTitle("Transfer failed").setContentText("No files sent")
                }
            }
        }

        return builder.build()
    }

    companion object {
        const val ACTION_START = "com.mugunth13labs.tailclip.action.START"
        const val ACTION_STOP = "com.mugunth13labs.tailclip.action.STOP"
        const val ACTION_TOGGLE_PAUSE = "com.mugunth13labs.tailclip.action.TOGGLE_PAUSE"
        const val ACTION_CANCEL_TRANSFER = "com.mugunth13labs.tailclip.action.CANCEL_TRANSFER"
        const val ACTION_RESTORE_NOTIFICATION = "com.mugunth13labs.tailclip.action.RESTORE_NOTIFICATION"
        const val ACTION_SHARE_SEND = "com.mugunth13labs.tailclip.action.SHARE_SEND"
        const val ACTION_SHARE_SEND_MULTIPLE = "com.mugunth13labs.tailclip.action.SHARE_SEND_MULTIPLE"
        const val ACTION_SEND_CLIPBOARD_TEXT = "com.mugunth13labs.tailclip.action.SEND_CLIPBOARD_TEXT"
        const val ACTION_RECONCILE_PHOTO_SERVER = "com.mugunth13labs.tailclip.action.RECONCILE_PHOTO_SERVER"
        const val EXTRA_TRANSFER_ID = "transfer_id"

        private const val CHANNEL_SERVICE = "tailclip_service"
        private const val NOTIF_SERVICE_ID = 1001
        private const val NOTIF_TRANSFER_PROGRESS_ID = 2001
        private const val NOTIF_TRANSFER_SUMMARY_ID = 2002
        private const val PROGRESS_NOTIFY_INTERVAL_MS = 500L
    }
}
