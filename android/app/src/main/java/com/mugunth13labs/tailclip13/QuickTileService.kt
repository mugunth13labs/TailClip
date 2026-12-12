package com.mugunth13labs.tailclip13

import android.os.Build
import android.service.quicksettings.Tile
import android.service.quicksettings.TileService
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch

class QuickTileService : TileService() {

    private val tileScope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)

    override fun onStartListening() {
        super.onStartListening()
        tileScope.launch {
            val snapshot = TailClipConfig(this@QuickTileService).current()
            applyTileState(snapshot)
        }
    }

    override fun onClick() {
        super.onClick()
        tileScope.launch {
            val config = TailClipConfig(this@QuickTileService)
            val current = config.current()
            if (!current.isPaired) {
                applyTileState(current)
                return@launch
            }
            val nextPaused = !current.paused
            config.setPaused(nextPaused)
            applyTileState(current.copy(paused = nextPaused))
        }
    }

    override fun onDestroy() {
        tileScope.cancel()
        super.onDestroy()
    }

    private fun applyTileState(snapshot: ConfigSnapshot) {
        val tile = qsTile ?: return
        when {
            !snapshot.isPaired -> {
                tile.state = Tile.STATE_UNAVAILABLE
                tile.label = getString(R.string.app_name)
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    tile.subtitle = getString(R.string.status_not_paired)
                }
            }

            snapshot.paused -> {
                tile.state = Tile.STATE_INACTIVE
                tile.label = getString(R.string.pause_sync)
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    tile.subtitle = snapshot.macName.ifBlank { snapshot.host }
                }
            }

            else -> {
                tile.state = Tile.STATE_ACTIVE
                tile.label = getString(R.string.app_name)
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    tile.subtitle = snapshot.macName.ifBlank { snapshot.host }
                }
            }
        }
        tile.updateTile()
    }
}
