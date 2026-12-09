package ai.cekat.mobile

import android.annotation.SuppressLint
import android.Manifest
import android.app.Activity
import android.app.Application
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.net.Uri
import android.os.Build
import android.os.Bundle
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import java.net.URL
import java.time.Clock
import java.util.concurrent.Future
import java.util.concurrent.atomic.AtomicInteger

// Intent keys keep the original dev.cekat names so notifications posted before an SDK upgrade still open.
internal const val TAP_NONCE = "dev.cekat.mobile.push.association"
internal const val TAP_MARKER = "dev.cekat.mobile.push.notification"
internal const val TAP_LOCAL_ID = "dev.cekat.mobile.push.local_id"
internal const val TAP_DATA = "dev.cekat.mobile.push.data"

/**
 * FCM's raw launch extras mix business strings with provider transport/presentation fields. FCM's own
 * ID is `google.message_id`; a plain `message_id` extra is Cekat's delivery ID from the data payload and
 * is kept, so an open tapped from the system tray still names its delivery.
 */
internal fun notificationData(intent: Intent): Map<String, String> {
    if (intent.getBooleanExtra(TAP_MARKER, false)) {
        val json = org.json.JSONObject(requireNotNull(intent.getStringExtra(TAP_DATA)))
        return json.keys().asSequence().associateWith { json.getString(it) }
    }
    val extras = intent.extras ?: return emptyMap()
    return extras.keySet().filterNot {
        it.startsWith("google.") || it.startsWith("gcm.") || it in setOf("from", "collapse_key", "message_type", "androidx.content.wakelockid")
    }.mapNotNull { key -> (extras.get(key) as? String)?.let { key to it } }.toMap()
}

