package ai.cekat.mobile

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import java.security.KeyStore
import java.time.Clock
import java.time.Instant
import java.util.UUID
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import org.json.JSONArray
import org.json.JSONObject

private val installationKeyLock = Any()
private val installationStorageLock = Any()
internal const val MAX_PREFERENCE_VERSION = 9_007_199_254_740_991L
internal fun installationEncryptionKey(): SecretKey = synchronized(installationKeyLock) {
    // Persisted names keep the original dev.cekat prefix: renaming them would lose existing installations.
    val alias = "dev.cekat.mobile.push.installation"
    val keyStore = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
    (keyStore.getKey(alias, null) as? SecretKey)?.let { return@synchronized it }
    KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").apply {
        init(KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM).setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE).build())
    }.generateKey()
}

/** Secrets are AES-GCM encrypted with a nonexportable Keystore key; sessions are never persisted. */
internal class PushStorage(context: Context, private val clock: Clock,
    private val encryptionKey: () -> SecretKey = ::installationEncryptionKey) {
    private val preferences = context.getSharedPreferences("dev.cekat.mobile.push", Context.MODE_PRIVATE)
    val installationId: String
        get() = synchronized(installationStorageLock) {
            preferences.getString("installation_id", null) ?: UUID.randomUUID().toString().also {
                check(preferences.edit().putString("installation_id", it).commit()) { "installation storage unavailable" }
            }
        }
    var installationSecret: String?
        get() = synchronized(installationStorageLock) {
            val raw = preferences.getString("installation_secret_encrypted", null) ?: return null
            val bytes = Base64.decode(raw, Base64.NO_WRAP)
            require(bytes.size > 12)
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.DECRYPT_MODE, encryptionKey(), GCMParameterSpec(128, bytes.copyOfRange(0, 12)))
            cipher.updateAAD(installationId.toByteArray(Charsets.UTF_8))
            cipher.doFinal(bytes, 12, bytes.size - 12).toString(Charsets.UTF_8)
        }
        set(value) = synchronized(installationStorageLock) {
            val editor = preferences.edit()
            if (value == null) editor.remove("installation_secret_encrypted") else {
                val cipher = Cipher.getInstance("AES/GCM/NoPadding")
                cipher.init(Cipher.ENCRYPT_MODE, encryptionKey())
                cipher.updateAAD(installationId.toByteArray(Charsets.UTF_8))
                val bytes = cipher.iv + cipher.doFinal(value.toByteArray(Charsets.UTF_8))
                editor.putString("installation_secret_encrypted", Base64.encodeToString(bytes, Base64.NO_WRAP))
            }
            check(editor.commit()) { "secret storage unavailable" }
        }
    val fingerprint: String? get() = preferences.getString("identity_fingerprint", null)
    val nonce: String
        get() = synchronized(installationStorageLock) {
            preferences.getString("association_nonce", null) ?: UUID.randomUUID().toString().also {
                check(preferences.edit().putString("association_nonce", it).commit())
            }
        }
    val preferenceVersion: Long get() = preferences.getLong("preference_version", 0)
    fun bindIdentity(fingerprint: String) = synchronized(installationStorageLock) {
        if (this.fingerprint == fingerprint) return@synchronized
        if (this.fingerprint == null && fingerprint == "anonymous") {
            check(preferences.edit().putString("identity_fingerprint", fingerprint).commit())
            return@synchronized
        }
        check(preferences.edit().putString("identity_fingerprint", fingerprint)
            .putString("association_nonce", UUID.randomUUID().toString()).remove("dedupe").commit())
    }
    fun nextPreferenceVersion(afterConflict: Boolean = false): Long = synchronized(installationStorageLock) {
        val previous = preferenceVersion
        check(previous in 0 until MAX_PREFERENCE_VERSION) { "preference counter exhausted" }
        val next = if (afterConflict) (previous * 2).coerceAtLeast(previous + 1).coerceAtMost(MAX_PREFERENCE_VERSION) else previous + 1
        check(preferences.edit().putLong("preference_version", next).commit())
        next
    }
    fun retainPreferenceVersion(version: Long) = synchronized(installationStorageLock) {
        require(version in 1..MAX_PREFERENCE_VERSION)
        if (preferenceVersion < version) check(preferences.edit().putLong("preference_version", version).commit())
        Unit
    }
    fun rotateInstallation() = synchronized(installationStorageLock) {
        check(preferences.edit().putString("installation_id", UUID.randomUUID().toString())
            .remove("installation_secret_encrypted").remove("identity_fingerprint")
            .remove("association_nonce").remove("preference_version").remove("dedupe").commit())
    }
    /** Survives SDK identity/installation rotation, but not app uninstall or backup transfer. */
    val appInstallId: String
        get() = synchronized(installationStorageLock) {
            preferences.getString("app_install_id", null) ?: UUID.randomUUID().toString().also {
                check(preferences.edit().putString("app_install_id", it).commit())
            }
        }
    private fun attributionKey(config: PushClientConfiguration) = "${config.baseUrl}:${config.appKey}"
    fun attributionRecorded(config: PushClientConfiguration): Boolean =
        preferences.getBoolean("attribution_recorded:${attributionKey(config)}", false) ||
            preferences.getBoolean("attribution_abandoned:${attributionKey(config)}", false)
    fun attributionOwner(config: PushClientConfiguration): String? = preferences.getString("attribution_owner:${attributionKey(config)}", null)
    fun setAttributionOwner(config: PushClientConfiguration, owner: String) {
        check(preferences.edit().putString("attribution_owner:${attributionKey(config)}", owner).commit())
    }
    fun abandonAttribution(config: PushClientConfiguration) {
        check(preferences.edit().putBoolean("attribution_abandoned:${attributionKey(config)}", true)
            .remove("attribution_owner:${attributionKey(config)}").commit())
    }
    fun markAttributionRecorded(config: PushClientConfiguration) {
        check(preferences.edit().putBoolean("attribution_recorded:${attributionKey(config)}", true)
            .remove("attribution_owner:${attributionKey(config)}").commit())
    }
    fun configuration(): PushClientConfiguration? = synchronized(installationStorageLock) {
        val raw = preferences.getString("configuration", null) ?: return null
        try {
            val json = JSONObject(raw)
            val channels = json.getJSONArray("channels")
            PushClientConfiguration(baseUrl = json.getString("base_url"), appKey = json.getString("app_key"), sdkKey = json.getString("sdk_key"),
                applicationId = json.getString("package"), smallNotificationIcon = json.getInt("icon"),
                launchActivityClassName = json.getString("activity"), notificationColor = if (json.has("color")) json.getInt("color") else null,
                channels = (0 until channels.length()).map { channels.getJSONObject(it).let { value ->
                    PushNotificationChannel(value.getString("id"), value.getString("name")) } }, defaultChannelId = json.getString("default_channel"),
                disableTrackDeviceInfo = json.optBoolean("disableTrackDeviceInfo", false),
                analyticsEnabled = json.optBoolean("analyticsEnabled", true),
                attributionEnabled = json.optBoolean("attributionEnabled", true),
                automaticPageTrackingEnabled = json.optBoolean("automaticPageTrackingEnabled", true),
                pushEnabled = json.optBoolean("pushEnabled", true))
        } catch (_: Exception) { null }
    }
    fun saveConfiguration(config: PushClientConfiguration) = synchronized(installationStorageLock) {
        val json = JSONObject().put("base_url", config.baseUrl).put("app_key", config.appKey).put("sdk_key", config.sdkKey)
            .put("package", config.applicationId).put("icon", config.smallNotificationIcon).put("activity", config.launchActivityClassName)
            .put("default_channel", config.defaultChannelId).put("channels", JSONArray(config.channels.map {
                JSONObject().put("id", it.id).put("name", it.name) }))
        json.put("disableTrackDeviceInfo", config.disableTrackDeviceInfo)
        json.put("analyticsEnabled", config.analyticsEnabled).put("attributionEnabled", config.attributionEnabled)
            .put("automaticPageTrackingEnabled", config.automaticPageTrackingEnabled).put("pushEnabled", config.pushEnabled)
        config.notificationColor?.let { json.put("color", it) }
        check(preferences.edit().putString("configuration", json.toString()).commit())
    }
    /** Bounded local delivery markers use provider IDs only; they are never uploaded. */
    fun claim(key: String, expiry: Instant = clock.instant().plusSeconds(7 * 24 * 60 * 60)): Boolean = synchronized(installationStorageLock) {
        val now = clock.millis()
        val entries = try { JSONObject(preferences.getString("dedupe", "{}") ?: "{}") } catch (_: Exception) { JSONObject() }
        val retained = entries.keys().asSequence().toList().mapNotNull { name ->
            val until = entries.optLong(name, 0)
            if (until > now) name to until else null
        }.sortedByDescending { it.second }.take(255)
        if (retained.any { it.first == key }) return false
        val bounded = JSONObject()
        retained.forEach { (name, until) -> bounded.put(name, until) }
        bounded.put(key, minOf(expiry.toEpochMilli(), now + 7 * 24 * 60 * 60 * 1000L))
        check(preferences.edit().putString("dedupe", bounded.toString()).commit())
        true
    }
    fun release(key: String) = synchronized(installationStorageLock) {
        val entries = try { JSONObject(preferences.getString("dedupe", "{}") ?: "{}") } catch (_: Exception) { JSONObject() }
        entries.remove(key)
        check(preferences.edit().putString("dedupe", entries.toString()).commit())
    }
    var permissionPrompted: Boolean
        get() = preferences.getBoolean("permission_prompted", false)
        set(value) { preferences.edit().putBoolean("permission_prompted", value).apply() }
    var notificationsDisabled: Boolean
        get() = preferences.getBoolean("notifications_disabled", false)
        set(value) { check(preferences.edit().putBoolean("notifications_disabled", value).commit()) }
    /** The server may hold a different analytics consent than the local setting until a request confirms it. */
    var consentDirty: Boolean
        get() = preferences.getBoolean("analytics_consent_dirty", false)
        set(value) { check(preferences.edit().putBoolean("analytics_consent_dirty", value).commit()) }
}
