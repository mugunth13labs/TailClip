package com.mugunth13labs.tailclip

import android.Manifest
import android.animation.ObjectAnimator
import android.animation.ValueAnimator
import android.content.ClipData
import android.content.ClipboardManager
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.res.ColorStateList
import android.content.res.Configuration
import android.graphics.Typeface
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Environment
import android.os.PowerManager
import android.provider.DocumentsContract
import android.provider.Settings
import android.service.quicksettings.TileService
import android.text.TextUtils
import android.transition.TransitionManager
import android.util.TypedValue
import android.view.Gravity
import android.view.View
import android.widget.LinearLayout
import android.widget.TextView
import android.widget.Toast
import androidx.activity.result.contract.ActivityResultContracts
import androidx.appcompat.app.AlertDialog
import androidx.appcompat.app.AppCompatActivity
import androidx.core.content.ContextCompat
import androidx.core.view.ViewCompat
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import androidx.core.widget.NestedScrollView
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.lifecycleScope
import androidx.lifecycle.repeatOnLifecycle
import com.google.android.material.bottomsheet.BottomSheetDialog
import com.google.mlkit.vision.barcode.common.Barcode
import com.google.mlkit.vision.codescanner.GmsBarcodeScannerOptions
import com.google.mlkit.vision.codescanner.GmsBarcodeScanning
import com.mugunth13labs.tailclip.photos.MediaAccessState
import com.mugunth13labs.tailclip.photos.PhotoExplorerConfigStore
import com.mugunth13labs.tailclip.databinding.ActivityMainBinding
import com.mugunth13labs.tailclip.databinding.LayoutQuickSetupSheetBinding
import com.mugunth13labs.tailclip.fs.PresetShareSpec
import com.mugunth13labs.tailclip.fs.SafTailclipWritableBackend
import com.mugunth13labs.tailclip.fs.ShareConfigStore
import com.mugunth13labs.tailclip.fs.ShareEntry
import com.mugunth13labs.tailclip.fs.ShareMode
import androidx.appcompat.widget.SwitchCompat
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter

class MainActivity : AppCompatActivity() {

    private data class PendingFolderRequest(
        val preset: PresetShareSpec?,
        val targetMode: ShareMode
    )

    private lateinit var binding: ActivityMainBinding
    private lateinit var config: TailClipConfig
    private lateinit var shareConfigStore: ShareConfigStore
    private lateinit var photoConfigStore: PhotoExplorerConfigStore
    private lateinit var photoStatusDot: View
    private lateinit var photoExplorerSwitch: SwitchCompat
    private lateinit var photoStatusSubtitle: TextView
    private lateinit var manageSelectedPhotosButton: TextView
    private var latestPhotoEnabled: Boolean = false
    private var suppressPhotoSwitchCallback: Boolean = false

    private val requestPhotoPermissionsLauncher = registerForActivityResult(
        ActivityResultContracts.RequestMultiplePermissions()
    ) { _ ->
        val access = photoConfigStore.resolveMediaAccessState()
        if (access == MediaAccessState.NONE && latestPhotoEnabled) {
            lifecycleScope.launch { photoConfigStore.setEnabled(false) }
        }
        renderPhotoExplorerCard()
        notifyReconcilePhotoServer()
    }

    private fun requiredPhotoPermissions(): Array<String> {
        return when {
            Build.VERSION.SDK_INT >= 34 -> arrayOf(
                Manifest.permission.READ_MEDIA_IMAGES,
                Manifest.permission.READ_MEDIA_VIDEO,
                Manifest.permission.READ_MEDIA_VISUAL_USER_SELECTED
            )
            Build.VERSION.SDK_INT == 33 -> arrayOf(
                Manifest.permission.READ_MEDIA_IMAGES,
                Manifest.permission.READ_MEDIA_VIDEO
            )
            else -> arrayOf(Manifest.permission.READ_EXTERNAL_STORAGE)
        }
    }

    private var fieldsPopulated = false
    private var detailsExpanded = false
    private var userToggledDetails = false
    private var tokenRevealed = false
    private var activityExpanded = false
    private var currentToken = ""
    private var currentShares: List<ShareEntry> = emptyList()
    private var pendingFolderRequest: PendingFolderRequest? = null
    private var lastConnectionState: ConnectionState? = null
    private var pulseAnimator: ObjectAnimator? = null

    private var activeSheetBinding: LayoutQuickSetupSheetBinding? = null
    private var notificationRequestedOnce = false

    private val timeFormatter: DateTimeFormatter =
        DateTimeFormatter.ofPattern("HH:mm:ss").withZone(ZoneId.systemDefault())

    private val documentTreeLauncher = registerForActivityResult(
        ActivityResultContracts.StartActivityForResult()
    ) { result ->
        val pending = pendingFolderRequest
        pendingFolderRequest = null
        val treeUri = if (result.resultCode == RESULT_OK) result.data?.data else null
        if (pending == null || treeUri == null) {
            return@registerForActivityResult
        }

        // Only the built-in tailclip share may ever receive write URI permission.
        val isTailclip = pending.preset?.id == ShareConfigStore.TAILCLIP_ID
        val allowedGrantMask = if (isTailclip) {
            Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION
        } else {
            Intent.FLAG_GRANT_READ_URI_PERMISSION
        }
        val grantedFlags = (result.data?.flags ?: 0) and allowedGrantMask
        val persistFlags = if (grantedFlags != 0) grantedFlags else allowedGrantMask
        runCatching {
            contentResolver.takePersistableUriPermission(treeUri, persistFlags)
        }

        val entry = if (pending.preset != null) {
            ShareEntry(
                id = pending.preset.id,
                name = pending.preset.name,
                treeUri = treeUri.toString(),
                mode = ShareConfigStore.coerceMode(pending.preset.id, pending.targetMode),
                isPreset = true,
                enabled = true
            )
        } else {
            val folderName = extractFolderDisplayName(treeUri)
            val customId = ShareConfigStore.generateCustomShareId()
            ShareEntry(
                id = customId,
                name = folderName,
                treeUri = treeUri.toString(),
                mode = ShareMode.RO,
                isPreset = false,
                enabled = true
            )
        }

        lifecycleScope.launch {
            shareConfigStore.upsertShare(entry)
            val modeLabel = getString(
                if (entry.mode == ShareMode.RW) R.string.fs_mode_rw else R.string.fs_mode_ro
            )
            DebugEventLog.log("FS", "Shared ${entry.name} (${entry.mode.wireValue})")
            Toast.makeText(
                this@MainActivity,
                getString(R.string.fs_folder_granted_toast, entry.name, modeLabel),
                Toast.LENGTH_SHORT
            ).show()
        }
    }

