package com.mugunth13labs.tailclip13

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.os.Bundle
import android.view.View
import android.widget.EditText
import android.widget.ProgressBar
import android.widget.TextView
import android.widget.Toast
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

class MainActivity : AppCompatActivity() {

    private lateinit var config: TailClipConfig

    private lateinit var statusBadgeText: TextView
    private lateinit var macInfoText: TextView
    private lateinit var startStopButton: MaterialButton
    private lateinit var pauseResumeButton: MaterialButton

    private lateinit var transferTitleText: TextView
    private lateinit var transferProgressBar: ProgressBar
    private lateinit var transferStatsText: TextView
    private lateinit var cancelTransferButton: MaterialButton
    private lateinit var lastOutcomeText: TextView

    private lateinit var scanQrButton: MaterialButton
    private lateinit var hostInput: EditText
    private lateinit var portInput: EditText
    private lateinit var tokenInput: EditText
    private lateinit var macNameInput: EditText
    private lateinit var saveManualButton: MaterialButton

    private var fieldsPopulated = false

    private val notificationPermissionLauncher = registerForActivityResult(
        ActivityResultContracts.RequestPermission()
    ) { /* Permission result handled gracefully by MediaSaver/SyncService */ }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        setContentView(R.layout.activity_main)

        config = TailClipConfig(this)
        bindViews()
        setupListeners()
        observeState()
        requestNotificationPermissionIfNeeded()
        handleDeepLinkIntent(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        handleDeepLinkIntent(intent)
    }

    private fun bindViews() {
        statusBadgeText = findViewById(R.id.statusBadgeText)
        macInfoText = findViewById(R.id.macInfoText)
        startStopButton = findViewById(R.id.startStopButton)
        pauseResumeButton = findViewById(R.id.pauseResumeButton)

        transferTitleText = findViewById(R.id.transferTitleText)
        transferProgressBar = findViewById(R.id.transferProgressBar)
        transferStatsText = findViewById(R.id.transferStatsText)
        cancelTransferButton = findViewById(R.id.cancelTransferButton)
        lastOutcomeText = findViewById(R.id.lastOutcomeText)

        scanQrButton = findViewById(R.id.scanQrButton)
        hostInput = findViewById(R.id.hostInput)
        portInput = findViewById(R.id.portInput)
        tokenInput = findViewById(R.id.tokenInput)
        macNameInput = findViewById(R.id.macNameInput)
        saveManualButton = findViewById(R.id.saveManualButton)
    }

    private fun setupListeners() {
        startStopButton.setOnClickListener {
            val state = TransferTracker.state.value
            if (state.serviceRunning) {
                stopSyncService()
            } else {
                if (!state.isPaired) {
                    Toast.makeText(this, getString(R.string.pair_first_toast), Toast.LENGTH_SHORT).show()
                } else {
                    startSyncService()
                }
            }
        }

        pauseResumeButton.setOnClickListener {
            lifecycleScope.launch {
                val current = config.current()
                config.setPaused(!current.paused)
            }
        }

        cancelTransferButton.setOnClickListener {
            TransferTracker.cancelActive()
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
        val (statusText, statusColorRes) = when (state.connectionState) {
            ConnectionState.NOT_PAIRED -> getString(R.string.status_not_paired) to R.color.status_disconnected
            ConnectionState.DISCONNECTED -> getString(R.string.status_disconnected) to R.color.status_disconnected
            ConnectionState.CONNECTING -> getString(R.string.status_connecting) to R.color.status_paused
            ConnectionState.CONNECTED -> getString(R.string.status_connected) to R.color.status_connected
            ConnectionState.PAUSED -> getString(R.string.status_paused) to R.color.status_paused
        }
        statusBadgeText.text = statusText
        statusBadgeText.setTextColor(ContextCompat.getColor(this, statusColorRes))

        macInfoText.text = if (state.isPaired) {
            val label = state.macName.ifBlank { state.host }
            "$label (${state.host}:${state.port})"
        } else {
            "Scan your Mac's TailClip13 QR code or enter pairing details below"
        }

        startStopButton.text = if (state.serviceRunning) {
            getString(R.string.stop_service)
        } else {
            getString(R.string.start_service)
        }
        pauseResumeButton.isEnabled = state.isPaired
        pauseResumeButton.text = if (state.paused) {
            getString(R.string.resume_sync)
        } else {
            getString(R.string.pause_sync)
        }

        val active = state.activeTransfer
        if (active != null) {
            val prefix = if (active.direction == TransferDirection.UPLOAD) "Sending" else "Receiving"
            transferTitleText.text = "$prefix ${active.filename}"
            transferProgressBar.visibility = View.VISIBLE
            transferStatsText.visibility = View.VISIBLE
            cancelTransferButton.visibility = View.VISIBLE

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
        } else {
            transferTitleText.text = getString(R.string.no_active_transfer)
            transferProgressBar.visibility = View.GONE
            transferStatsText.visibility = View.GONE
            cancelTransferButton.visibility = View.GONE
        }

        val outcome = state.lastOutcome
        lastOutcomeText.text = outcome?.message ?: "Ready"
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
        hostInput.setText(payload.host)
        portInput.setText(payload.port.toString())
        tokenInput.setText(payload.token)
        macNameInput.setText(payload.macName)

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
}
