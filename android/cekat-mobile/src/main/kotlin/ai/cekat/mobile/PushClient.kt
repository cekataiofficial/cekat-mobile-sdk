package ai.cekat.mobile

import android.app.Activity
import android.content.Intent
import com.google.firebase.messaging.RemoteMessage
import java.net.URI
import java.net.URISyntaxException
import java.util.Locale
import org.json.JSONObject
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.StateFlow

/** Supplies a business-signed JWT; the account identifier is local queue isolation only. */
interface IdentityTokenProvider {
    val identityIdentifier: String
    suspend fun identityToken(): String
    suspend fun invalidateIdentityToken()
}

data class PushIdentity(val displayName: String, val email: String? = null, val phone: String? = null) {
    internal fun body(): JSONObject {
        require(displayName.isNotBlank()) { "display name is required" }
        require(!email.isNullOrBlank() || !phone.isNullOrBlank()) { "email or phone is required" }
        return JSONObject().put("display_name", displayName).also {
            email?.let { value -> it.put("email", value) }
            phone?.let { value -> it.put("phone", value) }
        }
    }
}

data class PushNotificationChannel(val id: String, val name: String)

data class PushClientConfiguration(
    val baseUrl: String,
    val appKey: String,
    val sdkKey: String,
    val applicationId: String,
    /** Push only: required when [pushEnabled] is true. */
    val smallNotificationIcon: Int = 0,
    /** Push only: the Activity a notification tap opens; required when [pushEnabled] is true. */
    val launchActivityClassName: String = "",
    val notificationColor: Int? = null,
    val channels: List<PushNotificationChannel> = listOf(PushNotificationChannel("cekat_default", "Notifications")),
    val defaultChannelId: String = "cekat_default",
    /** Omit device identifiers and hardware details from push registrations. */
    val disableTrackDeviceInfo: Boolean = false,
    /** Select the business-agreed event fields (at most 16); raw notification data is never reduced. */
    val eventMetadata: (NotificationPayload) -> Map<String, String> = { emptyMap() },
    /** Activity and acquisition collection are independent of notification enrollment. */
    val analyticsEnabled: Boolean = true,
    val attributionEnabled: Boolean = true,
    val automaticPageTrackingEnabled: Boolean = true,
    /**
     * False runs the SDK for event tracking only: no Firebase token, notification channels or notification
     * handling, and the notification settings above are not required. Turning it on later enrolls the same
     * installation for push.
     */
    val pushEnabled: Boolean = true,
) {
    fun validate(runtimeApplicationId: String, debugBuild: Boolean) {
        require(applicationId == runtimeApplicationId) { "configured application ID does not match runtime package" }
        require(appKey.matches(Regex("[A-Za-z0-9_-]+"))) { "app key must be a URL path segment" }
        require(sdkKey.isNotBlank() && sdkKey.none { it == '\r' || it == '\n' }) { "SDK key is required" }
        if (pushEnabled) {
            require(smallNotificationIcon != 0) { "small notification icon is required" }
            require(launchActivityClassName.isNotBlank()) { "explicit launch Activity is required" }
            require(channels.isNotEmpty() && channels.map { it.id }.distinct().size == channels.size &&
                channels.all { it.id.isNotBlank() && it.name.isNotBlank() } && channels.any { it.id == defaultChannelId }) {
                "configure unique notification channels including the default channel"
            }
        }
        val uri = try { URI(baseUrl) } catch (error: URISyntaxException) {
            throw IllegalArgumentException("invalid API URL", error)
        }
        require(!uri.isOpaque && !uri.host.isNullOrEmpty() && uri.rawUserInfo == null && uri.rawFragment == null && uri.rawQuery == null) {
            "API URL must be hierarchical with a host and no credentials or fragment"
        }
        require(validApiHost(uri.host.lowercase(Locale.ROOT)) &&
            (uri.port == -1 || uri.port in 1..65535) && !uri.rawAuthority.endsWith(":")) {
            "API URL must have a valid host and port"
        }
        val host = uri.host.removePrefix("[").removeSuffix("]").lowercase(Locale.ROOT)
        val loopback = host == "localhost" || host == "127.0.0.1" || host == "::1"
        val scheme = uri.scheme?.lowercase(Locale.ROOT)
        require(scheme == "https" || (debugBuild && scheme == "http" && loopback)) {
            "API URL must use HTTPS outside loopback debug builds"
        }
    }
    private companion object {
        val hostLabelPattern = Regex("[a-z0-9](?:[a-z0-9-]*[a-z0-9])?")
    }

    private fun validApiHost(host: String): Boolean {
        if (host.isEmpty() || host.length > 253 || host != host.lowercase(Locale.ROOT)) return false
        if (host.startsWith("[")) {
            return try {
                val uri = URI("cekat://$host")
                host.endsWith("]") && '%' !in host && uri.host == host && uri.rawAuthority == host
            } catch (_: URISyntaxException) { false }
        }
        val labels = host.split('.')
        if (labels.any { it.length !in 1..63 || !hostLabelPattern.matches(it) }) return false
        if (host.all { it in '0'..'9' || it == '.' }) {
            return labels.size == 4 && labels.all { it.length <= 3 && (it.toIntOrNull() ?: 256) <= 255 }
        }
        return true
    }
}

