package ai.cekat.mobile.bridge

import android.app.Activity
import android.content.Context
import android.content.Intent
import com.google.firebase.messaging.RemoteMessage
import ai.cekat.mobile.CekatPushClient
import ai.cekat.mobile.IdentityTokenProvider
import ai.cekat.mobile.InitializationStatus
import ai.cekat.mobile.NotificationOpen
import ai.cekat.mobile.NotificationPayload
import ai.cekat.mobile.PermissionResult
import ai.cekat.mobile.PushClient
import ai.cekat.mobile.PushIdentity
import ai.cekat.mobile.PushState
import ai.cekat.mobile.notificationData
import java.util.UUID
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.flow.collect
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout

/** A sanitized bridge failure; operational failures remain in the native PushState. */
class CekatPushAdapterException(val code: String) : Exception(code)

/**
 * Process-owned cross-runtime facade. Detaching an engine removes its listener, not the native client.
 * All authentication, installation persistence, notification display and networking remain native.
 */
class CekatPushAdapter internal constructor(
    context: Context,
    private val client: PushClient,
    private val dispatcher: CoroutineDispatcher = Dispatchers.IO,
    eventDispatcher: CoroutineDispatcher = Dispatchers.Main.immediate,
    private val requestTimeoutMillis: Long = 30_000,
) {
    private val context = context.applicationContext
    private val lock = Any()
    private val scope = CoroutineScope(SupervisorJob() + eventDispatcher)
    private var configuration: AdapterConfiguration? = null
    private var ownerId: String? = null
    private var listener: ((Map<String, Any?>) -> Unit)? = null
    private var generation = UUID.randomUUID().toString()
    private var observedNativeGeneration: String? = null
    private var observedInstallation = client.state().value.installationId
    private var observedAssociation = client.state().value.association
    private var draining = false
    private var activeProvider: BridgeIdentityProvider? = null
    private val events = ArrayDeque<QueuedEvent>()
    private val startupIntents = ArrayDeque<StartupIntent>()
    private val requests = mutableMapOf<String, IdentityRequest>()

    private data class QueuedEvent(val generation: String, val type: String, val data: Map<String, Any?>)
    private data class StartupIntent(val generation: String, val intent: Intent)
    private enum class RequestKind { TOKEN, INVALIDATE }
    private data class IdentityRequest(
        val generation: String,
        val provider: BridgeIdentityProvider,
        val kind: RequestKind,
        val completion: CompletableDeferred<String?>,
    )

    init {
        scope.launch(dispatcher) {
            client.state().collect { state ->
                synchronized(lock) {
                    observeGenerationLocked(state)
                    // An unsafe integer is never converted to a rounded JavaScript number.
                    val data = try { state.toWire() } catch (_: CekatPushAdapterException) { return@synchronized }
                    enqueueStateLocked(data)
                }
            }
        }
    }

    /** Exactly one runtime may route opens and answer identity requests. Listener delivery is main-thread. */
    fun attach(ownerId: String, listener: (Map<String, Any?>) -> Unit): String {
        if (ownerId.isBlank()) throw CekatPushAdapterException("invalid_owner")
        return synchronized(lock) {
            if (this.ownerId != null && this.ownerId != ownerId) throw CekatPushAdapterException("runtime_already_attached")
            cancelRequestsLocked()
            this.ownerId = ownerId
            this.listener = listener
            val state = client.state().value
            observeGenerationLocked(state)
            events.removeAll { it.type == "state" }
            events.addFirst(QueuedEvent(generation, "state", state.toWire()))
            scheduleDrainLocked()
            generation
        }
    }

    fun detach(ownerId: String) {
        synchronized(lock) {
            if (this.ownerId != ownerId) return
            this.ownerId = null
            listener = null
            cancelRequestsLocked()
            events.removeAll { it.type == "state" }
            if (client is CekatPushClient) client.setFrameworkNavigationActiveNow(false)
            else scope.launch { client.setFrameworkNavigationActive(false) }
        }
    }

    fun getState(): Map<String, Any?> = synchronized(lock) {
        val state = client.state().value
        observeGenerationLocked(state)
        state.toWire()
    }

    suspend fun initialize(configuration: Map<String, Any?>): Map<String, Any?> = guarded {
        initialize(configuration, resume = true)
    }

    private suspend fun initialize(configuration: Map<String, Any?>, resume: Boolean): Map<String, Any?> {
        val parsed = AdapterConfiguration.parse(context, configuration)
        val bootstrapResource = context.resources.getIdentifier("cekat_push_configuration", "string", context.packageName)
        if (bootstrapResource != 0) {
            val bootstrap = AdapterConfiguration.parse(context, AdapterConfiguration.resourceMap(context.resources.getString(bootstrapResource)))
            if (bootstrap != parsed) throw CekatPushAdapterException("configuration_mismatch")
        }
        synchronized(lock) {
            val previous = this.configuration
            if (previous != null && previous != parsed) throw CekatPushAdapterException("configuration_mismatch")
            this.configuration = parsed
        }
        return withContext(dispatcher) {
            val local = if (client is CekatPushClient) client.initializeLocally(parsed.native, resume) else client.initialize(parsed.native)
            synchronized(lock) {
                observeGenerationLocked(local)
                if (local.initialization == InitializationStatus.READY) flushStartupIntentsLocked()
            }
            if (client is CekatPushClient && local.initialization == InitializationStatus.READY) client.refresh()
            getState()
        }
    }

    /** Optional Expo/native bootstrap resource; absence is not an initialized or successful state. */
    suspend fun initializeFromResources(): Map<String, Any?>? = guarded {
        val resource = context.resources.getIdentifier("cekat_push_configuration", "string", context.packageName)
        if (resource == 0) return@guarded null
        initialize(AdapterConfiguration.resourceMap(context.resources.getString(resource)), resume = false)
    }

    suspend fun identify(identity: Map<String, Any?>): Map<String, Any?> = guarded {
        val displayName = identity.requiredString("displayName")
        val email = identity.optionalString("email")
        val phone = identity.optionalString("phone")
        if (email.isNullOrBlank() && phone.isNullOrBlank()) throw CekatPushAdapterException("invalid_identity")
        val asserted = PushIdentity(displayName, email, phone)
        synchronized(lock) {
            requireReadyLocked()
            transitionLocked()
            activeProvider = null
        }
        try {
            withContext(dispatcher) { client.identify(asserted) }
            getState()
        } catch (_: IllegalArgumentException) { throw CekatPushAdapterException("native_unavailable") }
    }

    suspend fun identifyVerified(identityIdentifier: String): Map<String, Any?> = guarded {
        if (identityIdentifier.isBlank()) throw CekatPushAdapterException("invalid_identity")
        val provider = synchronized(lock) {
            requireReadyLocked()
            if (listener == null) throw CekatPushAdapterException("runtime_unavailable")
            transitionLocked()
            BridgeIdentityProvider(identityIdentifier, UUID.randomUUID().toString()).also { activeProvider = it }
        }
        try {
            withContext(dispatcher) { client.identify(provider) }
            getState()
        } catch (_: IllegalArgumentException) { throw CekatPushAdapterException("native_unavailable") }
    }

    suspend fun logout(): Map<String, Any?> = transitionCommand { client.logout() }
    /** Push-only revocation retains the verified provider for analytics session renewal. */
    suspend fun unregister(): Map<String, Any?> = guarded {
        synchronized(lock) {
            requireReadyLocked()
            // The runtime retires the generation it issued the command under. Events for this call,
            // such as a renewal's token request, need a fresh one or the runtime rejects them.
            transitionLocked()
        }
        withContext(dispatcher) { client.unregister() }
        getState()
    }

    private suspend fun transitionCommand(command: suspend () -> PushState): Map<String, Any?> = guarded {
        val provider = synchronized(lock) {
            requireReadyLocked()
            transitionLocked()
            activeProvider?.also { it.generation = UUID.randomUUID().toString() }
        }
        try {
            try { withContext(dispatcher) { command() } }
            catch (_: IllegalArgumentException) { throw CekatPushAdapterException("native_unavailable") }
            getState()
        } finally {
            synchronized(lock) {
                if (activeProvider === provider) {
                    activeProvider = null
                    cancelRequestsLocked()
                }
            }
        }
    }

    suspend fun refresh(): Map<String, Any?> = guarded {
        synchronized(lock) { requireReadyLocked() }
        withContext(dispatcher) { client.refresh() }
        getState()
    }

    suspend fun setPreferences(categories: Map<String, Any?>): Map<String, Any?> = guarded {
        if (categories.size > 32 || categories.values.any { it !is Boolean }) throw CekatPushAdapterException("invalid_preferences")
        val typed = categories.mapValues { it.value as Boolean }
        synchronized(lock) {
            requireReadyLocked()
            if (client.state().value.preferenceVersion >= MAX_WIRE_INTEGER) throw CekatPushAdapterException("preference_version_overflow")
        }
        withContext(dispatcher) { client.setPreferences(typed) }
        getState()
    }

    suspend fun reportAction(metadata: Map<String, Any?>): Unit = guarded {
        if (metadata.size > 16 || metadata.values.any { it !is String }) throw CekatPushAdapterException("invalid_metadata")
        val typed = metadata.mapValues { it.value as String }
        synchronized(lock) { requireReadyLocked() }
        withContext(dispatcher) { client.reportAction(typed) }
    }
    private suspend fun ensureActivityReady() {
        if (client.state().value.initialization != InitializationStatus.READY) {
            initializeFromResources() ?: throw CekatPushAdapterException("not_initialized")
        }
        synchronized(lock) { requireReadyLocked() }
    }
    suspend fun trackEvent(eventName: String, properties: Map<String, String>): Unit = guarded {
        val observed = synchronized(lock) { generation }
        ensureActivityReady()
        synchronized(lock) { if (generation != observed) throw CekatPushAdapterException("stale_generation") }
        withContext(dispatcher) { client.trackEvent(eventName, properties) }
    }

    suspend fun trackPage(pageName: String): Unit = guarded {
        val observed = synchronized(lock) { generation }
        ensureActivityReady()
        synchronized(lock) { if (generation != observed) throw CekatPushAdapterException("stale_generation") }
        withContext(dispatcher) { client.trackPage(pageName) }
    }

    suspend fun setAnalyticsEnabled(enabled: Boolean): Unit = guarded {
        synchronized(lock) { requireReadyLocked() }
        withContext(dispatcher) { client.setAnalyticsEnabled(enabled) }
    }

    suspend fun setAttributionEnabled(enabled: Boolean): Unit = guarded {
        synchronized(lock) { requireReadyLocked() }
        withContext(dispatcher) { client.setAttributionEnabled(enabled) }
    }

    suspend fun setFrameworkNavigationActive(active: Boolean): Unit = guarded {
        client.setFrameworkNavigationActive(active)
    }

    suspend fun requestNotificationPermission(activity: Activity): String = guarded {
        synchronized(lock) { requireReadyLocked() }
        when (client.requestNotificationPermission(activity)) {
            PermissionResult.GRANTED -> "granted"
            PermissionResult.DENIED -> "denied"
            PermissionResult.NOT_REQUIRED -> "not_required"
        }
    }

    /** The only open source is the native returned open; its public flow is deliberately not subscribed. */
    fun handleLaunchIntent(intent: Intent) {
        synchronized(lock) {
            observeGenerationLocked(client.state().value)
            if (client.state().value.initialization != InitializationStatus.READY) {
                // Do not retain unrelated launch extras or invent notification payloads.
                try { NotificationPayload.parse(notificationData(intent)) } catch (_: Exception) { return }
                if (startupIntents.size == MAX_PENDING_OPENS) startupIntents.removeFirst()
                startupIntents.addLast(StartupIntent(generation, Intent(intent)))
                return
            }
            captureOpenLocked(intent)
        }
    }

    suspend fun onNewToken(token: String): Unit = guarded { withContext(dispatcher) { client.onNewToken(token) } }
    suspend fun onMessageReceived(message: RemoteMessage): Unit = guarded { withContext(dispatcher) { client.onMessageReceived(message) } }
    suspend fun onDeletedMessages(): Unit = guarded { withContext(dispatcher) { client.onDeletedMessages() } }

    /** Replies are single-use, memory-only and bound to the immutable provider/account generation. */
    suspend fun resolveIdentityRequest(requestId: String, generation: String, token: String?, error: Boolean) {
        synchronized(lock) {
            val request = requests[requestId] ?: throw CekatPushAdapterException("stale_identity_request")
            if (request.generation != generation || request.provider !== activeProvider || listener == null) {
                throw CekatPushAdapterException("stale_identity_request")
            }
            val valid = if (error) token == null else when (request.kind) {
                RequestKind.INVALIDATE -> token == null
                RequestKind.TOKEN -> token != null && token.isNotBlank() && token.length <= 8192 &&
                    token.none { it <= ' ' || it == '\u007f' } && token.toByteArray(Charsets.UTF_8).size <= 8192
            }
            requests.remove(requestId)
            events.removeAll { it.data["requestId"] == requestId }
            if (!valid) {
                request.completion.completeExceptionally(CekatPushAdapterException("invalid_identity_reply"))
                throw CekatPushAdapterException("invalid_identity_reply")
            }
            if (error) request.completion.completeExceptionally(CekatPushAdapterException("identity_provider_failed"))
            else request.completion.complete(token)
        }
    }

    private inner class BridgeIdentityProvider(
        override val identityIdentifier: String,
        var generation: String,
    ) : IdentityTokenProvider {
        override suspend fun identityToken(): String = requestIdentity(this, RequestKind.TOKEN)
            ?: throw CekatPushAdapterException("invalid_identity_reply")
        override suspend fun invalidateIdentityToken() { requestIdentity(this, RequestKind.INVALIDATE) }
    }

    private suspend fun requestIdentity(provider: BridgeIdentityProvider, kind: RequestKind): String? {
        val id = UUID.randomUUID().toString()
        val request = synchronized(lock) {
            observeGenerationLocked(client.state().value)
            if (activeProvider !== provider || listener == null) throw CekatPushAdapterException("runtime_unavailable")
            IdentityRequest(provider.generation, provider, kind, CompletableDeferred()).also {
                requests[id] = it
                events.addLast(QueuedEvent(generation,
                    if (kind == RequestKind.TOKEN) "identityTokenRequested" else "identityTokenInvalidated",
                    mapOf("requestId" to id, "generation" to provider.generation, "identityIdentifier" to provider.identityIdentifier)))
                scheduleDrainLocked()
            }
        }
        try {
            return withTimeout(requestTimeoutMillis) { request.completion.await() }
        } catch (_: TimeoutCancellationException) {
            throw CekatPushAdapterException("identity_request_timeout")
        } finally {
            synchronized(lock) {
                requests.remove(id)
                events.removeAll { it.data["requestId"] == id }
                request.completion.cancel()
            }
        }
    }

    private fun requireReadyLocked() {
        if (client.state().value.initialization != InitializationStatus.READY) throw CekatPushAdapterException("not_initialized")
    }

    private fun captureOpenLocked(intent: Intent) {
        observeGenerationLocked(client.state().value)
        val capturedGeneration = generation
        val open = client.handleLaunchIntent(intent) ?: return
        observeGenerationLocked(client.state().value)
        if (capturedGeneration != generation) return
        if (events.count { it.type == "notificationOpen" } == MAX_PENDING_OPENS) {
            val oldest = events.first { it.type == "notificationOpen" }
            events.remove(oldest)
        }
        events.addLast(QueuedEvent(generation, "notificationOpen", open.toWire()))
        scheduleDrainLocked()
    }

    private fun flushStartupIntentsLocked() {
        while (startupIntents.isNotEmpty()) {
            val pending = startupIntents.removeFirst()
            if (pending.generation == generation) captureOpenLocked(pending.intent)
        }
    }

    private fun observeGenerationLocked(state: PushState) {
        val native = (client as? CekatPushClient)?.associationGeneration()
        val changed = if (native != null) observedNativeGeneration != null && observedNativeGeneration != native
            else observedInstallation != state.installationId || observedAssociation != state.association
        observedNativeGeneration = native
        observedInstallation = state.installationId
        observedAssociation = state.association
        if (changed) {
            transitionLocked()
            val data = try { state.toWire() } catch (_: CekatPushAdapterException) { return }
            enqueueStateLocked(data)
        }
    }

    private fun transitionLocked() {
        generation = UUID.randomUUID().toString()
        events.clear()
        startupIntents.clear()
        val data = try { client.state().value.toWire() } catch (_: CekatPushAdapterException) { null }
        if (data != null) enqueueStateLocked(data)
        cancelRequestsLocked()
    }

    private fun cancelRequestsLocked() {
        requests.values.forEach { it.completion.cancel(CancellationException("identity request cancelled")) }
        requests.clear()
        events.removeAll { it.type == "identityTokenRequested" || it.type == "identityTokenInvalidated" }
    }

    private fun enqueueStateLocked(data: Map<String, Any?>) {
        events.removeAll { it.type == "state" }
        if (listener != null) {
            events.addLast(QueuedEvent(generation, "state", data))
            scheduleDrainLocked()
        }
    }

    private fun scheduleDrainLocked() {
        if (draining || listener == null || events.isEmpty()) return
        draining = true
        scope.launch {
            while (true) {
                synchronized(lock) {
                    observeGenerationLocked(client.state().value)
                    val sink = listener
                    if (sink == null || events.isEmpty()) {
                        draining = false
                        return@launch
                    }
                    val event = events.removeFirst()
                    if (event.generation == generation) {
                        try { sink(mapOf("type" to event.type, "data" to event.data, "generation" to event.generation)) }
                        catch (_: Exception) {
                            val id = event.data["requestId"] as? String
                            id?.let { requests.remove(it)?.completion?.completeExceptionally(CekatPushAdapterException("runtime_unavailable")) }
                        }
                    }
                }
            }
        }
    }

    private suspend fun <T> guarded(block: suspend () -> T): T = try { block() }
    catch (error: CekatPushAdapterException) { throw error }
    catch (error: CancellationException) { throw error }
    catch (_: IllegalArgumentException) { throw CekatPushAdapterException("invalid_argument") }
    catch (_: Exception) { throw CekatPushAdapterException("native_unavailable") }

    /** Test-only lifecycle for injected clients; framework detach never calls this. */
    internal fun disposeForTesting() {
        synchronized(lock) {
            listener = null
            ownerId = null
            transitionLocked()
            activeProvider = null
        }
        scope.cancel()
    }

    companion object {
        private const val MAX_PENDING_OPENS = 32
        @Volatile private var instance: CekatPushAdapter? = null
        @JvmStatic fun getInstance(context: Context): CekatPushAdapter = instance ?: synchronized(this) {
            instance ?: CekatPushAdapter(context.applicationContext, CekatPushClient(context.applicationContext)).also { instance = it }
        }
    }
}

internal fun NotificationOpen.toWire(): Map<String, Any?> = mapOf(
    "payload" to mapOf("data" to payload.data, "category" to payload.category, "deepLink" to payload.deepLink),
    "actionIdentifier" to null,
)
