package com.mugunth13labs.tailclip13

import android.Manifest
import android.animation.ObjectAnimator
import android.animation.ValueAnimator
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.res.ColorStateList
import android.os.Build
import android.os.Bundle
import android.provider.Settings
import android.transition.TransitionManager
import android.util.TypedValue
import android.view.View
import android.view.ViewGroup
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.ProgressBar
import android.widget.ScrollView
import android.widget.TextView
import android.widget.Toast
import androidx.activity.result.contract.ActivityResultContracts
import androidx.appcompat.app.AppCompatActivity
import androidx.core.content.ContextCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.lifecycleScope
import androidx.lifecycle.repeatOnLifecycle
import com.google.android.material.bottomsheet.BottomSheetDialog
import com.google.android.material.button.MaterialButton
import com.google.mlkit.vision.barcode.common.Barcode
import com.google.mlkit.vision.codescanner.GmsBarcodeScannerOptions
import com.google.mlkit.vision.codescanner.GmsBarcodeScanning
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.launch

class MainActivity : AppCompatActivity() {

    private lateinit var config: TailClipConfig

    private lateinit var rootContainer: ViewGroup
    private lateinit var logsButton: MaterialButton
    private lateinit var statusDot: View
    private lateinit var statusBadgeText: TextView
    private lateinit var macInfoText: TextView
    private lateinit var tailscaleNoticeText: TextView
    private lateinit var startStopButton: MaterialButton
    private lateinit var pauseResumeButton: MaterialButton
    private lateinit var sendClipButton: MaterialButton

    private lateinit var autoCopyRow: LinearLayout
    private lateinit var autoCopyDivider: View
    private lateinit var autoCopyStatusText: TextView
    private lateinit var autoCopyActionText: TextView

    private lateinit var activeTransferContainer: LinearLayout
    private lateinit var transferTitleText: TextView
    private lateinit var transferProgressBar: ProgressBar
    private lateinit var transferStatsText: TextView
    private lateinit var cancelTransferButton: MaterialButton
    private lateinit var lastOutcomeText: TextView

    private lateinit var connectionDetailsHeader: LinearLayout
    private lateinit var connectionDetailsChevron: TextView
    private lateinit var connectionDetailsContainer: LinearLayout
    private lateinit var scanQrButton: MaterialButton
    private lateinit var hostInput: EditText
    private lateinit var portInput: EditText
    private lateinit var tokenInput: EditText
    private lateinit var macNameInput: EditText
    private lateinit var saveManualButton: MaterialButton
    private lateinit var setupGuideButton: MaterialButton

    private var fieldsPopulated = false
    private var detailsExpanded = true
    private var userToggledDetails = false
    private var startupChecked = false
    private var lastConnectionState: ConnectionState? = null
    private var pulseAnimator: ObjectAnimator? = null

    private val notificationPermissionLauncher = registerForActivityResult(
        ActivityResultContracts.RequestPermission()
    ) { /* Permission result handled gracefully by MediaSaver/SyncService */ }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        setContentView(R.layout.activity_main)

        startupChecked = savedInstanceState?.getBoolean(STATE_STARTUP_CHECKED, false) ?: false