    private val notificationPermissionLauncher = registerForActivityResult(
        ActivityResultContracts.RequestPermission()
    ) { granted ->
        refreshQuickSetupSheetPills()
        if (!granted && Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            !shouldShowRequestPermissionRationale(Manifest.permission.POST_NOTIFICATIONS)
        ) {
            openAppNotificationSettings()
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        setupEdgeToEdge()

        binding = ActivityMainBinding.inflate(layoutInflater)
        setContentView(binding.root)

        config = TailClipConfig(this)
        shareConfigStore = ShareConfigStore(this)
        photoConfigStore = PhotoExplorerConfigStore(this)

        photoStatusDot = binding.photoStatusDot
        photoExplorerSwitch = binding.photoExplorerSwitch
        photoStatusSubtitle = binding.photoStatusSubtitle
        manageSelectedPhotosButton = binding.manageSelectedPhotosButton

        photoExplorerSwitch.setOnCheckedChangeListener { _, isChecked ->
            if (!suppressPhotoSwitchCallback) {
                if (isChecked) {
                    latestPhotoEnabled = true
                    lifecycleScope.launch { photoConfigStore.setEnabled(true) }
                    if (photoConfigStore.resolveMediaAccessState() == MediaAccessState.NONE) {
                        requestPhotoPermissionsLauncher.launch(requiredPhotoPermissions())
                    } else {
                        renderPhotoExplorerCard()
                        notifyReconcilePhotoServer()
                    }
                } else {
                    latestPhotoEnabled = false
                    lifecycleScope.launch { photoConfigStore.setEnabled(false) }
                    renderPhotoExplorerCard()
                    notifyReconcilePhotoServer()
                }
            }
        }

        manageSelectedPhotosButton.setOnClickListener {
            requestPhotoPermissionsLauncher.launch(requiredPhotoPermissions())
        }

        lifecycleScope.launch {
            repeatOnLifecycle(Lifecycle.State.STARTED) {
                photoConfigStore.enabledFlow.collectLatest { enabled ->
                    latestPhotoEnabled = enabled
                    renderPhotoExplorerCard()
                }
            }
        }

        setupInsets()
        setupMotionAndScroll()
        setupListeners()
        observeState()

        refreshTailscaleRow()
        setDetailsExpanded(expanded = false, animate = false)
        binding.appVersionText.text = "TailClip v${BuildConfig.VERSION_NAME} (${BuildConfig.VERSION_CODE})"
        handleDeepLinkIntent(intent)
    }

    override fun onResume() {
        super.onResume()
        refreshTailscaleRow()
        refreshQuickSetupSheetPills()
        renderPhotoExplorerCard()
        notifyReconcilePhotoServer()
        if (pendingApkFile != null && Build.VERSION.SDK_INT >= 26 && packageManager.canRequestPackageInstalls()) {
            val file = pendingApkFile
            pendingApkFile = null
            if (file != null && file.exists()) {
                AppUpdater.launchInstaller(this, file)
            }
        }
    }

    override fun onDestroy() {
        pulseAnimator?.cancel()
        pulseAnimator = null
        activeSheetBinding = null
        super.onDestroy()
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        handleDeepLinkIntent(intent)
    }

    private fun setupEdgeToEdge() {
        WindowCompat.setDecorFitsSystemWindows(window, false)
        val isNight = (resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK) ==
            Configuration.UI_MODE_NIGHT_YES
        val controller = WindowInsetsControllerCompat(window, window.decorView)
        controller.isAppearanceLightStatusBars = !isNight
        controller.isAppearanceLightNavigationBars = !isNight
    }

    private fun setupInsets() {
        val baseHeroTop = dpToPx(64f)
        val baseBottomPad = dpToPx(36f)
        ViewCompat.setOnApplyWindowInsetsListener(binding.rootContainer) { _, insets ->
            val bars = insets.getInsets(WindowInsetsCompat.Type.systemBars())
            binding.compactTopBar.setPadding(0, bars.top, 0, 0)
            binding.heroHeader.setPadding(
                binding.heroHeader.paddingLeft,
                bars.top + baseHeroTop,
                binding.heroHeader.paddingRight,
                binding.heroHeader.paddingBottom
            )
            binding.contentContainer.setPadding(
                binding.contentContainer.paddingLeft,
                binding.contentContainer.paddingTop,
                binding.contentContainer.paddingRight,
                bars.bottom + baseBottomPad
            )
            insets
        }
    }

    private fun setupMotionAndScroll() {
        val collapseRangePx = dpToPx(150f).toFloat()
        binding.mainScrollView.setOnScrollChangeListener(
            NestedScrollView.OnScrollChangeListener { _, _, scrollY, _, _ ->
                OneUiMotion.applyHeaderCollapse(
                    scrollY = scrollY,
                    heroHeader = binding.heroHeader,
                    compactTitleGroup = binding.compactTitleGroup,
                    compactTopBarDivider = binding.compactTopBarDivider,
                    collapseRangePx = collapseRangePx
                )
            }
        )

        listOf(
            binding.quickSetupButton,
            binding.sendClipboardButton,
            binding.pauseResumeButton,
            binding.disconnectButton,
            binding.scanQrHeroButton,
            binding.enterManualHeroButton,
            binding.cancelTransferButton,
            binding.saveReconnectButton,
            binding.scanQrAccordionButton,
            binding.tokenRevealChip,
            binding.tokenCopyChip,
            binding.addCustomFolderButton,
            binding.activityMoreChip,
            binding.activityClearChip,
            binding.checkUpdatesButton
        ).forEach { OneUiMotion.attachSpringPress(it) }
    }

    private fun setupListeners() {
        binding.quickSetupButton.setOnClickListener {
            showQuickSetupSheet()
        }

        binding.checkUpdatesButton.setOnClickListener {
            checkForUpdatesAndInstall()
        }

        binding.tailscaleRow.setOnClickListener {
            val active = isVpnTransportActive(this)
            refreshTailscaleRow()
            if (!active) {
                openTailscaleApp()
            } else {
                Toast.makeText(this, "Tailscale VPN is active", Toast.LENGTH_SHORT).show()
            }
        }

        binding.sendClipboardButton.setOnClickListener {
            if (!TransferTracker.state.value.isPaired) {
                Toast.makeText(this, getString(R.string.pair_first_toast), Toast.LENGTH_SHORT).show()
                return@setOnClickListener
            }
            val readIntent = Intent(this, ClipboardReadActivity::class.java).apply {
                putExtra(ClipboardReadActivity.EXTRA_FORCE_SEND, true)
                addFlags(Intent.FLAG_ACTIVITY_NO_ANIMATION)
            }
            startActivity(readIntent)
        }

        binding.pauseResumeButton.setOnClickListener {
            val state = TransferTracker.state.value
            if (!state.isPaired) return@setOnClickListener
            if (!state.serviceRunning) {
                startSyncService()
            } else {
                lifecycleScope.launch {
                    val current = config.current()
                    val nextPaused = !current.paused
                    config.setPaused(nextPaused)
                    DebugEventLog.log("UI", if (nextPaused) "TailClip paused" else "TailClip resumed")
                }
            }
        }

        binding.disconnectButton.setOnClickListener {
            val state = TransferTracker.state.value
            if (!state.isPaired) return@setOnClickListener
            val macDisplay = state.macName.ifBlank { state.host.ifBlank { "Mac" } }
            AlertDialog.Builder(this)
                .setTitle(getString(R.string.disconnect_confirm_title, macDisplay))
                .setMessage(R.string.disconnect_confirm_body)
                .setPositiveButton(R.string.disconnect_sync) { _, _ ->
                    stopSyncService()
                    lifecycleScope.launch {
                        config.clearPairing()
                        fieldsPopulated = false
                        currentToken = ""
                        tokenRevealed = false
                        userToggledDetails = false
                        binding.hostInput.setText("")
                        binding.portInput.setText("")
                        binding.tokenInput.setText("")
                        binding.macNameInput.setText("")
                        updateTokenFieldVisibility()
                        setDetailsExpanded(expanded = false, animate = true)
                        runCatching {
                            TileService.requestListeningState(
                                this@MainActivity,
                                ComponentName(this@MainActivity, QuickTileService::class.java)
                            )
                        }
                        DebugEventLog.log("UI", "Disconnected and forgot $macDisplay")
                        Toast.makeText(this@MainActivity, "Disconnected from $macDisplay", Toast.LENGTH_SHORT).show()
                    }
                }
                .setNegativeButton(android.R.string.cancel, null)
                .show()
        }

        binding.scanQrHeroButton.setOnClickListener {
            launchQrScanner()
        }

        binding.scanQrAccordionButton.setOnClickListener {
            launchQrScanner()
        }

        binding.enterManualHeroButton.setOnClickListener {
            userToggledDetails = true
            setDetailsExpanded(expanded = true, animate = true)
            binding.mainScrollView.post {
                binding.mainScrollView.smoothScrollTo(0, binding.connectionCard.top)
            }
        }

        binding.cancelTransferButton.setOnClickListener {
            TransferTracker.cancelActive()
        }

        binding.connectionHeader.setOnClickListener {
            userToggledDetails = true
            setDetailsExpanded(expanded = !detailsExpanded, animate = true)
        }

        binding.tokenRevealChip.setOnClickListener {
            tokenRevealed = !tokenRevealed
            updateTokenFieldVisibility()
        }

        binding.tokenCopyChip.setOnClickListener {
            val tokenToCopy = if (tokenRevealed || binding.tokenInput.visibility == View.VISIBLE) {
                binding.tokenInput.text.toString().trim()
            } else {
                currentToken
            }
            if (tokenToCopy.isNotEmpty()) {
                TransferTracker.recordInboundText(tokenToCopy)
                val clipboard = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
                clipboard.setPrimaryClip(ClipData.newPlainText("TailClip Token", tokenToCopy))
                Toast.makeText(this, getString(R.string.token_copied_toast), Toast.LENGTH_SHORT).show()
            }
        }

        binding.saveReconnectButton.setOnClickListener {
            val tokenValue = if (binding.tokenInput.visibility == View.VISIBLE) {
                binding.tokenInput.text.toString()
            } else {
                currentToken
            }
            val result = TailClipConfig.validateManualPairing(
                host = binding.hostInput.text.toString(),
                portText = binding.portInput.text.toString(),
                token = tokenValue,
                macName = binding.macNameInput.text.toString()
            )
            result.onSuccess { payload ->
                applyPairing(payload)
            }.onFailure { err ->
                Toast.makeText(this, err.message ?: "Invalid pairing settings", Toast.LENGTH_LONG).show()
            }
        }

        binding.addCustomFolderButton.setOnClickListener {
            launchDocumentTreePicker(preset = null, targetMode = ShareMode.RO)
        }

        binding.activityMoreChip.setOnClickListener {
            activityExpanded = !activityExpanded
            binding.activityMoreChip.text = getString(
                if (activityExpanded) R.string.chip_less else R.string.chip_more
            )
            renderActivityEntries(DebugEventLog.entries.value)
        }

        binding.activityClearChip.setOnClickListener {
            DebugEventLog.clear()
        }
    }

    private fun observeState() {
        lifecycleScope.launch {
            repeatOnLifecycle(Lifecycle.State.STARTED) {
                launch {
                    config.configFlow.collectLatest { snapshot ->
                        TransferTracker.updateFromConfig(snapshot)
                        currentToken = snapshot.token
                        if (!fieldsPopulated && snapshot.isPaired) {
                            fieldsPopulated = true
                            binding.hostInput.setText(snapshot.host)
                            binding.portInput.setText(snapshot.port.toString())
                            binding.tokenInput.setText(snapshot.token)
                            binding.macNameInput.setText(snapshot.macName)
                        }
                        if (!snapshot.isPaired) {
                            fieldsPopulated = false
                        }
                        updateTokenFieldVisibility()
                    }
                }
                launch {
                    shareConfigStore.sharesFlow.collectLatest { shares ->
                        currentShares = shares
                        renderFileExplorerShares(shares)
                    }
                }
                launch {
                    TransferTracker.state.collectLatest { state ->
                        renderState(state)
                    }
                }
                launch {
                    DebugEventLog.entries.collectLatest { entries ->
                        renderActivityEntries(entries)
                    }
                }
            }
        }
    }

    private fun renderState(state: TrackerState) {
        val macDisplay = state.macName.ifBlank { state.host.ifBlank { "Mac" } }

        val dotColorRes = when (state.connectionState) {
            ConnectionState.CONNECTED -> R.color.dot_green
            ConnectionState.CONNECTING,
            ConnectionState.PAUSED -> R.color.dot_amber
            ConnectionState.NOT_PAIRED,
            ConnectionState.DISCONNECTED -> R.color.dot_red
        }
        binding.heroStatusDot.backgroundTintList =
            ColorStateList.valueOf(ContextCompat.getColor(this, dotColorRes))
        updateStatusDotPulse(state.connectionState == ConnectionState.CONNECTING)

        binding.heroStatusSubtitle.text = when (state.connectionState) {
            ConnectionState.CONNECTED -> "Connected to $macDisplay"
            ConnectionState.PAUSED -> "TailClip paused · $macDisplay"
            ConnectionState.CONNECTING -> "Connecting to $macDisplay…"
            ConnectionState.DISCONNECTED -> if (state.isPaired) "Disconnected · $macDisplay" else getString(R.string.status_not_paired)
            ConnectionState.NOT_PAIRED -> getString(R.string.status_not_paired)
        }

        // Hero Card: Paired vs Unpaired
        val pairedVisible = binding.pairedActionsContainer.visibility == View.VISIBLE
        if (state.isPaired != pairedVisible) {
            TransitionManager.beginDelayedTransition(binding.heroActionCard)
            binding.pairedActionsContainer.visibility = if (state.isPaired) View.VISIBLE else View.GONE
            binding.unpairedHeroContainer.visibility = if (state.isPaired) View.GONE else View.VISIBLE
        }

        if (state.isPaired) {
            binding.pauseResumeButton.text = when {
                !state.serviceRunning -> getString(R.string.connect_sync)
                state.paused -> getString(R.string.resume_sync)
                else -> getString(R.string.pause_sync)
            }
            binding.disconnectButton.isEnabled = true
            binding.disconnectButton.alpha = 1f
        }

        // Connection accordion summary & auto-collapse on connect
        binding.connectionSummaryText.text = if (state.isPaired) {
            "$macDisplay · ${state.host}:${state.port}"
        } else {
            getString(R.string.connection_not_configured)
        }

        if (state.connectionState != lastConnectionState) {
            if (state.connectionState == ConnectionState.CONNECTED && !userToggledDetails) {
                setDetailsExpanded(expanded = false, animate = true)
            }
            lastConnectionState = state.connectionState
        }

        // Active Transfer Card
        val active = state.activeTransfer
        val shouldShowTransfer = active != null
        val currentlyVisible = binding.activeTransferCard.visibility == View.VISIBLE
        if (shouldShowTransfer != currentlyVisible) {
            TransitionManager.beginDelayedTransition(binding.contentContainer)
            binding.activeTransferCard.visibility = if (shouldShowTransfer) View.VISIBLE else View.GONE
        }

        if (active != null) {
            val prefix = if (active.direction == TransferDirection.UPLOAD) "Sending" else "Receiving"
            binding.transferTitleText.text = "$prefix ${active.filename}"
            val pct = active.percent
            binding.transferProgressBar.isIndeterminate = active.totalBytes <= 0
            binding.transferProgressBar.progress = pct
            val currentMb = active.bytesTransferred / (1024.0 * 1024.0)
            val totalMb = active.totalBytes / (1024.0 * 1024.0)
            binding.transferStatsText.text = if (active.totalBytes > 0) {
                String.format("%.2f / %.2f MB (%d%%)", currentMb, totalMb, pct)
            } else {
                String.format("%.2f MB", currentMb)
            }
        }
    }

    private fun refreshTailscaleRow() {
        val active = isVpnTransportActive(this)
        val dotColor = ContextCompat.getColor(
            this,
            if (active) R.color.dot_green else R.color.dot_amber
        )
        binding.tailscaleDot.backgroundTintList = ColorStateList.valueOf(dotColor)
        binding.tailscaleStatusText.text = getString(
            if (active) R.string.row_tailscale_active else R.string.row_tailscale_offline
        )
    }


    private fun updateTokenFieldVisibility() {
        val hasStoredToken = currentToken.isNotBlank()
        if (hasStoredToken && !tokenRevealed) {
            binding.tokenMaskedText.text = TailClipConfig.maskToken(currentToken)
            binding.tokenMaskedText.visibility = View.VISIBLE
            binding.tokenInput.visibility = View.GONE
            binding.tokenRevealChip.text = getString(R.string.chip_reveal)
            binding.tokenRevealChip.visibility = View.VISIBLE
            binding.tokenCopyChip.visibility = View.VISIBLE
        } else {
            binding.tokenMaskedText.visibility = View.GONE
            binding.tokenInput.visibility = View.VISIBLE
            binding.tokenRevealChip.text = getString(R.string.chip_hide)
            binding.tokenRevealChip.visibility = if (hasStoredToken) View.VISIBLE else View.GONE
            binding.tokenCopyChip.visibility = if (hasStoredToken || binding.tokenInput.text.isNotBlank()) {
                View.VISIBLE
            } else {
                View.GONE
            }
        }
    }

    private fun setDetailsExpanded(expanded: Boolean, animate: Boolean) {
        detailsExpanded = expanded
        if (animate) {
            TransitionManager.beginDelayedTransition(binding.connectionCard)
        }
        binding.connectionBody.visibility = if (expanded) View.VISIBLE else View.GONE
        OneUiMotion.animateChevron(binding.connectionChevron, expanded, animate)
    }

    private fun renderFileExplorerShares(shares: List<ShareEntry>) {
        val activeCount = shares.count { it.isActive }
        val dotColor = ContextCompat.getColor(
            this,
            if (activeCount > 0) R.color.dot_green else R.color.switch_track_off
        )
        binding.fsStatusDot.backgroundTintList = ColorStateList.valueOf(dotColor)
        binding.fsStatusSummaryText.text = when (activeCount) {
            0 -> getString(R.string.fs_status_off)
            1 -> getString(R.string.fs_status_active_one)
            else -> getString(R.string.fs_status_active_many, activeCount)
        }

        val container = binding.fsSharesListContainer
        container.removeAllViews()

        val sharesById = shares.associateBy { it.id }
        val dividerColor = ContextCompat.getColor(this, R.color.divider)

        var rowCount = 0
        for (preset in ShareConfigStore.PRESETS) {
            if (rowCount > 0) {
                container.addView(createInsetDivider(dividerColor))
            }
            val isTailclip = preset.id == ShareConfigStore.TAILCLIP_ID
            val existing = sharesById[preset.id]
            val hasGrant = existing != null && existing.treeUri.isNotBlank() &&
                hasPersistedUriPermission(Uri.parse(existing.treeUri), requireWrite = false)
            val activeMode = if (existing?.isActive == true && hasGrant) {
                ShareConfigStore.coerceMode(preset.id, existing.mode)
            } else {
                null
            }
            val grantedTailclip = if (isTailclip && hasGrant) existing else null
            container.addView(
                buildShareRow(
                    title = preset.name,
                    activeMode = activeMode,
                    allowReadWrite = isTailclip,
                    needsGrantPrompt = isTailclip && !hasGrant,
                    onGrantClick = if (isTailclip && !hasGrant) {
                        { launchDocumentTreePicker(preset = preset, targetMode = ShareMode.RW) }
                    } else null,
                    actionChipLabel = if (grantedTailclip != null) getString(R.string.fs_empty_trash) else null,
                    onActionChipClick = grantedTailclip?.let { share ->
                        { confirmEmptyTrash(share) }
                    },
                    onSelectMode = { targetMode ->
                        handlePresetModeSelection(preset, existing, targetMode)
                    }
                )
            )
            rowCount++
        }

        val customShares = shares.filter { !it.isPreset }
        for (custom in customShares) {
            if (rowCount > 0) {
                container.addView(createInsetDivider(dividerColor))
            }
            val activeMode = if (custom.isActive) ShareMode.RO else null
            container.addView(
                buildShareRow(
                    title = custom.name,
                    activeMode = activeMode,
                    allowReadWrite = false,
                    needsGrantPrompt = false,
                    onGrantClick = null,
                    actionChipLabel = getString(R.string.fs_remove_folder),
                    onActionChipClick = { removeCustomShare(custom) },
                    onSelectMode = { targetMode ->
                        handleCustomModeSelection(custom, targetMode)
                    }
                )
            )
            rowCount++
        }
    }

    private fun buildShareRow(
        title: String,
        activeMode: ShareMode?,
        allowReadWrite: Boolean,
        needsGrantPrompt: Boolean,
        onGrantClick: (() -> Unit)?,
        actionChipLabel: String?,
        onActionChipClick: (() -> Unit)?,
        onSelectMode: (ShareMode?) -> Unit
    ): View {
        val primaryText = ContextCompat.getColor(this, R.color.text_primary)
        val secondaryText = ContextCompat.getColor(this, R.color.text_secondary)
        val tertiaryText = ContextCompat.getColor(this, R.color.text_tertiary)
        val selectedText = ContextCompat.getColor(this, R.color.btn_primary_text)
        val dangerText = ContextCompat.getColor(this, R.color.dot_red)

        val row = LinearLayout(this).apply {
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            )
            orientation = LinearLayout.VERTICAL
            setPadding(0, dpToPx(12f), 0, dpToPx(12f))
        }

        val topLine = LinearLayout(this).apply {
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            )
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }

        val titleView = TextView(this).apply {
            text = title
            setTextColor(primaryText)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 15f)
            setTypeface(null, Typeface.BOLD)
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
            layoutParams = LinearLayout.LayoutParams(
                0,
                LinearLayout.LayoutParams.WRAP_CONTENT,
                1f
            )
        }
        topLine.addView(titleView)

        if (actionChipLabel != null && onActionChipClick != null) {
            val actionChip = TextView(this).apply {
                text = actionChipLabel
                setTextColor(dangerText)
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 11f)
                setTypeface(null, Typeface.BOLD)
                setBackgroundResource(R.drawable.bg_pill_danger)
                isClickable = true
                isFocusable = true
                setPadding(dpToPx(10f), dpToPx(4f), dpToPx(10f), dpToPx(4f))
                setOnClickListener { onActionChipClick() }
            }
            OneUiMotion.attachSpringPress(actionChip)
            topLine.addView(actionChip)
        }

        row.addView(topLine)

        if (needsGrantPrompt && onGrantClick != null) {
            val grantButton = TextView(this).apply {
                text = getString(R.string.fs_grant_tailclip_folder)
                gravity = Gravity.CENTER
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 13f)
                setTypeface(null, Typeface.BOLD)
                setTextColor(selectedText)
                setBackgroundResource(R.drawable.bg_pill_primary)
                isClickable = true
                isFocusable = true
                setPadding(dpToPx(14f), dpToPx(10f), dpToPx(14f), dpToPx(10f))
                layoutParams = LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.MATCH_PARENT,
                    LinearLayout.LayoutParams.WRAP_CONTENT
                ).apply {
                    topMargin = dpToPx(8f)
                }
                setOnClickListener { onGrantClick() }
            }
            OneUiMotion.attachSpringPress(grantButton)
            row.addView(grantButton)

            val hintView = TextView(this).apply {
                text = getString(R.string.fs_tailclip_grant_hint)
                setTextColor(tertiaryText)
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 11f)
                layoutParams = LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.MATCH_PARENT,
                    LinearLayout.LayoutParams.WRAP_CONTENT
                ).apply {
                    topMargin = dpToPx(6f)
                }
            }
            row.addView(hintView)
            return row
        }

        val segmentContainer = LinearLayout(this).apply {
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            ).apply {
                topMargin = dpToPx(8f)
            }
            orientation = LinearLayout.HORIZONTAL
            setBackgroundResource(R.drawable.bg_oneui_subcard)
            setPadding(dpToPx(3f), dpToPx(3f), dpToPx(3f), dpToPx(3f))
        }

        // Only TailClip offers Read-Write; all other shares offer Off | Read-Only only.
        val modes: List<Pair<ShareMode?, String>> = if (allowReadWrite) {
            listOf(
                null to getString(R.string.fs_mode_off),
                ShareMode.RO to getString(R.string.fs_mode_ro),
                ShareMode.RW to getString(R.string.fs_mode_rw)
            )
        } else {
            listOf(
                null to getString(R.string.fs_mode_off),
                ShareMode.RO to getString(R.string.fs_mode_ro)
            )
        }
        for ((mode, label) in modes) {
            val selected = activeMode == mode
            val pill = TextView(this).apply {
                text = label
                gravity = Gravity.CENTER
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 12f)
                setTypeface(null, if (selected) Typeface.BOLD else Typeface.NORMAL)
                setTextColor(if (selected) selectedText else secondaryText)
                if (selected) {
                    setBackgroundResource(R.drawable.bg_pill_primary)
                } else {
                    background = null
                }
                isClickable = true
                isFocusable = true
                setPadding(dpToPx(8f), dpToPx(7f), dpToPx(8f), dpToPx(7f))
                layoutParams = LinearLayout.LayoutParams(
                    0,
                    LinearLayout.LayoutParams.WRAP_CONTENT,
                    1f
                )
                setOnClickListener {
                    if (activeMode != mode) {
                        onSelectMode(mode)
                    }
                }
            }
            segmentContainer.addView(pill)
        }

        row.addView(segmentContainer)
        return row
    }

    private fun confirmEmptyTrash(tailclipShare: ShareEntry) {
        AlertDialog.Builder(this)
            .setTitle(R.string.fs_empty_trash_confirm_title)
            .setMessage(R.string.fs_empty_trash_confirm_body)
            .setPositiveButton(R.string.fs_empty_trash) { _, _ ->
                lifecycleScope.launch {
                    val result = runCatching {
                        withContext(Dispatchers.IO) {
                            SafTailclipWritableBackend(this@MainActivity) { listOf(tailclipShare) }
                                .emptyTrash(ShareConfigStore.TAILCLIP_ID)
                        }
                    }
                    result.onSuccess { count ->
                        DebugEventLog.log("FS", "Emptied TailClip trash ($count item(s))")
                        val msg = if (count > 0) {
                            getString(R.string.fs_empty_trash_done_toast, count)
                        } else {
                            getString(R.string.fs_empty_trash_already_empty_toast)
                        }
                        Toast.makeText(this@MainActivity, msg, Toast.LENGTH_SHORT).show()
                    }.onFailure { err ->
                        DebugEventLog.log("FS", "Empty trash failed: ${err.message}")
                        Toast.makeText(
                            this@MainActivity,
                            getString(R.string.fs_empty_trash_error_toast),
                            Toast.LENGTH_LONG
                        ).show()
                    }
                }
            }
            .setNegativeButton(android.R.string.cancel, null)
            .show()
    }

    private fun createInsetDivider(color: Int): View {
        return View(this).apply {
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                1
            )
            setBackgroundColor(color)
        }
    }

    private fun handlePresetModeSelection(
        preset: PresetShareSpec,
        existing: ShareEntry?,
        targetMode: ShareMode?
    ) {
        val safeMode = targetMode?.let { ShareConfigStore.coerceMode(preset.id, it) }
        if (safeMode == null) {
            lifecycleScope.launch {
                shareConfigStore.setShareEnabled(preset.id, enabled = false)
                DebugEventLog.log("FS", "Disabled ${preset.name}")
            }
            return
        }

        val uriStr = existing?.treeUri.orEmpty()
        val requireWrite = preset.id == ShareConfigStore.TAILCLIP_ID && safeMode == ShareMode.RW
        val hasPerm = uriStr.isNotBlank() &&
            hasPersistedUriPermission(Uri.parse(uriStr), requireWrite = requireWrite)
        if (hasPerm) {
            lifecycleScope.launch {
                shareConfigStore.setShareMode(preset.id, safeMode, enabled = true)
                DebugEventLog.log("FS", "Updated ${preset.name} to ${safeMode.wireValue}")
            }
        } else {
            launchDocumentTreePicker(preset = preset, targetMode = safeMode)
        }
    }

    private fun handleCustomModeSelection(share: ShareEntry, targetMode: ShareMode?) {
        lifecycleScope.launch {
            if (targetMode == null) {
                shareConfigStore.setShareEnabled(share.id, enabled = false)
                DebugEventLog.log("FS", "Disabled ${share.name}")
            } else {
                val safeMode = ShareConfigStore.coerceMode(share.id, targetMode)
                shareConfigStore.setShareMode(share.id, safeMode, enabled = true)
                DebugEventLog.log("FS", "Updated ${share.name} to ${safeMode.wireValue}")
            }
        }
    }

    private fun removeCustomShare(share: ShareEntry) {
        if (share.treeUri.isNotBlank()) {
            runCatching {
                contentResolver.releasePersistableUriPermission(
                    Uri.parse(share.treeUri),
                    Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION
                )
            }
        }
        lifecycleScope.launch {
            shareConfigStore.removeShare(share.id)
            DebugEventLog.log("FS", "Removed custom folder ${share.name}")
            Toast.makeText(
                this@MainActivity,
                getString(R.string.fs_folder_removed_toast, share.name),
                Toast.LENGTH_SHORT
            ).show()
        }
    }

    private fun hasPersistedUriPermission(treeUri: Uri, requireWrite: Boolean): Boolean {
        return contentResolver.persistedUriPermissions.any { perm ->
            perm.uri == treeUri && perm.isReadPermission && (!requireWrite || perm.isWritePermission)
        }
    }

    private fun launchDocumentTreePicker(preset: PresetShareSpec?, targetMode: ShareMode) {
        val isTailclip = preset?.id == ShareConfigStore.TAILCLIP_ID
        val safeMode = if (isTailclip) targetMode else ShareMode.RO
        if (isTailclip) {
            // Ensure Download/TailClip exists so the SAF picker opens directly inside it.
            runCatching {
                val downloads = Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS)
                File(downloads, "TailClip").mkdirs()
            }
        }
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
            val baseFlags = Intent.FLAG_GRANT_READ_URI_PERMISSION or
                Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION or
                Intent.FLAG_GRANT_PREFIX_URI_PERMISSION
            // Only the built-in TailClip folder requests write permission; all others are read-flag only.
            addFlags(
                if (isTailclip && safeMode == ShareMode.RW) {
                    baseFlags or Intent.FLAG_GRANT_WRITE_URI_PERMISSION
                } else {
                    baseFlags
                }
            )
            if (preset != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                val initialUri = DocumentsContract.buildDocumentUri(
                    "com.android.externalstorage.documents",
                    "primary:${preset.initialSubpath}"
                )
                putExtra(DocumentsContract.EXTRA_INITIAL_URI, initialUri)
            }
        }
        pendingFolderRequest = PendingFolderRequest(preset = preset, targetMode = safeMode)
        runCatching {
            documentTreeLauncher.launch(intent)
        }.onFailure {
            pendingFolderRequest = null
            Toast.makeText(
                this,
                getString(R.string.fs_picker_unavailable_toast),
                Toast.LENGTH_LONG
            ).show()
        }
    }

    private fun extractFolderDisplayName(treeUri: Uri): String {
        val docId = runCatching { DocumentsContract.getTreeDocumentId(treeUri) }.getOrNull().orEmpty()
        val afterColon = docId.substringAfter(':', docId)
        val leaf = afterColon.trimEnd('/').substringAfterLast('/').trim()
        return leaf.ifEmpty { "Folder" }
    }

    private fun renderActivityEntries(entries: List<DebugLogEntry>) {
        val container = binding.activityListContainer
        container.removeAllViews()

        if (entries.isEmpty()) {
            binding.activityEmptyText.visibility = View.VISIBLE
            binding.activityMoreChip.visibility = View.GONE
            binding.activityClearChip.visibility = View.GONE
            return
        }

        binding.activityEmptyText.visibility = View.GONE
        binding.activityClearChip.visibility = View.VISIBLE
        binding.activityMoreChip.visibility = if (entries.size > 3) View.VISIBLE else View.GONE
        binding.activityMoreChip.text = getString(
            if (activityExpanded) R.string.chip_less else R.string.chip_more
        )

        val limit = if (activityExpanded) 20 else 3
        val visibleEntries = entries.asReversed().take(limit)
        val dividerColor = ContextCompat.getColor(this, R.color.divider)
        val primaryColor = ContextCompat.getColor(this, R.color.text_primary)
        val tertiaryColor = ContextCompat.getColor(this, R.color.text_tertiary)

        visibleEntries.forEachIndexed { index, entry ->
            if (index > 0) {
                val divider = View(this).apply {
                    layoutParams = LinearLayout.LayoutParams(
                        LinearLayout.LayoutParams.MATCH_PARENT,
                        1
                    )
                    setBackgroundColor(dividerColor)
                }
                container.addView(divider)
            }

            val row = LinearLayout(this).apply {
                layoutParams = LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.MATCH_PARENT,
                    LinearLayout.LayoutParams.WRAP_CONTENT
                )
                orientation = LinearLayout.HORIZONTAL
                gravity = Gravity.CENTER_VERTICAL
                setPadding(0, dpToPx(10f), 0, dpToPx(10f))
            }

            val timeView = TextView(this).apply {
                text = timeFormatter.format(Instant.ofEpochMilli(entry.timestampMs))
                setTextColor(tertiaryColor)
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 11f)
                typeface = Typeface.MONOSPACE
                layoutParams = LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.WRAP_CONTENT,
                    LinearLayout.LayoutParams.WRAP_CONTENT
                ).apply {
                    marginEnd = dpToPx(10f)
                }
            }

            val msgView = TextView(this).apply {
                text = "${entry.tag} · ${entry.message}"
                setTextColor(primaryColor)
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 13f)
                maxLines = 2
                ellipsize = TextUtils.TruncateAt.END
                layoutParams = LinearLayout.LayoutParams(
                    0,
                    LinearLayout.LayoutParams.WRAP_CONTENT,
                    1f
                )
            }

            row.addView(timeView)
            row.addView(msgView)
            container.addView(row)
        }
    }

    private fun showQuickSetupSheet() {
        val dialog = BottomSheetDialog(this)
        val sheetBinding = LayoutQuickSetupSheetBinding.inflate(layoutInflater)
        dialog.setContentView(sheetBinding.root)
        activeSheetBinding = sheetBinding

        listOf(
            sheetBinding.sheetNotifPill,
            sheetBinding.sheetBatteryPill,
            sheetBinding.sheetGotItButton
        ).forEach { OneUiMotion.attachSpringPress(it) }

        sheetBinding.sheetNotifPill.setOnClickListener {
            requestNotificationPermission()
        }
        sheetBinding.sheetBatteryPill.setOnClickListener {
            requestUnrestrictedBattery()
        }
        sheetBinding.sheetGotItButton.setOnClickListener {
            dialog.dismiss()
        }

        dialog.setOnDismissListener {
            if (activeSheetBinding === sheetBinding) {
                activeSheetBinding = null
            }
        }

        refreshQuickSetupSheetPills()
        dialog.show()
    }

    private fun refreshQuickSetupSheetPills() {
        val sheet = activeSheetBinding ?: return
        val notifGranted = isNotificationPermissionGranted()
        sheet.sheetNotifPill.text = getString(
            if (notifGranted) R.string.quick_setup_perm_notifications_done
            else R.string.quick_setup_perm_notifications
        )
        sheet.sheetNotifPill.alpha = if (notifGranted) 0.6f else 1f

        val batteryUnrestricted = isIgnoringBatteryOptimizations()
        sheet.sheetBatteryPill.text = getString(
            if (batteryUnrestricted) R.string.quick_setup_perm_battery_done
            else R.string.quick_setup_perm_battery
        )
        sheet.sheetBatteryPill.alpha = if (batteryUnrestricted) 0.6f else 1f
    }

    private fun updateStatusDotPulse(pulsing: Boolean) {
        if (pulsing) {
            if (pulseAnimator?.isRunning == true) return
            pulseAnimator = ObjectAnimator.ofFloat(binding.heroStatusDot, View.ALPHA, 1f, 0.3f).apply {
                duration = 700L
                repeatMode = ValueAnimator.REVERSE
                repeatCount = ValueAnimator.INFINITE
                start()
            }
        } else {
            pulseAnimator?.cancel()
            pulseAnimator = null
            binding.heroStatusDot.alpha = 1f
        }
    }

    private fun launchQrScanner() {
        val options = GmsBarcodeScannerOptions.Builder()
            .setBarcodeFormats(Barcode.FORMAT_QR_CODE)
            .enableAutoZoom()
            .build()
        val scanner = GmsBarcodeScanning.getClient(this, options)
        scanner.startScan()
            .addOnSuccessListener { barcode ->
                val raw = barcode.rawValue.orEmpty()
                TailClipConfig.parsePairingUri(raw)
                    .onSuccess { payload -> applyPairing(payload) }
                    .onFailure { err ->
                        Toast.makeText(
                            this,
                            err.message ?: "Invalid TailClip QR code",
                            Toast.LENGTH_LONG
                        ).show()
                    }
            }
            .addOnFailureListener { err ->
                Toast.makeText(
                    this,
                    err.message ?: "QR scanner unavailable",
                    Toast.LENGTH_LONG
                ).show()
            }
    }

    private fun handleDeepLinkIntent(intent: Intent?) {
        val uri = intent?.data ?: return
        if (uri.scheme == "tailclip" && uri.host == "pair") {
            TailClipConfig.parsePairingUri(uri.toString())
                .onSuccess { payload -> applyPairing(payload) }
                .onFailure { err ->
                    Toast.makeText(this, err.message ?: "Invalid pairing link", Toast.LENGTH_LONG).show()
                }
        }
    }

    private fun applyPairing(payload: PairingPayload) {
        fieldsPopulated = true
        userToggledDetails = false
        tokenRevealed = false
        currentToken = payload.token

        binding.hostInput.setText(payload.host)
        binding.portInput.setText(payload.port.toString())
        binding.tokenInput.setText(payload.token)
        binding.macNameInput.setText(payload.macName)
        updateTokenFieldVisibility()

        DebugEventLog.log("PAIR", "Paired with ${payload.macName} (${payload.host}:${payload.port})")

        lifecycleScope.launch {
            config.savePairing(payload)
            config.setOnboardingCompleted(true)
            startSyncService()
            requestNotificationPermissionIfNeeded()
            Toast.makeText(
                this@MainActivity,
                "Paired with ${payload.macName}",
                Toast.LENGTH_SHORT
            ).show()
        }
    }

    private fun startSyncService() {
        val intent = Intent(this, SyncService::class.java).apply {
            action = SyncService.ACTION_START
        }
        ContextCompat.startForegroundService(this, intent)
    }

    private fun stopSyncService() {
        val intent = Intent(this, SyncService::class.java).apply {
            action = SyncService.ACTION_STOP
        }
        startService(intent)
    }

    private fun openTailscaleApp() {
        val launch = packageManager.getLaunchIntentForPackage(TAILSCALE_PACKAGE)
        if (launch != null) {
            runCatching {
                startActivity(launch)
                return
            }
        }
        val marketIntent = Intent(Intent.ACTION_VIEW, Uri.parse("market://details?id=$TAILSCALE_PACKAGE"))
        val webIntent = Intent(
            Intent.ACTION_VIEW,
            Uri.parse("https://play.google.com/store/apps/details?id=$TAILSCALE_PACKAGE")
        )
        runCatching { startActivity(marketIntent) }
            .onFailure {
                runCatching { startActivity(webIntent) }
                    .onFailure {
                        Toast.makeText(
                            this,
                            "Install Tailscale from Google Play Store",
                            Toast.LENGTH_LONG
                        ).show()
                    }
            }
    }

    private fun isNotificationPermissionGranted(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return true
        return ContextCompat.checkSelfPermission(
            this,
            Manifest.permission.POST_NOTIFICATIONS
        ) == PackageManager.PERMISSION_GRANTED
    }

    private fun requestNotificationPermissionIfNeeded() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU && !isNotificationPermissionGranted()) {
            notificationPermissionLauncher.launch(Manifest.permission.POST_NOTIFICATIONS)
        }
    }

    private fun requestNotificationPermission() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU || isNotificationPermissionGranted()) {
            refreshQuickSetupSheetPills()
            return
        }
        if (!notificationRequestedOnce ||
            shouldShowRequestPermissionRationale(Manifest.permission.POST_NOTIFICATIONS)
        ) {
            notificationRequestedOnce = true
            notificationPermissionLauncher.launch(Manifest.permission.POST_NOTIFICATIONS)
        } else {
            openAppNotificationSettings()
        }
    }

    private fun openAppNotificationSettings() {
        val intent = Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).apply {
            putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
        }
        runCatching { startActivity(intent) }
            .onFailure { openAppInfoSettings() }
    }

    private fun isIgnoringBatteryOptimizations(): Boolean {
        val pm = getSystemService(Context.POWER_SERVICE) as? PowerManager ?: return false
        return pm.isIgnoringBatteryOptimizations(packageName)
    }

    private fun requestUnrestrictedBattery() {
        if (isIgnoringBatteryOptimizations()) {
            refreshQuickSetupSheetPills()
            return
        }
        val directIntent = Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS).apply {
            data = Uri.parse("package:$packageName")
        }
        runCatching { startActivity(directIntent) }
            .onFailure {
                runCatching {
                    startActivity(Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS))
                }.onFailure {
                    openAppInfoSettings()
                }
            }
    }

    private fun openAppInfoSettings() {
        val intent = Intent(
            Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
            Uri.parse("package:$packageName")
        )
        runCatching { startActivity(intent) }
            .onFailure {
                Toast.makeText(
                    this,
                    "Open Android Settings > Apps > ${getString(R.string.app_name)}",
                    Toast.LENGTH_LONG
                ).show()
            }
    }


    private var pendingApkFile: File? = null

    private fun checkForUpdatesAndInstall() {
        binding.checkUpdatesButton.isEnabled = false
        binding.checkUpdatesButton.text = getString(R.string.checking_for_updates)

        lifecycleScope.launch(Dispatchers.IO) {
            try {
                val candidate = AppUpdater.checkForUpdate(BuildConfig.VERSION_NAME, BuildConfig.VERSION_CODE, includePrereleases = true)
                withContext(Dispatchers.Main) {
                    if (candidate == null) {
                        binding.checkUpdatesButton.isEnabled = true
                        binding.checkUpdatesButton.text = getString(R.string.check_for_updates)
                        Toast.makeText(this@MainActivity, getString(R.string.up_to_date_toast, BuildConfig.VERSION_NAME), Toast.LENGTH_SHORT).show()
                    } else {
                        binding.checkUpdatesButton.text = getString(R.string.downloading_progress, 0)
                        downloadAndInstallCandidate(candidate)
                    }
                }
            } catch (e: Exception) {
                withContext(Dispatchers.Main) {
                    binding.checkUpdatesButton.isEnabled = true
                    binding.checkUpdatesButton.text = getString(R.string.check_for_updates)
                    Toast.makeText(this@MainActivity, R.string.update_check_failed_toast, Toast.LENGTH_SHORT).show()
                }
            }
        }
    }

    private fun downloadAndInstallCandidate(candidate: AppUpdateCandidate) {
        lifecycleScope.launch(Dispatchers.IO) {
            try {
                val apkFile = AppUpdater.downloadVerifiedApk(candidate, cacheDir) { progress ->
                    lifecycleScope.launch(Dispatchers.Main) {
                        binding.checkUpdatesButton.text = getString(R.string.downloading_progress, progress)
                    }
                }
                withContext(Dispatchers.Main) {
                    binding.checkUpdatesButton.isEnabled = true
                    binding.checkUpdatesButton.text = getString(R.string.check_for_updates)
                    pendingApkFile = apkFile
                    val launched = AppUpdater.launchInstaller(this@MainActivity, apkFile)
                    if (!launched && Build.VERSION.SDK_INT >= 26) {
                        Toast.makeText(this@MainActivity, "Please allow installing apps from TailClip, then return to install update", Toast.LENGTH_LONG).show()
                        val intent = Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES, Uri.parse("package:$packageName"))
                        startActivity(intent)
                    }
                }
            } catch (e: Exception) {
                withContext(Dispatchers.Main) {
                    binding.checkUpdatesButton.isEnabled = true
                    binding.checkUpdatesButton.text = getString(R.string.check_for_updates)
                    Toast.makeText(this@MainActivity, R.string.update_install_failed_toast, Toast.LENGTH_SHORT).show()
                }
            }
        }
    }

    private fun renderPhotoExplorerCard() {
        suppressPhotoSwitchCallback = true
        photoExplorerSwitch.isChecked = latestPhotoEnabled
        suppressPhotoSwitchCallback = false

        val access = photoConfigStore.resolveMediaAccessState()

        val dotColorRes = when {
            !latestPhotoEnabled -> R.color.switch_track_off
            access != MediaAccessState.NONE -> R.color.dot_green
            else -> R.color.dot_amber
        }
        val dotColor = ContextCompat.getColor(this, dotColorRes)
        photoStatusDot.backgroundTintList = ColorStateList.valueOf(dotColor)

        val subtitleRes = when {
            !latestPhotoEnabled -> R.string.photo_status_off
            access == MediaAccessState.NONE -> R.string.photo_status_permission_required
            access == MediaAccessState.FULL -> R.string.photo_status_full
            else -> R.string.photo_status_partial
        }
        photoStatusSubtitle.text = getString(subtitleRes)

        when {
            latestPhotoEnabled && access == MediaAccessState.PARTIAL -> {
                manageSelectedPhotosButton.visibility = View.VISIBLE
                manageSelectedPhotosButton.text = getString(R.string.photo_manage_selected)
            }
            latestPhotoEnabled && access == MediaAccessState.NONE -> {
                manageSelectedPhotosButton.visibility = View.VISIBLE
                manageSelectedPhotosButton.text = getString(R.string.photo_grant_access)
            }
            else -> {
                manageSelectedPhotosButton.visibility = View.GONE
            }
        }
    }

    private fun notifyReconcilePhotoServer() {
        lifecycleScope.launch {
            val snapshot = config.configFlow.first()
            val isPaired = snapshot.isPaired || TransferTracker.state.value.isPaired
            if (isPaired) {
                runCatching {
                    val intent = Intent(this@MainActivity, SyncService::class.java).apply {
                        action = "com.mugunth13labs.tailclip.action.RECONCILE_PHOTO_SERVER"
                    }
                    startService(intent)
                }
            }
        }
    }

    private fun dpToPx(dp: Float): Int {
        return TypedValue.applyDimension(
            TypedValue.COMPLEX_UNIT_DIP,
            dp,
            resources.displayMetrics
        ).toInt()
    }

    companion object {
        private const val TAILSCALE_PACKAGE = "com.tailscale.ipn"

        @Suppress("DEPRECATION")
        fun isVpnTransportActive(context: Context): Boolean {
            val cm = context.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
                ?: return false
            val active = cm.activeNetwork
            if (active != null) {
                val activeCaps = cm.getNetworkCapabilities(active)
                if (activeCaps?.hasTransport(NetworkCapabilities.TRANSPORT_VPN) == true) {
                    return true
                }
            }
            val networks = cm.allNetworks
            for (network in networks) {
                val caps = cm.getNetworkCapabilities(network) ?: continue
                if (caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) {
                    return true
                }
            }
            return false
        }
    }
}
