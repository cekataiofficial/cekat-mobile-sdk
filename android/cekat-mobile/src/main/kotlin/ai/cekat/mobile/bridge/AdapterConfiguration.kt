package ai.cekat.mobile.bridge

import android.content.ComponentName
import android.content.Context
import android.content.pm.PackageManager
import android.content.pm.ApplicationInfo
import ai.cekat.mobile.AssociationStatus
import ai.cekat.mobile.InitializationStatus
import ai.cekat.mobile.MAX_PREFERENCE_VERSION
import ai.cekat.mobile.PushClientConfiguration
import ai.cekat.mobile.PushNotificationChannel
import ai.cekat.mobile.PushState
import java.util.Locale
import org.json.JSONArray
import org.json.JSONObject

internal const val MAX_WIRE_INTEGER = MAX_PREFERENCE_VERSION

/** Structural equality deliberately excludes the native event-selector closure. */
internal data class AdapterConfiguration(
    val baseUrl: String,
    val appKey: String,
    val sdkKey: String,
    val applicationId: String,
    val icon: Int,
    val activity: String,
    val channels: List<PushNotificationChannel>,
    val defaultChannelId: String,
    val notificationColor: Int?,
    val metadataKeys: List<String>,
    val disableTrackDeviceInfo: Boolean,
    val analyticsEnabled: Boolean,
    val attributionEnabled: Boolean,
    val automaticPageTrackingEnabled: Boolean,
    val pushEnabled: Boolean,
) {
    val native: PushClientConfiguration
        get() = PushClientConfiguration(baseUrl, appKey, sdkKey, applicationId, icon, activity,
            notificationColor, channels, defaultChannelId, disableTrackDeviceInfo = disableTrackDeviceInfo, eventMetadata = { payload ->
                buildMap { metadataKeys.forEach { key -> payload.data[key]?.let { put(key, it) } } }
            }, analyticsEnabled = analyticsEnabled, attributionEnabled = attributionEnabled,
            automaticPageTrackingEnabled = automaticPageTrackingEnabled, pushEnabled = pushEnabled)

    companion object {
        fun parse(context: Context, wire: Map<String, Any?>): AdapterConfiguration {
            try {
                val android = wire.optionalMap("android") ?: emptyMap()
                val rawKeys = wire["eventMetadataKeys"] ?: emptyList<String>()
                if (rawKeys !is List<*> || rawKeys.size > 16 || rawKeys.any { it !is String } || rawKeys.distinct().size != rawKeys.size) {
                    throw CekatPushAdapterException("invalid_metadata")
                }
                val keys = rawKeys.map { it as String }.sorted()
                fun flag(name: String): Boolean = wire[name]?.let { it as? Boolean
                    ?: throw CekatPushAdapterException("invalid_configuration") } ?: true
                val pushEnabled = flag("pushEnabled")
                // Notification display settings matter only for push; tracking-only hosts need none of them.
                var icon = 0
                var className = ""
                if (pushEnabled) {
                    val iconName = android.optionalString("smallNotificationIcon")
                    icon = if (iconName != null) resolveIcon(context, iconName) else defaultIcon(context)
                    if (icon == 0) throw CekatPushAdapterException("notification_icon_required")
                    val launch = android.optionalString("launchActivityClassName")
                        ?: context.packageManager.getLaunchIntentForPackage(context.packageName)?.component?.className
                        ?: throw CekatPushAdapterException("launch_activity_required")
                    className = if (launch.startsWith('.')) context.packageName + launch else launch
                    val activity = context.packageManager.getActivityInfo(ComponentName(context.packageName, className), 0)
                    if (!activity.enabled || activity.packageName != context.packageName) throw CekatPushAdapterException("invalid_launch_activity")
                }
                val rawChannels = android["channels"] ?: listOf(mapOf("id" to "cekat_default", "name" to "Notifications"))
                if (rawChannels !is List<*>) throw CekatPushAdapterException("invalid_channels")
                val channels = rawChannels.map { channel ->
                    val map = stringMap(channel)
                    PushNotificationChannel(map.requiredString("id"), map.requiredString("name"))
                }.sortedBy { it.id }
                val color = android["notificationColor"]?.let { value ->
                    if (value !is Number || value.toDouble() != value.toLong().toDouble() || value.toLong() !in Int.MIN_VALUE.toLong()..0xffff_ffffL) {
                        throw CekatPushAdapterException("invalid_notification_color")
                    }
                    value.toLong().toInt()
                }
                val disableTrackDeviceInfo = wire["disableTrackDeviceInfo"]?.let { value ->
                    value as? Boolean ?: throw CekatPushAdapterException("invalid_configuration")
                } ?: false
                return AdapterConfiguration(wire.requiredString("baseUrl"), wire.requiredString("appKey"), wire.requiredString("sdkKey"),
                    context.packageName, icon, className, channels, android.optionalString("defaultChannelId") ?: "cekat_default", color, keys,
                    disableTrackDeviceInfo, flag("analyticsEnabled"), flag("attributionEnabled"), flag("automaticPageTrackingEnabled"), pushEnabled).also {
                    it.native.validate(context.packageName,
                        context.applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE != 0)
                }
            } catch (error: CekatPushAdapterException) { throw error }
            catch (_: Exception) { throw CekatPushAdapterException("invalid_configuration") }
        }

        private fun resolveIcon(context: Context, name: String): Int {
            val normalized = name.removePrefix("@").removePrefix("drawable/").removePrefix("mipmap/")
            if (!normalized.matches(Regex("[a-z][a-z0-9_]*"))) throw CekatPushAdapterException("invalid_notification_icon")
            val type = if (name.removePrefix("@").startsWith("mipmap/")) "mipmap" else "drawable"
            return context.resources.getIdentifier(normalized, type, context.packageName).takeIf { it != 0 }
                ?: if (type == "drawable") context.resources.getIdentifier(normalized, "mipmap", context.packageName) else 0
        }

        private fun defaultIcon(context: Context): Int {
            val app = context.packageManager.getApplicationInfo(context.packageName, PackageManager.GET_META_DATA)
            val configured = app.metaData?.getInt("com.google.firebase.messaging.default_notification_icon", 0) ?: 0
            if (configured == 0) return 0
            val resources = context.resources
            val type = resources.getResourceTypeName(configured)
            if (resources.getResourcePackageName(configured) != context.packageName || type !in setOf("drawable", "mipmap")) return 0
            return configured
        }

        fun resourceMap(json: String): Map<String, Any?> = try { jsonObjectMap(JSONObject(json)) }
        catch (_: Exception) { throw CekatPushAdapterException("invalid_configuration") }

        private fun jsonObjectMap(value: JSONObject): Map<String, Any?> = value.keys().asSequence().associateWith { key -> jsonValue(value.get(key)) }
        private fun jsonValue(value: Any): Any? = when (value) {
            JSONObject.NULL -> null
            is JSONObject -> jsonObjectMap(value)
            is JSONArray -> (0 until value.length()).map { jsonValue(value.get(it)) }
            else -> value
        }
    }
}

