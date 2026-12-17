package com.mugunth13labs.tailclip.fs

import android.content.Context
import androidx.datastore.core.DataStore
import androidx.datastore.preferences.core.Preferences
import androidx.datastore.preferences.core.edit
import androidx.datastore.preferences.core.stringPreferencesKey
import androidx.datastore.preferences.preferencesDataStore
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.map
import org.json.JSONArray
import org.json.JSONObject
import java.util.UUID

private val Context.shareConfigDataStore: DataStore<Preferences> by preferencesDataStore(
    name = "tailclip_fs_shares"
)

enum class ShareMode(val wireValue: String) {
    RO("ro"),
    RW("rw");

    companion object {
        fun fromWireValue(value: String?): ShareMode? = when (value?.lowercase()) {
            "ro" -> RO
            "rw" -> RW
            else -> null
        }
    }
}

data class ShareEntry(
    val id: String,
    val name: String,
    val treeUri: String,
    val mode: ShareMode,
    val isPreset: Boolean,
    val enabled: Boolean = true
) {
    val isActive: Boolean
        get() = enabled && treeUri.isNotBlank()
}

data class FsServerInfo(
    val host: String,
    val port: Int,
    val shares: List<ShareEntry>
)

data class PresetShareSpec(
    val id: String,
    val name: String,
    val defaultMode: ShareMode,
    val initialSubpath: String
)

class ShareConfigStore(private val context: Context) {

    private val dataStore: DataStore<Preferences>
        get() = context.applicationContext.shareConfigDataStore

    val sharesFlow: Flow<List<ShareEntry>> = dataStore.data.map { prefs ->
        deserializeSharesWithDefaults(prefs[KEY_SHARES_JSON].orEmpty())
    }

    val enabledSharesFlow: Flow<List<ShareEntry>> = sharesFlow.map { list ->
        list.filter { it.isActive }
    }

    suspend fun currentShares(): List<ShareEntry> = sharesFlow.first()

    suspend fun enabledShares(): List<ShareEntry> = enabledSharesFlow.first()

    suspend fun upsertShare(entry: ShareEntry) {
        dataStore.edit { prefs ->
            val current = deserializeSharesWithDefaults(prefs[KEY_SHARES_JSON].orEmpty()).toMutableList()
            val idx = current.indexOfFirst { it.id == entry.id }
            val safe = entry.withSafeMode()
            if (idx >= 0) {
                current[idx] = safe
            } else {
                current.add(safe)
            }
            prefs[KEY_SHARES_JSON] = serializeShares(current)
        }
    }

    suspend fun setShareEnabled(id: String, enabled: Boolean) {
        dataStore.edit { prefs ->
            val current = deserializeSharesWithDefaults(prefs[KEY_SHARES_JSON].orEmpty()).toMutableList()
            val idx = current.indexOfFirst { it.id == id }
            if (idx >= 0) {
                current[idx] = current[idx].copy(enabled = enabled)
                prefs[KEY_SHARES_JSON] = serializeShares(current)
            }
        }
    }

    suspend fun setShareMode(id: String, mode: ShareMode, enabled: Boolean = true) {
        dataStore.edit { prefs ->
            val current = deserializeSharesWithDefaults(prefs[KEY_SHARES_JSON].orEmpty()).toMutableList()
            val idx = current.indexOfFirst { it.id == id }
            if (idx >= 0) {
                current[idx] = current[idx].copy(mode = coerceMode(id, mode), enabled = enabled)
                prefs[KEY_SHARES_JSON] = serializeShares(current)
            }
        }
    }

    suspend fun removeShare(id: String) {
        dataStore.edit { prefs ->
            if (id == TAILCLIP_ID) return@edit // built-in share cannot be removed
            val current = deserializeSharesWithDefaults(prefs[KEY_SHARES_JSON].orEmpty())
                .filterNot { it.id == id }
            prefs[KEY_SHARES_JSON] = serializeShares(current)
        }
    }

