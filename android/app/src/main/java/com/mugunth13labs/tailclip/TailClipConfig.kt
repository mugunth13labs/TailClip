package com.mugunth13labs.tailclip

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import androidx.datastore.core.DataStore
import androidx.datastore.preferences.core.Preferences
import androidx.datastore.preferences.core.booleanPreferencesKey
import androidx.datastore.preferences.core.edit
import androidx.datastore.preferences.core.intPreferencesKey
import androidx.datastore.preferences.core.stringPreferencesKey
import androidx.datastore.preferences.preferencesDataStore
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.map
import java.io.ByteArrayOutputStream
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

private val Context.tailClipDataStore: DataStore<Preferences> by preferencesDataStore(
    name = "tailclip_config"
)

data class PairingPayload(
    val host: String,
    val port: Int,
    val token: String,
    val macName: String
)

data class ConfigSnapshot(
    val host: String = "",
    val port: Int = TailClipConfig.DEFAULT_PORT,
    val token: String = "",
    val macName: String = "",
    val paused: Boolean = false,
    val onboardingCompleted: Boolean = false
) {
    val isPaired: Boolean
        get() = host.isNotBlank() &&
            port in 1..65535 &&
            TailClipConfig.TOKEN_REGEX.matches(token)
}

class TailClipConfig(private val context: Context) {

    private val dataStore: DataStore<Preferences>
        get() = context.applicationContext.tailClipDataStore

    val configFlow: Flow<ConfigSnapshot> = dataStore.data.map { prefs ->
        val host = prefs[KEY_HOST].orEmpty()
        val port = prefs[KEY_PORT] ?: DEFAULT_PORT
        val macName = prefs[KEY_MAC_NAME].orEmpty()
        val paused = prefs[KEY_PAUSED] ?: false
        val onboardingCompleted = prefs[KEY_ONBOARDING_COMPLETED] ?: false
        val encToken = prefs[KEY_TOKEN_ENC]
        val iv = prefs[KEY_TOKEN_IV]
        val token = if (!encToken.isNullOrEmpty() && !iv.isNullOrEmpty()) {
            decryptToken(encToken, iv)
        } else {
            ""
        }
        ConfigSnapshot(
            host = host,
            port = port,
            token = token,
            macName = macName,
            paused = paused,
            onboardingCompleted = onboardingCompleted
        )
    }

    suspend fun current(): ConfigSnapshot = configFlow.first()

    suspend fun savePairing(payload: PairingPayload) {
        val normalizedToken = payload.token.trim().lowercase()
        val (cipherTextB64, ivB64) = encryptToken(normalizedToken)
        dataStore.edit { prefs ->
            prefs[KEY_HOST] = payload.host.trim()
            prefs[KEY_PORT] = payload.port
            prefs[KEY_MAC_NAME] = payload.macName.ifBlank { payload.host.trim() }
            prefs[KEY_TOKEN_ENC] = cipherTextB64
            prefs[KEY_TOKEN_IV] = ivB64
        }
    }

    suspend fun setPaused(paused: Boolean) {
        dataStore.edit { prefs ->
            prefs[KEY_PAUSED] = paused
        }
    }

    suspend fun setOnboardingCompleted(completed: Boolean) {
        dataStore.edit { prefs ->
            prefs[KEY_ONBOARDING_COMPLETED] = completed
        }
    }

    suspend fun clearPairing() {
        dataStore.edit { prefs ->
            prefs.remove(KEY_HOST)
            prefs.remove(KEY_PORT)
            prefs.remove(KEY_MAC_NAME)
            prefs.remove(KEY_TOKEN_ENC)
            prefs.remove(KEY_TOKEN_IV)
            prefs.remove(KEY_PAUSED)
        }
    }

