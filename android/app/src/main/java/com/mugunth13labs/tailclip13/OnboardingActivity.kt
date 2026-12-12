package com.mugunth13labs.tailclip13

import android.Manifest
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.res.ColorStateList
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.PowerManager
import android.provider.Settings
import android.transition.TransitionManager
import android.view.View
import android.view.ViewGroup
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.ProgressBar
import android.widget.TextView
import android.widget.Toast
import androidx.activity.OnBackPressedCallback
import androidx.activity.result.contract.ActivityResultContracts
import androidx.appcompat.app.AppCompatActivity
import androidx.core.content.ContextCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.lifecycleScope
import androidx.lifecycle.repeatOnLifecycle
import com.google.android.material.button.MaterialButton
import com.google.mlkit.vision.barcode.common.Barcode
import com.google.mlkit.vision.codescanner.GmsBarcodeScannerOptions
import com.google.mlkit.vision.codescanner.GmsBarcodeScanning
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.launch

class OnboardingActivity : AppCompatActivity() {

    private lateinit var config: TailClipConfig

    private lateinit var onboardingRoot: ViewGroup
    private lateinit var onboardingStepLabel: TextView
    private lateinit var onboardingProgressBar: ProgressBar

    // Step 1
    private lateinit var step1Container: LinearLayout
    private lateinit var vpnStatusDot: View
    private lateinit var vpnStatusBadgeText: TextView
    private lateinit var vpnStatusHintText: TextView
    private lateinit var openTailscaleButton: MaterialButton
    private lateinit var refreshVpnButton: MaterialButton
    private lateinit var step1ContinueButton: MaterialButton

    // Step 2
    private lateinit var step2Container: LinearLayout
    private lateinit var step2PairDot: View
    private lateinit var step2PairStatusText: TextView
    private lateinit var step2ScanQrButton: MaterialButton
    private lateinit var step2ManualToggleButton: MaterialButton
    private lateinit var step2ManualContainer: LinearLayout
    private lateinit var step2HostInput: EditText
    private lateinit var step2PortInput: EditText
    private lateinit var step2TokenInput: EditText
    private lateinit var step2MacNameInput: EditText
    private lateinit var step2SaveManualButton: MaterialButton
    private lateinit var step2BackButton: MaterialButton
    private lateinit var step2ContinueButton: MaterialButton

    // Step 3
    private lateinit var step3Container: LinearLayout
    private lateinit var step3NotifBadge: TextView
    private lateinit var step3NotifButton: MaterialButton
    private lateinit var step3BatteryBadge: TextView
    private lateinit var step3BatteryButton: MaterialButton
    private lateinit var step3AutoCopyCard: LinearLayout
    private lateinit var step3AutoCopyBadge: TextView
    private lateinit var step3AppInfoButton: MaterialButton
    private lateinit var step3AccessibilityButton: MaterialButton
    private lateinit var step3FinishButton: MaterialButton
    private lateinit var step3BackButton: MaterialButton
    private lateinit var step3SkipButton: MaterialButton

    private var currentStep = 1
    private var manualExpanded = false
    private var fieldsPopulated = false
    private var notificationRequestedOnce = false

