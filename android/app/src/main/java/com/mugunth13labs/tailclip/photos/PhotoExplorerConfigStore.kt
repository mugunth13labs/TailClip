package com.mugunth13labs.tailclip.photos

import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import androidx.core.content.ContextCompat
import androidx.datastore.preferences.core.booleanPreferencesKey
import androidx.datastore.preferences.core.edit
import androidx.datastore.preferences.preferencesDataStore
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.map

val Context.photoExplorerDataStore by preferencesDataStore(name = "tailclip_photo_explorer")

enum class MediaAccessState {
    NONE,
    PARTIAL,
    FULL
}

data class PhotoServerInfo(
    val host: String,
    val port: Int,
    val accessMode: String
)

interface PhotoConfigResolver {
    fun resolveMediaAccessState(): MediaAccessState
}

open class PhotoExplorerConfigStore(private val context: Context) : PhotoConfigResolver {
    private val ENABLED_KEY = booleanPreferencesKey("photo_explorer_enabled")

    val enabledFlow: Flow<Boolean> = context.photoExplorerDataStore.data
        .map { prefs -> prefs[ENABLED_KEY] ?: false }

    suspend fun isEnabled(): Boolean = enabledFlow.first()

    suspend fun setEnabled(enabled: Boolean) {
        context.photoExplorerDataStore.edit { prefs ->
            prefs[ENABLED_KEY] = enabled
        }
    }

    override fun resolveMediaAccessState(): MediaAccessState {
        val appContext = context.applicationContext
        return if (Build.VERSION.SDK_INT >= 34) {
            val hasImages = ContextCompat.checkSelfPermission(appContext, android.Manifest.permission.READ_MEDIA_IMAGES) == PackageManager.PERMISSION_GRANTED
            val hasVideo = ContextCompat.checkSelfPermission(appContext, android.Manifest.permission.READ_MEDIA_VIDEO) == PackageManager.PERMISSION_GRANTED
            val hasVisual = ContextCompat.checkSelfPermission(appContext, "android.permission.READ_MEDIA_VISUAL_USER_SELECTED") == PackageManager.PERMISSION_GRANTED
            if (hasImages || hasVideo) {
                MediaAccessState.FULL
            } else if (hasVisual) {
                MediaAccessState.PARTIAL
            } else {
                MediaAccessState.NONE
            }
        } else if (Build.VERSION.SDK_INT == 33) {
            val hasImages = ContextCompat.checkSelfPermission(appContext, android.Manifest.permission.READ_MEDIA_IMAGES) == PackageManager.PERMISSION_GRANTED
            val hasVideo = ContextCompat.checkSelfPermission(appContext, android.Manifest.permission.READ_MEDIA_VIDEO) == PackageManager.PERMISSION_GRANTED
            if (hasImages || hasVideo) MediaAccessState.FULL else MediaAccessState.NONE
        } else {
            val hasStorage = ContextCompat.checkSelfPermission(appContext, android.Manifest.permission.READ_EXTERNAL_STORAGE) == PackageManager.PERMISSION_GRANTED
            if (hasStorage) MediaAccessState.FULL else MediaAccessState.NONE
        }
    }
}