internal class PushNotifications(private val context: Context, private val clock: Clock) {
    private val manager = context.getSystemService(NotificationManager::class.java)
    fun validate(config: PushClientConfiguration) {
        config.validate(context.packageName,
            context.applicationInfo.flags and android.content.pm.ApplicationInfo.FLAG_DEBUGGABLE != 0)
        if (!config.pushEnabled) return
        context.resources.getResourceName(config.smallNotificationIcon)
        val activity = context.packageManager.getActivityInfo(ComponentName(context.packageName, config.launchActivityClassName), 0)
        require(activity.enabled && activity.packageName == context.packageName) { "launch Activity must belong to this app and be enabled" }
    }
    /**
     * Tracking-only apps may own FCM through their own messaging service. Android delivers each
     * message to one service only, so Cekat's is disabled while push is off and restored after.
     */
    fun setMessagingServiceEnabled(enabled: Boolean) {
        val component = ComponentName(context, CekatFirebaseMessagingService::class.java)
        val target = if (enabled) PackageManager.COMPONENT_ENABLED_STATE_DEFAULT else PackageManager.COMPONENT_ENABLED_STATE_DISABLED
        try {
            val packages = context.packageManager
            if (packages.getComponentEnabledSetting(component) != target)
                packages.setComponentEnabledSetting(component, target, PackageManager.DONT_KILL_APP)
        } catch (_: IllegalArgumentException) {
            // The host removed the service from its manifest (tools:node="remove").
        } catch (_: SecurityException) {
        }
    }
    fun createChannels(config: PushClientConfiguration) {
        if (Build.VERSION.SDK_INT >= 26) manager.createNotificationChannels(config.channels.map {
            NotificationChannel(it.id, it.name, NotificationManager.IMPORTANCE_DEFAULT)
        })
    }
    fun capabilities(config: PushClientConfiguration, prompted: Boolean): PushCapabilities {
        val permission = Build.VERSION.SDK_INT < 33 || ContextCompat.checkSelfPermission(context,
            Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED
        val enabled = NotificationManagerCompat.from(context).areNotificationsEnabled()
        val channels = config.channels.associate { configured -> configured.id to
            if (Build.VERSION.SDK_INT < 26) ChannelState.ENABLED else {
                val channel = manager.getNotificationChannel(configured.id)
                when {
                    channel == null -> ChannelState.UNKNOWN
                    channel.importance == NotificationManager.IMPORTANCE_NONE -> ChannelState.DISABLED
                    else -> ChannelState.ENABLED
                }
            }
        }
        val authorization = when {
            permission && enabled -> NotificationAuthorization.AUTHORIZED
            Build.VERSION.SDK_INT >= 33 && !permission && !prompted -> NotificationAuthorization.NOT_DETERMINED
            else -> NotificationAuthorization.DENIED
        }
        val display = when {
            !permission -> DisplayCapability.PERMISSION_DENIED
            !enabled -> DisplayCapability.APP_DISABLED
            channels.values.any { it == ChannelState.DISABLED } -> DisplayCapability.CHANNEL_DISABLED
            channels.values.any { it == ChannelState.UNKNOWN } -> DisplayCapability.UNKNOWN
            else -> DisplayCapability.ENABLED
        }
        return PushCapabilities(authorization, display, channels, clock.instant().toString())
    }
    /**
     * Posts the text notification immediately. With an [imageUrl], the image is downloaded off-thread and the
     * same notification is updated silently; the returned task lets a message handler wait for that update.
     * Lint cannot see that [capabilities] has already checked POST_NOTIFICATIONS: this returns before posting
     * when it is denied, and revoking it kills the process, so the check cannot go stale.
     */
    @SuppressLint("MissingPermission")
    fun display(config: PushClientConfiguration, payload: NotificationPayload, title: String?, body: String?,
        providerChannelId: String?, nonce: String, transportMessageId: String?, imageUrl: URL? = null): Future<*>? {
        val capability = capabilities(config, true)
        val channelId = providerChannelId?.takeIf { id -> config.channels.any { it.id == id } }
            ?: payload.category.takeIf { category -> config.channels.any { it.id == category } } ?: config.defaultChannelId
        if (capability.displayCapability == DisplayCapability.PERMISSION_DENIED ||
            capability.displayCapability == DisplayCapability.APP_DISABLED || capability.channelStates[channelId] == ChannelState.DISABLED) return null
        val localId = transportMessageId ?: java.util.UUID.randomUUID().toString()
        val intent = Intent().setComponent(ComponentName(context.packageName, config.launchActivityClassName))
            .setAction("dev.cekat.mobile.OPEN_NOTIFICATION")
            .setData(Uri.parse("cekat-push://notification/$localId"))
            .addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP)
            .putExtra(TAP_MARKER, true).putExtra(TAP_NONCE, nonce).putExtra(TAP_LOCAL_ID, localId)
            .putExtra(TAP_DATA, org.json.JSONObject(payload.data).toString())
        val pendingIntent = PendingIntent.getActivity(context, 0, intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
        val tag = "cekat:$localId"
        fun builder() = NotificationCompat.Builder(context, channelId)
            .setSmallIcon(config.smallNotificationIcon)
            .setContentTitle(title ?: config.channels.first { it.id == channelId }.name)
            .setContentText(body).setContentIntent(pendingIntent).setAutoCancel(true).setOnlyAlertOnce(true)
            .also { builder -> config.notificationColor?.let { builder.setColor(it) } }
        val notification = builder()
        body?.let { notification.setStyle(NotificationCompat.BigTextStyle().bigText(it)) }
        synchronized(postLock) { NotificationManagerCompat.from(context).notify(tag, 0, notification.build()) }
        val url = imageUrl ?: return null
        return NotificationImages.load(url) { bitmap ->
            val rich = builder().setLargeIcon(bitmap).setStyle(NotificationCompat.BigPictureStyle()
                .bigPicture(bitmap).bigLargeIcon(null as Bitmap?).also { style -> body?.let { style.setSummaryText(it) } })
            // Only replace a notification that is still showing: never resurrect one the user dismissed
            // or one removed by logout, identity change or unregister.
            synchronized(postLock) {
                if (manager.activeNotifications.any { it.tag == tag && it.id == 0 })
                    NotificationManagerCompat.from(context).notify(tag, 0, rich.build())
            }
        }
    }
    fun clearDisplayed() {
        synchronized(postLock) {
            manager.activeNotifications.filter { it.tag?.startsWith("cekat:") == true }.forEach { manager.cancel(it.tag, it.id) }
        }
    }
    private companion object {
        /** Shared by every instance so an image update cannot race a clear from another client or the service. */
        val postLock = Any()
    }
}

internal class PushLifecycle(private val onResume: (Activity) -> Unit) : Application.ActivityLifecycleCallbacks {
    private val resumed = AtomicInteger(0)
    val isForeground: Boolean get() = resumed.get() > 0
    override fun onActivityResumed(activity: Activity) { resumed.incrementAndGet(); onResume(activity) }
    override fun onActivityPaused(activity: Activity) { resumed.updateAndGet { maxOf(0, it - 1) } }
    override fun onActivityCreated(activity: Activity, savedInstanceState: Bundle?) = Unit
    override fun onActivityStarted(activity: Activity) = Unit
    override fun onActivityStopped(activity: Activity) = Unit
    override fun onActivitySaveInstanceState(activity: Activity, outState: Bundle) = Unit
    override fun onActivityDestroyed(activity: Activity) = Unit
}