        config = TailClipConfig(this)
        bindViews()
        setupListeners()
        observeState()
        updateAutoCopyRow()
        handleDeepLinkIntent(intent)
    }

    override fun onSaveInstanceState(outState: Bundle) {
        super.onSaveInstanceState(outState)
        outState.putBoolean(STATE_STARTUP_CHECKED, startupChecked)
    }

    override fun onResume() {
        super.onResume()
        updateAutoCopyRow()
    }

    override fun onDestroy() {
        pulseAnimator?.cancel()
        pulseAnimator = null
        super.onDestroy()
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        handleDeepLinkIntent(intent)
    }

    private fun bindViews() {
        rootContainer = findViewById(R.id.rootContainer)
        logsButton = findViewById(R.id.logsButton)
        statusDot = findViewById(R.id.statusDot)
        statusBadgeText = findViewById(R.id.statusBadgeText)
        macInfoText = findViewById(R.id.macInfoText)
        tailscaleNoticeText = findViewById(R.id.tailscaleNoticeText)
        startStopButton = findViewById(R.id.startStopButton)
        pauseResumeButton = findViewById(R.id.pauseResumeButton)
        sendClipButton = findViewById(R.id.sendClipButton)

        autoCopyRow = findViewById(R.id.autoCopyRow)
        autoCopyDivider = findViewById(R.id.autoCopyDivider)
        autoCopyStatusText = findViewById(R.id.autoCopyStatusText)
        autoCopyActionText = findViewById(R.id.autoCopyActionText)

        activeTransferContainer = findViewById(R.id.activeTransferContainer)
        transferTitleText = findViewById(R.id.transferTitleText)
        transferProgressBar = findViewById(R.id.transferProgressBar)
        transferStatsText = findViewById(R.id.transferStatsText)
        cancelTransferButton = findViewById(R.id.cancelTransferButton)
        lastOutcomeText = findViewById(R.id.lastOutcomeText)

        connectionDetailsHeader = findViewById(R.id.connectionDetailsHeader)
        connectionDetailsChevron = findViewById(R.id.connectionDetailsChevron)
        connectionDetailsContainer = findViewById(R.id.connectionDetailsContainer)
        scanQrButton = findViewById(R.id.scanQrButton)
        hostInput = findViewById(R.id.hostInput)
        portInput = findViewById(R.id.portInput)
        tokenInput = findViewById(R.id.tokenInput)
        macNameInput = findViewById(R.id.macNameInput)
        saveManualButton = findViewById(R.id.saveManualButton)
        setupGuideButton = findViewById(R.id.setupGuideButton)

        setDetailsExpanded(expanded = true, animate = false)
    }

    private fun setupListeners() {
        logsButton.setOnClickListener {
            showDebugLogsSheet()
        }

        startStopButton.setOnClickListener {
            val state = TransferTracker.state.value
            if (state.serviceRunning) {
                stopSyncService()
            } else {
                if (!state.isPaired) {
                    Toast.makeText(this, getString(R.string.pair_first_toast), Toast.LENGTH_SHORT).show()
                    setDetailsExpanded(expanded = true, animate = true)
                } else {
                    startSyncService()
                }
            }
        }

        pauseResumeButton.setOnClickListener {
            if (!TransferTracker.state.value.isPaired) return@setOnClickListener
            lifecycleScope.launch {
                val current = config.current()
                val nextPaused = !current.paused
                config.setPaused(nextPaused)
                DebugEventLog.log("UI", if (nextPaused) "Sync paused" else "Sync resumed")
            }
        }

        sendClipButton.setOnClickListener {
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

        autoCopyRow.setOnClickListener {
            if (!BuildConfig.HAS_AUTO_COPY) return@setOnClickListener
            runCatching {
                startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS))
            }.onFailure {
                Toast.makeText(this, "Open Android Settings > Accessibility > TailClip13", Toast.LENGTH_LONG).show()
            }
        }

        cancelTransferButton.setOnClickListener {
            TransferTracker.cancelActive()
        }

        connectionDetailsHeader.setOnClickListener {
            userToggledDetails = true
            setDetailsExpanded(expanded = !detailsExpanded, animate = true)
        }

        scanQrButton.setOnClickListener {
            launchQrScanner()
        }

        saveManualButton.setOnClickListener {
            val result = TailClipConfig.validateManualPairing(
                host = hostInput.text.toString(),
                portText = portInput.text.toString(),
                token = tokenInput.text.toString(),
                macName = macNameInput.text.toString()
            )
            result.onSuccess { payload ->
                applyPairing(payload)
            }.onFailure { err ->
                Toast.makeText(this, err.message ?: "Invalid pairing settings", Toast.LENGTH_LONG).show()
            }
        }

        setupGuideButton.setOnClickListener {
            launchOnboarding(startStep = 1)
        }
    }

    private fun observeState() {
        lifecycleScope.launch {
            repeatOnLifecycle(Lifecycle.State.STARTED) {
                launch {
                    config.configFlow.collectLatest { snapshot ->
                        TransferTracker.updateFromConfig(snapshot)
                        if (!fieldsPopulated && snapshot.isPaired) {
                            fieldsPopulated = true
                            hostInput.setText(snapshot.host)
                            portInput.setText(snapshot.port.toString())
                            tokenInput.setText(snapshot.token)
                            macNameInput.setText(snapshot.macName)
                        }
                        if (!startupChecked) {
                            startupChecked = true
                            val deepLink = isPairingDeepLink(intent)
                            if (!deepLink && (!snapshot.onboardingCompleted || !snapshot.isPaired)) {
                                launchOnboarding(startStep = 1)
                            } else {
                                requestNotificationPermissionIfNeeded()
                            }
                        }
                    }
                }
                launch {
                    TransferTracker.state.collectLatest { state ->
                        renderState(state)
                    }
                }
            }
        }
    }

    private fun renderState(state: TrackerState) {
        val dotColorRes = when (state.connectionState) {
            ConnectionState.NOT_PAIRED,
            ConnectionState.DISCONNECTED -> R.color.status_disconnected
            ConnectionState.CONNECTING -> R.color.status_paused
            ConnectionState.CONNECTED -> R.color.status_connected
            ConnectionState.PAUSED -> R.color.status_paused
        }
        statusDot.backgroundTintList = ColorStateList.valueOf(ContextCompat.getColor(this, dotColorRes))
        updateStatusDotPulse(state.connectionState == ConnectionState.CONNECTING)

        val macDisplay = state.macName.ifBlank { state.host.ifBlank { "Mac" } }
        statusBadgeText.text = when (state.connectionState) {
            ConnectionState.NOT_PAIRED -> getString(R.string.status_not_paired)
            ConnectionState.DISCONNECTED -> getString(R.string.status_disconnected)
            ConnectionState.CONNECTING -> getString(R.string.status_connecting)
            ConnectionState.CONNECTED -> "Connected to $macDisplay"
            ConnectionState.PAUSED -> getString(R.string.status_paused)
        }

        // Hide IP/host clutter once connected (details live in the collapsible section)
        when (state.connectionState) {
            ConnectionState.CONNECTED -> {
                macInfoText.visibility = View.GONE
            }
            ConnectionState.NOT_PAIRED -> {
                macInfoText.visibility = View.VISIBLE
                macInfoText.text = "Scan your Mac's QR code or enter pairing details below"
            }
            ConnectionState.CONNECTING -> {
                macInfoText.visibility = View.VISIBLE
                macInfoText.text = "Connecting to $macDisplay over Tailscale…"
            }
            ConnectionState.PAUSED -> {
                macInfoText.visibility = View.VISIBLE
                macInfoText.text = "Connected to $macDisplay · Sync paused"
            }
            ConnectionState.DISCONNECTED -> {
                macInfoText.visibility = View.VISIBLE
                macInfoText.text = if (state.isPaired) {
                    "Paired with $macDisplay · Tap Start Sync to connect"
                } else {
                    "Pair with your Mac to begin"
                }
            }
        }

        val showTailscaleNotice = state.connectionState == ConnectionState.NOT_PAIRED ||
            state.connectionState == ConnectionState.DISCONNECTED
        tailscaleNoticeText.visibility = if (showTailscaleNotice) View.VISIBLE else View.GONE

        // Auto-collapse Connection Details on entering CONNECTED unless user manually toggled it;
        // auto-expand when NOT_PAIRED.
        if (state.connectionState != lastConnectionState) {
            if (state.connectionState == ConnectionState.CONNECTED && !userToggledDetails) {
                setDetailsExpanded(expanded = false, animate = true)
            } else if (state.connectionState == ConnectionState.NOT_PAIRED) {
                userToggledDetails = false
                setDetailsExpanded(expanded = true, animate = true)
            }
            lastConnectionState = state.connectionState
        }

        if (state.serviceRunning) {
            startStopButton.text = getString(R.string.stop_service)
            startStopButton.backgroundTintList = ColorStateList.valueOf(
                ContextCompat.getColor(this, R.color.button_subtle)
            )
            startStopButton.strokeColor = ColorStateList.valueOf(
                ContextCompat.getColor(this, R.color.divider)
            )
            startStopButton.strokeWidth = dpToPx(1f)
            startStopButton.setTextColor(ContextCompat.getColor(this, R.color.status_disconnected))
        } else {
            startStopButton.text = getString(R.string.start_service)
            startStopButton.backgroundTintList = ColorStateList.valueOf(
                ContextCompat.getColor(this, R.color.accent_blue)
            )
            startStopButton.strokeWidth = 0
            startStopButton.setTextColor(ContextCompat.getColor(this, R.color.white))
        }

        pauseResumeButton.isEnabled = state.isPaired
        pauseResumeButton.alpha = if (state.isPaired) 1f else 0.4f
        pauseResumeButton.text = if (state.paused) {
            getString(R.string.resume_sync)
        } else {
            getString(R.string.pause_sync)
        }

        sendClipButton.isEnabled = state.isPaired
        sendClipButton.alpha = if (state.isPaired) 1f else 0.4f

        val active = state.activeTransfer
        val shouldShowTransfer = active != null
        val currentlyVisible = activeTransferContainer.visibility == View.VISIBLE
        if (shouldShowTransfer != currentlyVisible) {
            TransitionManager.beginDelayedTransition(rootContainer)
            activeTransferContainer.visibility = if (shouldShowTransfer) View.VISIBLE else View.GONE
        }

        if (active != null) {
            val prefix = if (active.direction == TransferDirection.UPLOAD) "Sending" else "Receiving"
            transferTitleText.text = "$prefix ${active.filename}"
            val pct = active.percent
            transferProgressBar.isIndeterminate = active.totalBytes <= 0
            transferProgressBar.progress = pct
            val currentMb = active.bytesTransferred / (1024.0 * 1024.0)
            val totalMb = active.totalBytes / (1024.0 * 1024.0)
            transferStatsText.text = if (active.totalBytes > 0) {
                String.format("%.2f / %.2f MB (%d%%)", currentMb, totalMb, pct)
            } else {
                String.format("%.2f MB", currentMb)
            }
        }

        val outcome = state.lastOutcome
        lastOutcomeText.text = outcome?.message ?: "Ready"
    }

    private fun updateAutoCopyRow() {
        if (!BuildConfig.HAS_AUTO_COPY) {
            autoCopyRow.visibility = View.GONE
            autoCopyDivider.visibility = View.GONE
            return
        }
        autoCopyRow.visibility = View.VISIBLE
        autoCopyDivider.visibility = View.VISIBLE
        val enabled = ClipboardAccessibilityService.isEnabledInSettings(this)
        if (enabled) {
            autoCopyStatusText.text = getString(R.string.auto_copy_active)
            autoCopyActionText.text = getString(R.string.auto_copy_configured)
            autoCopyActionText.setTextColor(ContextCompat.getColor(this, R.color.status_connected))
        } else {
            autoCopyStatusText.text = getString(R.string.auto_copy_off)
            autoCopyActionText.text = getString(R.string.auto_copy_enable)
            autoCopyActionText.setTextColor(ContextCompat.getColor(this, R.color.accent_blue))
        }
    }

    private fun setDetailsExpanded(expanded: Boolean, animate: Boolean) {
        detailsExpanded = expanded
        if (animate) {
            TransitionManager.beginDelayedTransition(rootContainer)
            connectionDetailsChevron.animate()
                .rotation(if (expanded) 90f else 0f)
                .setDuration(180L)
                .start()
        } else {
            connectionDetailsChevron.rotation = if (expanded) 90f else 0f
        }
        connectionDetailsContainer.visibility = if (expanded) View.VISIBLE else View.GONE
    }

    private fun updateStatusDotPulse(pulsing: Boolean) {
        if (pulsing) {
            if (pulseAnimator?.isRunning == true) return
            pulseAnimator = ObjectAnimator.ofFloat(statusDot, View.ALPHA, 1f, 0.3f).apply {
                duration = 700L
                repeatMode = ValueAnimator.REVERSE
                repeatCount = ValueAnimator.INFINITE
                start()
            }
        } else {
            pulseAnimator?.cancel()
            pulseAnimator = null
            statusDot.alpha = 1f
        }
    }

    private fun showDebugLogsSheet() {
        val dialog = BottomSheetDialog(this)
        val sheetView = layoutInflater.inflate(R.layout.layout_debug_logs_sheet, null)
        dialog.setContentView(sheetView)

        val logTextView = sheetView.findViewById<TextView>(R.id.debugLogText)
        val scrollView = sheetView.findViewById<ScrollView>(R.id.logsScrollView)
        val copyBtn = sheetView.findViewById<MaterialButton>(R.id.copyLogsButton)
        val clearBtn = sheetView.findViewById<MaterialButton>(R.id.clearLogsButton)
        val closeBtn = sheetView.findViewById<MaterialButton>(R.id.closeLogsButton)

        val collectorJob = lifecycleScope.launch {
            DebugEventLog.entries.collectLatest { entries ->
                val formatted = DebugEventLog.formatAll(entries)
                logTextView.text = formatted.ifEmpty { getString(R.string.no_logs_yet) }
                scrollView.post { scrollView.fullScroll(View.FOCUS_DOWN) }
            }
        }

        copyBtn.setOnClickListener {
            val formatted = DebugEventLog.formatAll()
            if (formatted.isNotEmpty()) {
                TransferTracker.recordInboundText(formatted)
                val clipboard = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
                clipboard.setPrimaryClip(ClipData.newPlainText("TailClip13 Logs", formatted))
                Toast.makeText(this, getString(R.string.logs_copied_toast), Toast.LENGTH_SHORT).show()
            }
        }

        clearBtn.setOnClickListener {
            DebugEventLog.clear()
        }

        closeBtn.setOnClickListener {
            dialog.dismiss()
        }

        dialog.setOnDismissListener {
            collectorJob.cancel()
        }
        dialog.show()
    }

    private fun launchOnboarding(startStep: Int) {
        val onboardingIntent = Intent(this, OnboardingActivity::class.java).apply {
            putExtra(OnboardingActivity.EXTRA_START_STEP, startStep)
        }
        startActivity(onboardingIntent)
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
                            err.message ?: "Invalid TailClip13 QR code",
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

    private fun isPairingDeepLink(intent: Intent?): Boolean {
        val uri = intent?.data ?: return false
        return uri.scheme == "tailclip13" && uri.host == "pair"
    }

    private fun handleDeepLinkIntent(intent: Intent?) {
        val uri = intent?.data ?: return
        if (uri.scheme == "tailclip13" && uri.host == "pair") {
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
        hostInput.setText(payload.host)
        portInput.setText(payload.port.toString())
        tokenInput.setText(payload.token)
        macNameInput.setText(payload.macName)

        DebugEventLog.log("PAIR", "Paired with ${payload.macName} (${payload.host}:${payload.port})")

        lifecycleScope.launch {
            config.savePairing(payload)
            startSyncService()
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

    private fun requestNotificationPermissionIfNeeded() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            val granted = ContextCompat.checkSelfPermission(
                this,
                Manifest.permission.POST_NOTIFICATIONS
            ) == PackageManager.PERMISSION_GRANTED
            if (!granted) {
                notificationPermissionLauncher.launch(Manifest.permission.POST_NOTIFICATIONS)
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
        private const val STATE_STARTUP_CHECKED = "state_startup_checked"
    }
}
