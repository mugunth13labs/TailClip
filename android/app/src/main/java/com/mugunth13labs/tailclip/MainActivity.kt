package com.mugunth13labs.tailclip

import android.Manifest
import android.animation.ObjectAnimator
import android.animation.ValueAnimator
import android.content.ClipData
import android.content.ClipboardManager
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
import android.os.PowerManager
import android.provider.Settings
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
import com.mugunth13labs.tailclip.databinding.ActivityMainBinding
import com.mugunth13labs.tailclip.databinding.LayoutQuickSetupSheetBinding
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.launch
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter

class MainActivity : AppCompatActivity() {

    private lateinit var binding: ActivityMainBinding
    private lateinit var config: TailClipConfig

    private var fieldsPopulated = false
    private var detailsExpanded = false
    private var userToggledDetails = false
    private var tokenRevealed = false
    private var activityExpanded = false
    private var currentToken = ""
    private var lastConnectionState: ConnectionState? = null
    private var pulseAnimator: ObjectAnimator? = null

    private var activeSheetBinding: LayoutQuickSetupSheetBinding? = null
    private var notificationRequestedOnce = false

    private val timeFormatter: DateTimeFormatter =
        DateTimeFormatter.ofPattern("HH:mm:ss").withZone(ZoneId.systemDefault())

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
        setupInsets()
        setupMotionAndScroll()
        setupEditionRows()
        setupListeners()
        observeState()

        refreshTailscaleRow()
        refreshAutoCopyRow(animate = false)
        setDetailsExpanded(expanded = false, animate = false)
        handleDeepLinkIntent(intent)
    }

    override fun onResume() {
        super.onResume()
        refreshTailscaleRow()
        refreshAutoCopyRow(animate = true)
        refreshQuickSetupSheetPills()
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
            binding.activityMoreChip,
            binding.activityClearChip
        ).forEach { OneUiMotion.attachSpringPress(it) }
    }

    private fun setupEditionRows() {
        if (BuildConfig.HAS_AUTO_COPY) {
            binding.autoCopyRow.visibility = View.VISIBLE
            binding.sendToMacRow.visibility = View.GONE
        } else {
            binding.autoCopyRow.visibility = View.GONE
            binding.sendToMacRow.visibility = View.VISIBLE
        }
    }

    private fun setupListeners() {
        binding.quickSetupButton.setOnClickListener {
            showQuickSetupSheet()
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

        binding.autoCopyRow.setOnClickListener {
            if (!BuildConfig.HAS_AUTO_COPY) return@setOnClickListener
            val enabled = ClipboardAccessibilityService.isEnabledInSettings(this)
            if (enabled) {
                openAccessibilitySettings()
            } else {
                showAutoCopyGuidanceDialog()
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
                    DebugEventLog.log("UI", if (nextPaused) "Sync paused" else "Sync resumed")
                }
            }
        }

        binding.disconnectButton.setOnClickListener {
            val state = TransferTracker.state.value
            if (!state.isPaired) return@setOnClickListener
            if (state.serviceRunning) {
                stopSyncService()
                DebugEventLog.log("UI", "Disconnected sync service")
            }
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
                        updateTokenFieldVisibility()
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
            ConnectionState.PAUSED -> "Sync paused · $macDisplay"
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
            binding.disconnectButton.isEnabled = state.serviceRunning
            binding.disconnectButton.alpha = if (state.serviceRunning) 1f else 0.42f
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

    private fun refreshAutoCopyRow(animate: Boolean) {
        if (!BuildConfig.HAS_AUTO_COPY) return
        val enabled = ClipboardAccessibilityService.isEnabledInSettings(this)
        binding.autoCopySubtitle.text = getString(
            if (enabled) R.string.row_auto_copy_on else R.string.row_auto_copy_off
        )
        OneUiMotion.updateOneUiSwitch(
            track = binding.autoCopySwitchTrack,
            thumb = binding.autoCopySwitchThumb,
            checked = enabled,
            animate = animate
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

        sheetBinding.sheetAutoCopyGroup.visibility =
            if (BuildConfig.HAS_AUTO_COPY) View.VISIBLE else View.GONE

        listOf(
            sheetBinding.sheetNotifPill,
            sheetBinding.sheetBatteryPill,
            sheetBinding.sheetAppInfoPill,
            sheetBinding.sheetAccessibilityPill,
            sheetBinding.sheetGotItButton
        ).forEach { OneUiMotion.attachSpringPress(it) }

        sheetBinding.sheetNotifPill.setOnClickListener {
            requestNotificationPermission()
        }
        sheetBinding.sheetBatteryPill.setOnClickListener {
            requestUnrestrictedBattery()
        }
        sheetBinding.sheetAppInfoPill.setOnClickListener {
            openAppInfoSettings()
        }
        sheetBinding.sheetAccessibilityPill.setOnClickListener {
            openAccessibilitySettings()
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

        if (BuildConfig.HAS_AUTO_COPY) {
            val autoCopyOn = ClipboardAccessibilityService.isEnabledInSettings(this)
            sheet.sheetAccessibilityPill.text = getString(
                if (autoCopyOn) R.string.quick_setup_perm_accessibility_done
                else R.string.quick_setup_perm_accessibility
            )
            sheet.sheetAccessibilityPill.alpha = if (autoCopyOn) 0.6f else 1f
        }
    }

    private fun showAutoCopyGuidanceDialog() {
        AlertDialog.Builder(this)
            .setTitle(R.string.autocopy_guide_title)
            .setMessage(R.string.autocopy_guide_body)
            .setPositiveButton(R.string.autocopy_open_accessibility) { _, _ ->
                openAccessibilitySettings()
            }
            .setNeutralButton(R.string.autocopy_open_app_info) { _, _ ->
                openAppInfoSettings()
            }
            .setNegativeButton(R.string.autocopy_close, null)
            .show()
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

    private fun openAccessibilitySettings() {
        runCatching {
            startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS))
        }.onFailure {
            Toast.makeText(
                this,
                "Open Android Settings > Accessibility > ${getString(R.string.accessibility_service_label)}",
                Toast.LENGTH_LONG
            ).show()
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