    private fun getOrCreateKey(): SecretKey {
        val keyStore = KeyStore.getInstance(ANDROID_KEYSTORE).apply { load(null) }
        val existing = keyStore.getKey(KEYSTORE_ALIAS, null) as? SecretKey
        if (existing != null) return existing

        val generator = KeyGenerator.getInstance(
            KeyProperties.KEY_ALGORITHM_AES,
            ANDROID_KEYSTORE
        )
        val spec = KeyGenParameterSpec.Builder(
            KEYSTORE_ALIAS,
            KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT
        )
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256)
            .build()
        generator.init(spec)
        return generator.generateKey()
    }

    private fun encryptToken(token: String): Pair<String, String> {
        val cipher = Cipher.getInstance(AES_GCM_TRANSFORMATION)
        cipher.init(Cipher.ENCRYPT_MODE, getOrCreateKey())
        val encrypted = cipher.doFinal(token.toByteArray(Charsets.UTF_8))
        val encB64 = Base64.encodeToString(encrypted, Base64.NO_WRAP)
        val ivB64 = Base64.encodeToString(cipher.iv, Base64.NO_WRAP)
        return encB64 to ivB64
    }

    private fun decryptToken(encB64: String, ivB64: String): String {
        return try {
            val keyStore = KeyStore.getInstance(ANDROID_KEYSTORE).apply { load(null) }
            val key = keyStore.getKey(KEYSTORE_ALIAS, null) as? SecretKey ?: return ""
            val cipherBytes = Base64.decode(encB64, Base64.DEFAULT)
            val ivBytes = Base64.decode(ivB64, Base64.DEFAULT)
            val cipher = Cipher.getInstance(AES_GCM_TRANSFORMATION)
            cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, ivBytes))
            String(cipher.doFinal(cipherBytes), Charsets.UTF_8)
        } catch (_: Exception) {
            ""
        }
    }

    companion object {
        const val DEFAULT_PORT = 9913
        val TOKEN_REGEX = Regex("^[0-9a-fA-F]{64}$")

        private const val ANDROID_KEYSTORE = "AndroidKeyStore"
        private const val KEYSTORE_ALIAS = "tailclip_token_key"
        private const val AES_GCM_TRANSFORMATION = "AES/GCM/NoPadding"

        private val KEY_HOST = stringPreferencesKey("host")
        private val KEY_PORT = intPreferencesKey("port")
        private val KEY_MAC_NAME = stringPreferencesKey("mac_name")
        private val KEY_PAUSED = booleanPreferencesKey("paused")
        private val KEY_ONBOARDING_COMPLETED = booleanPreferencesKey("onboarding_completed")
        private val KEY_TOKEN_ENC = stringPreferencesKey("token_enc")
        private val KEY_TOKEN_IV = stringPreferencesKey("token_iv")

        fun parsePairingUri(rawUri: String): Result<PairingPayload> {
            val trimmed = rawUri.trim()
            val schemeEnd = trimmed.indexOf("://")
            if (schemeEnd <= 0) {
                return Result.failure(IllegalArgumentException("Invalid pairing URI scheme"))
            }
            val scheme = trimmed.substring(0, schemeEnd).lowercase()
            if (scheme != "tailclip") {
                return Result.failure(IllegalArgumentException("Unsupported URI scheme: $scheme"))
            }

            val rest = trimmed.substring(schemeEnd + 3)
            val noFragment = rest.substringBefore('#')
            val queryIdx = noFragment.indexOf('?')
            val authorityAndPath = if (queryIdx >= 0) noFragment.substring(0, queryIdx) else noFragment
            val authority = authorityAndPath.substringBefore('/').lowercase()
            if (authority != "pair") {
                return Result.failure(IllegalArgumentException("Unsupported pairing host: $authority"))
            }
            if (queryIdx < 0) {
                return Result.failure(IllegalArgumentException("Missing pairing parameters"))
            }

            val query = noFragment.substring(queryIdx + 1)
            val params = LinkedHashMap<String, String>()
            for (pair in query.split('&')) {
                if (pair.isEmpty()) continue
                val eq = pair.indexOf('=')
                val rawKey = if (eq >= 0) pair.substring(0, eq) else pair
                val rawVal = if (eq >= 0) pair.substring(eq + 1) else ""
                val key = decodePercentUtf8(rawKey)
                    ?: return Result.failure(IllegalArgumentException("Invalid percent-encoding in key"))
                val value = decodePercentUtf8(rawVal)
                    ?: return Result.failure(IllegalArgumentException("Invalid percent-encoding in value"))
                params[key] = value
            }

            val host = params["host"]?.trim().orEmpty()
            if (host.isEmpty()) {
                return Result.failure(IllegalArgumentException("Missing host parameter"))
            }

            val portRaw = params["port"]?.trim()
            val port = if (portRaw.isNullOrEmpty()) {
                DEFAULT_PORT
            } else {
                val parsed = portRaw.toIntOrNull()
                    ?: return Result.failure(IllegalArgumentException("Invalid port: $portRaw"))
                if (parsed !in 1..65535) {
                    return Result.failure(IllegalArgumentException("Port out of range: $parsed"))
                }
                parsed
            }

            val tokenRaw = params["token"]?.trim().orEmpty()
            if (!TOKEN_REGEX.matches(tokenRaw)) {
                return Result.failure(IllegalArgumentException("Token must be 64 hex characters"))
            }

            val macName = params["name"]?.trim().takeIf { !it.isNullOrEmpty() } ?: host
            return Result.success(
                PairingPayload(
                    host = host,
                    port = port,
                    token = tokenRaw.lowercase(),
                    macName = macName
                )
            )
        }

        fun validateManualPairing(
            host: String,
            portText: String,
            token: String,
            macName: String
        ): Result<PairingPayload> {
            val cleanHost = host.trim()
            if (cleanHost.isEmpty()) {
                return Result.failure(IllegalArgumentException("Host cannot be empty"))
            }
            val cleanPort = if (portText.isBlank()) {
                DEFAULT_PORT
            } else {
                val p = portText.trim().toIntOrNull()
                    ?: return Result.failure(IllegalArgumentException("Port must be a number"))
                if (p !in 1..65535) {
                    return Result.failure(IllegalArgumentException("Port must be between 1 and 65535"))
                }
                p
            }
            val cleanToken = token.trim()
            if (!TOKEN_REGEX.matches(cleanToken)) {
                return Result.failure(IllegalArgumentException("Token must be 64 hex characters"))
            }
            val cleanName = macName.trim().ifEmpty { cleanHost }
            return Result.success(
                PairingPayload(
                    host = cleanHost,
                    port = cleanPort,
                    token = cleanToken.lowercase(),
                    macName = cleanName
                )
            )
        }

        fun percentEncodeUtf8(value: String): String {
            val bytes = value.toByteArray(Charsets.UTF_8)
            val sb = StringBuilder(bytes.size)
            for (b in bytes) {
                val code = b.toInt() and 0xFF
                val isUnreserved = (code in 'A'.code..'Z'.code) ||
                    (code in 'a'.code..'z'.code) ||
                    (code in '0'.code..'9'.code) ||
                    code == '-'.code ||
                    code == '.'.code ||
                    code == '_'.code ||
                    code == '~'.code
                if (isUnreserved) {
                    sb.append(code.toChar())
                } else {
                    sb.append('%')
                    sb.append(HEX_DIGITS[code ushr 4])
                    sb.append(HEX_DIGITS[code and 0x0F])
                }
            }
            return sb.toString()
        }

        fun decodePercentUtf8(value: String): String? {
            val out = ByteArrayOutputStream(value.length)
            var i = 0
            while (i < value.length) {
                val ch = value[i]
                if (ch == '%') {
                    if (i + 2 >= value.length) return null
                    val hi = Character.digit(value[i + 1], 16)
                    val lo = Character.digit(value[i + 2], 16)
                    if (hi < 0 || lo < 0) return null
                    out.write((hi shl 4) or lo)
                    i += 3
                } else {
                    val bytes = ch.toString().toByteArray(Charsets.UTF_8)
                    out.write(bytes, 0, bytes.size)
                    i += 1
                }
            }
            return String(out.toByteArray(), Charsets.UTF_8)
        }

        fun maskToken(token: String): String {
            val clean = token.trim()
            if (clean.isEmpty()) return ""
            if (clean.length <= 12) return "••••••"
            return "${clean.take(6)}••••••${clean.takeLast(5)}"
        }

        private const val HEX_DIGITS = "0123456789ABCDEF"
    }
}