    companion object {
        private val KEY_SHARES_JSON = stringPreferencesKey("shares_json")
        val SHARE_ID_REGEX = Regex("^[a-z0-9_-]+$")

        /** The only share that may ever be read-write. */
        const val TAILCLIP_ID = "tailclip"

        val PRESET_TAILCLIP = PresetShareSpec(
            id = TAILCLIP_ID,
            name = "TailClip",
            defaultMode = ShareMode.RW,
            initialSubpath = "Download/TailClip"
        )
        val PRESET_DCIM = PresetShareSpec(
            id = "dcim",
            name = "DCIM",
            defaultMode = ShareMode.RO,
            initialSubpath = "DCIM"
        )
        val PRESET_DOCUMENTS = PresetShareSpec(
            id = "documents",
            name = "Documents",
            defaultMode = ShareMode.RO,
            initialSubpath = "Documents"
        )

        val PRESETS: List<PresetShareSpec> = listOf(
            PRESET_TAILCLIP,
            PRESET_DCIM,
            PRESET_DOCUMENTS
        )

        /** RW is permitted only for the built-in `tailclip` share; everything else is forced to RO. */
        fun coerceMode(id: String, mode: ShareMode): ShareMode =
            if (id == TAILCLIP_ID) mode else ShareMode.RO

        private fun ShareEntry.withSafeMode(): ShareEntry {
            val safe = coerceMode(id, mode)
            return if (safe == mode) this else copy(mode = safe)
        }

        /** Default built-in entry: ON, RW, no folder granted yet (inactive until granted). */
        fun defaultTailclipEntry(): ShareEntry = ShareEntry(
            id = TAILCLIP_ID,
            name = PRESET_TAILCLIP.name,
            treeUri = "",
            mode = ShareMode.RW,
            isPreset = true,
            enabled = true
        )

        /** Deserializes and guarantees the built-in tailclip entry is present (first). */
        fun deserializeSharesWithDefaults(rawJson: String): List<ShareEntry> {
            val loaded = deserializeShares(rawJson)
            return if (loaded.any { it.id == TAILCLIP_ID }) loaded
            else listOf(defaultTailclipEntry()) + loaded
        }

        fun generateCustomShareId(): String {
            val shortId = UUID.randomUUID().toString().replace("-", "").take(8).lowercase()
            return "custom_$shortId"
        }

        fun serializeShares(shares: List<ShareEntry>): String {
            val arr = JSONArray()
            for (share in shares) {
                if (!SHARE_ID_REGEX.matches(share.id)) continue
                arr.put(
                    JSONObject()
                        .put("id", share.id)
                        .put("name", share.name)
                        .put("tree_uri", share.treeUri)
                        .put("mode", coerceMode(share.id, share.mode).wireValue)
                        .put("is_preset", share.isPreset)
                        .put("enabled", share.enabled)
                )
            }
            return arr.toString()
        }

        fun deserializeShares(rawJson: String): List<ShareEntry> {
            if (rawJson.isBlank()) return emptyList()
            return try {
                val arr = JSONArray(rawJson)
                val out = ArrayList<ShareEntry>(arr.length())
                val seen = HashSet<String>()
                for (i in 0 until arr.length()) {
                    val obj = arr.optJSONObject(i) ?: continue
                    val id = obj.optString("id", "").trim()
                    if (id.isEmpty() || !SHARE_ID_REGEX.matches(id) || !seen.add(id)) continue
                    val name = obj.optString("name", id).trim().ifEmpty { id }
                    val treeUri = obj.optString("tree_uri", "").trim()
                    // Load-time migration: persisted RW on any share except tailclip becomes RO.
                    val mode = coerceMode(
                        id,
                        ShareMode.fromWireValue(obj.optString("mode", "ro")) ?: ShareMode.RO
                    )
                    val isPreset = obj.optBoolean("is_preset", PRESETS.any { it.id == id })
                    val enabled = obj.optBoolean("enabled", true)
                    out.add(
                        ShareEntry(
                            id = id,
                            name = name,
                            treeUri = treeUri,
                            mode = mode,
                            isPreset = isPreset,
                            enabled = enabled
                        )
                    )
                }
                out
            } catch (_: Exception) {
                emptyList()
            }
        }
    }
}