enum class InitializationStatus { NOT_INITIALIZED, READY, FAILED, CLOSED }
enum class ProviderStatus { UNAVAILABLE, FETCHING, READY, FAILED }
enum class AssociationStatus { ANONYMOUS, REGISTERING, IDENTIFIED, FAILED }
enum class SyncStatus { IDLE, SYNCING, SYNCED, FAILED }
/**
 * [APPLICATION_ID_NOT_REGISTERED]: the app in Cekat has no Android package name. [APPLICATION_ID_MISMATCH]: it has a
 * different one than [PushClientConfiguration.applicationId]. Either way the SDK does nothing, event tracking included,
 * until the package name is fixed in Cekat; the next sync then succeeds without an app update.
 */
enum class PushErrorCode { CONFIGURATION, PROVIDER, AUTHENTICATION, NETWORK, SERVER, CONFLICT, INVALID_RESPONSE, INVALID_PAYLOAD, DISPLAY, PERMISSION, LOGOUT,
    APPLICATION_ID_NOT_REGISTERED, APPLICATION_ID_MISMATCH }
data class PushError(val code: PushErrorCode, val operation: String, val httpStatus: Int? = null)
enum class ChannelState { ENABLED, DISABLED, UNKNOWN }
enum class NotificationAuthorization { NOT_DETERMINED, AUTHORIZED, DENIED }
enum class DisplayCapability { ENABLED, APP_DISABLED, CHANNEL_DISABLED, PERMISSION_DENIED, UNKNOWN }
data class PushCapabilities(
    val authorization: NotificationAuthorization,
    val displayCapability: DisplayCapability,
    val channelStates: Map<String, ChannelState>,
    val observedAt: String,
)
data class PushState(
    val installationId: String? = null,
    val appId: String? = null,
    val preferenceVersion: Long = 0,
    val initialization: InitializationStatus = InitializationStatus.NOT_INITIALIZED,
    val provider: ProviderStatus = ProviderStatus.UNAVAILABLE,
    val association: AssociationStatus = AssociationStatus.ANONYMOUS,
    val sync: SyncStatus = SyncStatus.IDLE,
    val capabilities: PushCapabilities? = null,
    val error: PushError? = null,
)
data class NotificationOpen(val payload: NotificationPayload)
enum class PermissionResult { GRANTED, DENIED, NOT_REQUIRED }

/** Host-owned identity and navigation boundary; installation session authentication is SDK-owned. */
interface PushClient {
    suspend fun initialize(config: PushClientConfiguration): PushState
    suspend fun identify(identity: PushIdentity): PushState
    suspend fun identify(tokenProvider: IdentityTokenProvider): PushState
    suspend fun logout(): PushState
    suspend fun setPreferences(categories: Map<String, Boolean>): PushState
    suspend fun reportAction(metadata: Map<String, String> = emptyMap())
    suspend fun trackEvent(eventName: String, properties: Map<String, String> = emptyMap())
    suspend fun trackPage(pageName: String)
    suspend fun setAnalyticsEnabled(enabled: Boolean)
    suspend fun setAttributionEnabled(enabled: Boolean)
    suspend fun setFrameworkNavigationActive(active: Boolean)
    suspend fun requestNotificationPermission(activity: Activity): PermissionResult
    suspend fun refresh(): PushState
    fun state(): StateFlow<PushState>
    fun notificationOpens(): Flow<NotificationOpen>
    fun handleLaunchIntent(intent: Intent): NotificationOpen?
    suspend fun onMessageReceived(message: RemoteMessage)
    suspend fun onNewToken(token: String)
    suspend fun onDeletedMessages()
    fun close()
}
