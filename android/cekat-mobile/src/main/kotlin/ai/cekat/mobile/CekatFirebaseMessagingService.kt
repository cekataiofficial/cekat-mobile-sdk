package ai.cekat.mobile

import android.content.Context
import com.google.firebase.messaging.FirebaseMessagingService
import com.google.firebase.messaging.RemoteMessage
import java.time.Clock
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.runInterruptible
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout

/** Remove this service in the host manifest when forwarding from a host-owned FCM service. */
class CekatFirebaseMessagingService : FirebaseMessagingService() {
    override fun onMessageReceived(message: RemoteMessage) {
        bounded { PushRuntimeBridge.message(applicationContext, message) }
    }
    override fun onNewToken(token: String) {
        bounded { PushRuntimeBridge.token(token) }
    }
    override fun onDeletedMessages() {
        bounded { PushRuntimeBridge.deleted() }
    }
    private fun bounded(block: suspend () -> Unit) {
        runBlocking {
            try { withTimeout(15_000) { block() } }
            catch (_: CancellationException) { }
        }
    }
}

internal object PushRuntimeBridge {
    private var client: CekatPushClient? = null
    @Synchronized fun attach(value: CekatPushClient) {
        check(client == null || client === value) { "one CekatPushClient per process is supported" }
        client = value
    }
    @Synchronized fun detach(value: CekatPushClient) { if (client === value) client = null }
    @Synchronized private fun current() = client
    suspend fun token(value: String) { current()?.onNewToken(value) }
    suspend fun deleted() { current()?.onDeletedMessages() }
    suspend fun message(context: Context, message: RemoteMessage) {
        val active = current()
        if (active != null) { active.onMessageReceived(message); return }
        // Firebase owns token storage. Process recreation restores display configuration, never authentication.
        val clock = Clock.systemUTC()
        val storage = PushStorage(context, clock)
        if (storage.notificationsDisabled) return
        val config = storage.configuration() ?: return
        if (!config.pushEnabled) return
        val payload = try { NotificationPayload.parse(message.data) } catch (_: Exception) { return }
        // Notification+data background delivery is displayed by FCM, not by a second local notification.
        if (message.notification != null) return
        val display = PushNotifications(context, clock)
        val nonce = storage.nonce
        val key = message.messageId?.let { "display:$nonce:$it" }
        try {
            display.validate(config)
            display.createChannels(config)
            if (key != null && !storage.claim(key)) return
            display.display(config, payload, null, null, null, nonce, message.messageId,
                NotificationImages.imageUrl(null, payload.data))
        } catch (_: Exception) { key?.let { storage.release(it) }; null }?.let { task ->
            runInterruptible(Dispatchers.IO) { NotificationImages.await(task) }
        }
    }
}