    private val notificationPermissionLauncher = registerForActivityResult(
        ActivityResultContracts.RequestPermission()
    ) { granted ->
        refreshStep3Checklist()
        if (!granted && Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            !shouldShowRequestPermissionRationale(Manifest.permission.POST_NOTIFICATIONS)
        ) {
            openAppNotificationSettings()
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        setContentView(R.layout.activity_onboarding)

        config = TailClipConfig(this)
        bindViews()
        setupListeners()
        observeConfig()

        val initialStep = clampStep(intent.getIntExtra(EXTRA_START_STEP, 1))
        showStep(initialStep, animate = false)
        refreshVpnStatus()
        refreshStep3Checklist()

        onBackPressedDispatcher.addCallback(this, object : OnBackPressedCallback(true) {
            override fun handleOnBackPressed() {
                if (currentStep > 1) {
                    showStep(currentStep - 1, animate = true)
                } else {
                    finish()
                }
            }
        })
    }

    override fun onResume() {
        super.onResume()
        refreshVpnStatus()
        refreshStep3Checklist()
    }

    private fun bindViews() {
        onboardingRoot = findViewById(R.id.onboardingRoot)
        onboardingStepLabel = findViewById(R.id.onboardingStepLabel)
        onboardingProgressBar = findViewById(R.id.onboardingProgressBar)

        step1Container = findViewById(R.id.step1Container)
        vpnStatusDot = findViewById(R.id.vpnStatusDot)
        vpnStatusBadgeText = findViewById(R.id.vpnStatusBadgeText)
        vpnStatusHintText = findViewById(R.id.vpnStatusHintText)
        openTailscaleButton = findViewById(R.id.openTailscaleButton)
        refreshVpnButton = findViewById(R.id.refreshVpnButton)
        step1ContinueButton = findViewById(R.id.step1ContinueButton)

        step2Container = findViewById(R.id.step2Container)
        step2PairDot = findViewById(R.id.step2PairDot)
        step2PairStatusText = findViewById(R.id.step2PairStatusText)
        step2ScanQrButton = findViewById(R.id.step2ScanQrButton)
        step2ManualToggleButton = findViewById(R.id.step2ManualToggleButton)
        step2ManualContainer = findViewById(R.id.step2ManualContainer)
        step2HostInput = findViewById(R.id.step2HostInput)
        step2PortInput = findViewById(R.id.step2PortInput)
        step2TokenInput = findViewById(R.id.step2TokenInput)
        step2MacNameInput = findViewById(R.id.step2MacNameInput)
        step2SaveManualButton = findViewById(R.id.step2SaveManualButton)
        step2BackButton = findViewById(R.id.step2BackButton)
        step2ContinueButton = findViewById(R.id.step2ContinueButton)

        step3Container = findViewById(R.id.step3Container)
        step3NotifBadge = findViewById(R.id.step3NotifBadge)
        step3NotifButton = findViewById(R.id.step3NotifButton)
        step3BatteryBadge = findViewById(R.id.step3BatteryBadge)
        step3BatteryButton = findViewById(R.id.step3BatteryButton)
        step3AutoCopyCard = findViewById(R.id.step3AutoCopyCard)
        step3AutoCopyBadge = findViewById(R.id.step3AutoCopyBadge)
        step3AppInfoButton = findViewById(R.id.step3AppInfoButton)
        step3AccessibilityButton = findViewById(R.id.step3AccessibilityButton)
        step3FinishButton = findViewById(R.id.step3FinishButton)
        step3BackButton = findViewById(R.id.step3BackButton)
        step3SkipButton = findViewById(R.id.step3SkipButton)
    }

    private fun setupListeners() {
        openTailscaleButton.setOnClickListener {
            openTailscaleApp()
        }

        refreshVpnButton.setOnClickListener {
            refreshVpnStatus()
        }

        step1ContinueButton.setOnClickListener {
            showStep(2, animate = true)
        }

        step2ScanQrButton.setOnClickListener {
            launchQrScanner()
        }

        step2ManualToggleButton.setOnClickListener {
            manualExpanded = !manualExpanded
            TransitionManager.beginDelayedTransition(onboardingRoot)
            step2ManualContainer.visibility = if (manualExpanded) View.VISIBLE else View.GONE
            step2ManualToggleButton.text = getString(
                if (manualExpanded) R.string.onboarding_hide_manual else R.string.onboarding_enter_manually
            )
        }

        step2SaveManualButton.setOnClickListener {
            val result = TailClipConfig.validateManualPairing(
                host = step2HostInput.text.toString(),
                portText = step2PortInput.text.toString(),
                token = step2TokenInput.text.toString(),
                macName = step2MacNameInput.text.toString()
            )
            result.onSuccess { payload ->
                applyPairing(payload)
            }.onFailure { err ->
                Toast.makeText(this, err.message ?: "Invalid pairing settings", Toast.LENGTH_LONG).show()
            }
        }

        step2BackButton.setOnClickListener {
            showStep(1, animate = true)
        }

        step2ContinueButton.setOnClickListener {
            showStep(3, animate = true)
        }

        step3NotifButton.setOnClickListener {
            requestNotificationPermission()
        }

        step3BatteryButton.setOnClickListener {
            requestUnrestrictedBattery()
        }

        step3AppInfoButton.setOnClickListener {
            openAppInfoSettings()
        }

        step3AccessibilityButton.setOnClickListener {
            openAccessibilitySettings()
        }

        step3BackButton.setOnClickListener {
            showStep(2, animate = true)
        }

        step3FinishButton.setOnClickListener {
            completeOnboarding()
        }

        step3SkipButton.setOnClickListener {
            completeOnboarding()
        }
    }

    private fun observeConfig() {
        lifecycleScope.launch {
            repeatOnLifecycle(Lifecycle.State.STARTED) {
                config.configFlow.collectLatest { snapshot ->
                    if (!fieldsPopulated && snapshot.isPaired) {
                        fieldsPopulated = true
                        step2HostInput.setText(snapshot.host)
                        step2PortInput.setText(snapshot.port.toString())
                        step2TokenInput.setText(snapshot.token)
                        step2MacNameInput.setText(snapshot.macName)
                    }
                    renderStep2PairStatus(snapshot)
                }
            }
        }
    }

    private fun showStep(step: Int, animate: Boolean) {
        val target = clampStep(step)
        currentStep = target

        if (animate) {
            TransitionManager.beginDelayedTransition(onboardingRoot)
        }

        onboardingStepLabel.text = getString(R.string.onboarding_step_format, target)
        onboardingProgressBar.progress = progressPercentForStep(target)

        step1Container.visibility = if (target == 1) View.VISIBLE else View.GONE
        step2Container.visibility = if (target == 2) View.VISIBLE else View.GONE
        step3Container.visibility = if (target == 3) View.VISIBLE else View.GONE

        if (target == 1) {
            refreshVpnStatus()
        } else if (target == 3) {
            refreshStep3Checklist()
        }
    }

    private fun refreshVpnStatus() {
        val active = isVpnTransportActive(this)
        val dotColor = ContextCompat.getColor(
            this,
            if (active) R.color.status_connected else R.color.status_paused
        )
        vpnStatusDot.backgroundTintList = ColorStateList.valueOf(dotColor)
        vpnStatusBadgeText.text = getString(
            if (active) R.string.onboarding_vpn_active else R.string.onboarding_vpn_not_detected
        )
        vpnStatusHintText.text = getString(
            if (active) R.string.onboarding_vpn_hint_active else R.string.onboarding_vpn_hint_missing
        )
    }

    private fun renderStep2PairStatus(snapshot: ConfigSnapshot) {
        if (snapshot.isPaired) {
            val macLabel = snapshot.macName.ifBlank { snapshot.host }
            step2PairDot.backgroundTintList = ColorStateList.valueOf(
                ContextCompat.getColor(this, R.color.status_connected)
            )
            step2PairStatusText.text = getString(R.string.onboarding_paired_format, macLabel)
            step2ContinueButton.alpha = 1f
        } else {
            step2PairDot.backgroundTintList = ColorStateList.valueOf(
                ContextCompat.getColor(this, R.color.status_disconnected)
            )
            step2PairStatusText.text = getString(R.string.onboarding_not_paired_yet)
            step2ContinueButton.alpha = 0.65f
        }
    }

    private fun refreshStep3Checklist() {
        val notifGranted = isNotificationPermissionGranted()
        step3NotifBadge.text = getString(
            if (notifGranted) R.string.onboarding_notif_enabled else R.string.onboarding_notif_needed
        )
        step3NotifBadge.setTextColor(
            ContextCompat.getColor(
                this,
                if (notifGranted) R.color.status_connected else R.color.status_paused
            )
        )
        step3NotifButton.isEnabled = !notifGranted
        step3NotifButton.alpha = if (notifGranted) 0.5f else 1f

        val batteryUnrestricted = isIgnoringBatteryOptimizations()
        step3BatteryBadge.text = getString(
            if (batteryUnrestricted) R.string.onboarding_battery_enabled else R.string.onboarding_battery_needed
        )
        step3BatteryBadge.setTextColor(
            ContextCompat.getColor(
                this,
                if (batteryUnrestricted) R.color.status_connected else R.color.status_paused
            )
        )
        step3BatteryButton.isEnabled = !batteryUnrestricted
        step3BatteryButton.alpha = if (batteryUnrestricted) 0.5f else 1f

        if (BuildConfig.HAS_AUTO_COPY) {
            step3AutoCopyCard.visibility = View.VISIBLE
            val autoCopyEnabled = ClipboardAccessibilityService.isEnabledInSettings(this)
            step3AutoCopyBadge.text = getString(
                if (autoCopyEnabled) R.string.onboarding_autocopy_enabled else R.string.onboarding_autocopy_needed
            )
            step3AutoCopyBadge.setTextColor(
                ContextCompat.getColor(
                    this,
                    if (autoCopyEnabled) R.color.status_connected else R.color.status_paused
                )
            )
        } else {
            step3AutoCopyCard.visibility = View.GONE
        }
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

    private fun applyPairing(payload: PairingPayload) {
        fieldsPopulated = true
        step2HostInput.setText(payload.host)
        step2PortInput.setText(payload.port.toString())
        step2TokenInput.setText(payload.token)
        step2MacNameInput.setText(payload.macName)

        DebugEventLog.log("PAIR", "Paired with ${payload.macName} (${payload.host}:${payload.port})")

        lifecycleScope.launch {
            config.savePairing(payload)
            val serviceIntent = Intent(this@OnboardingActivity, SyncService::class.java).apply {
                action = SyncService.ACTION_START
            }
            ContextCompat.startForegroundService(this@OnboardingActivity, serviceIntent)
            Toast.makeText(
                this@OnboardingActivity,
                "Paired with ${payload.macName}",
                Toast.LENGTH_SHORT
            ).show()
            showStep(3, animate = true)
        }
    }

    private fun isNotificationPermissionGranted(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return true
        return ContextCompat.checkSelfPermission(
            this,
            Manifest.permission.POST_NOTIFICATIONS
        ) == PackageManager.PERMISSION_GRANTED
    }

    private fun requestNotificationPermission() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) {
            refreshStep3Checklist()
            return
        }
        if (isNotificationPermissionGranted()) {
            refreshStep3Checklist()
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
            refreshStep3Checklist()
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
                    "Open Android Settings > Apps > TailClip13",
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
                "Open Android Settings > Accessibility > TailClip13 Auto-Copy",
                Toast.LENGTH_LONG
            ).show()
        }
    }

    private fun completeOnboarding() {
        lifecycleScope.launch {
            config.setOnboardingCompleted(true)
            finish()
        }
    }

    companion object {
        const val EXTRA_START_STEP = "extra_start_step"
        private const val TAILSCALE_PACKAGE = "com.tailscale.ipn"

        fun clampStep(step: Int): Int = step.coerceIn(1, 3)

        fun progressPercentForStep(step: Int): Int = when (clampStep(step)) {
            1 -> 33
            2 -> 66
            else -> 100
        }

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