internal fun stringMap(value: Any?): Map<String, Any?> {
    if (value !is Map<*, *> || value.keys.any { it !is String }) throw CekatPushAdapterException("invalid_argument")
    return value.entries.associate { it.key as String to it.value }
}

internal fun Map<String, Any?>.requiredString(key: String): String = (this[key] as? String)?.takeIf { it.isNotBlank() }
    ?: throw CekatPushAdapterException("invalid_argument")

internal fun Map<String, Any?>.optionalString(key: String): String? {
    val value = this[key] ?: return null
    return (value as? String)?.takeIf { it.isNotBlank() } ?: throw CekatPushAdapterException("invalid_argument")
}

internal fun Map<String, Any?>.optionalMap(key: String): Map<String, Any?>? = this[key]?.let(::stringMap)

internal fun PushState.toWire(): Map<String, Any?> {
    if (preferenceVersion !in 0..MAX_WIRE_INTEGER) throw CekatPushAdapterException("preference_version_overflow")
    fun Enum<*>.wire() = name.lowercase(Locale.ROOT)
    return mapOf(
        "installationId" to installationId,
        "appId" to appId,
        "preferenceVersion" to preferenceVersion,
        "initialization" to when (initialization) {
            InitializationStatus.NOT_INITIALIZED -> "uninitialized"
            else -> initialization.wire()
        },
        "provider" to provider.wire(),
        "association" to when (association) {
            AssociationStatus.REGISTERING -> "pending"
            else -> association.wire()
        },
        "sync" to sync.wire(),
        "authorization" to (capabilities?.authorization?.wire() ?: "not_determined"),
        "displayCapability" to (capabilities?.displayCapability?.wire() ?: "unknown"),
        "channelStates" to (capabilities?.channelStates?.mapValues { it.value.wire() } ?: emptyMap<String, String>()),
        "observedAt" to capabilities?.observedAt,
        "error" to error?.let { mapOf("code" to it.code.wire(), "operation" to it.operation, "httpStatus" to it.httpStatus, "nativeCode" to null) },
    )
}
