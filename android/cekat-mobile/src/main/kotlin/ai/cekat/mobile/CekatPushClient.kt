package ai.cekat.mobile

import android.app.Activity
import android.app.Application
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.os.Build
import android.provider.Settings
import androidx.core.content.pm.PackageInfoCompat
import com.google.firebase.messaging.FirebaseMessaging
import com.google.firebase.messaging.RemoteMessage
import java.security.MessageDigest
import java.time.Clock
import java.time.Instant
import java.util.Locale
import java.util.TimeZone
import java.util.UUID
import javax.crypto.SecretKey
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.cancel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.isActive
import kotlinx.coroutines.runInterruptible
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.withTimeoutOrNull
import org.json.JSONObject

internal fun interface PushTokenSource { suspend fun token(): String }
internal class FirebasePushTokenSource : PushTokenSource {
    override suspend fun token(): String = suspendCancellableCoroutine { continuation ->
        try {
            FirebaseMessaging.getInstance().token.addOnCompleteListener { task ->
                if (continuation.isActive) {
                    if (task.isSuccessful) continuation.resume(task.result)
                    else continuation.resumeWithException(task.exception ?: IllegalStateException("provider token unavailable"))
                }
            }
        } catch (error: Exception) { if (continuation.isActive) continuation.resumeWithException(error) }
    }
}

/** One process-owned client. Secrets persist securely; installation sessions exist only in memory. */
class CekatPushClient internal constructor(
    context: Context,
    private val transport: PushHttpTransport,
    private val tokenSource: PushTokenSource,
    private val clock: Clock,
    dispatcher: CoroutineDispatcher,
    private val referrerSource: InstallReferrerSource = PlayInstallReferrerSource(context.applicationContext),
    encryptionKey: () -> SecretKey = ::installationEncryptionKey,
) : PushClient {
    constructor(context: Context) : this(context, UrlConnectionPushTransport(), FirebasePushTokenSource(), Clock.systemUTC(), Dispatchers.IO)
    private val context = context.applicationContext
    private val application = this.context as Application
    private val storage = PushStorage(this.context, clock, encryptionKey)
    private val notifications = PushNotifications(this.context, clock)
    private val lock = Any()
    private val scope = CoroutineScope(SupervisorJob() + dispatcher)
    private val syncMutex = Mutex()
    private val mutableState = MutableStateFlow(PushState())
    private val opens = MutableSharedFlow<NotificationOpen>(extraBufferCapacity = 64)
    private var configuration: PushClientConfiguration? = null
    private var appId: String? = null
    private var session: Session? = null
    private var generation = 0L
    private var providerToken: String? = null
    private var preferenceOperation: Any? = null
    private var closed = false
    private var resumeSync: Job? = null
    private val pending = ArrayDeque<PendingEvent>()
    private val activityPending = ArrayDeque<ActivityEvent>()
    private var analyticsEnabled = false
    private var attributionEnabled = false
    private var frameworkNavigationActive = false
    private var collectionEpoch = 0L
    private var attributionEpoch = 0L
    private var collectionJob: Job? = null
    private var lastActivity = java.lang.ref.WeakReference<Activity>(null)
    private val lifecycle = PushLifecycle { activity ->
        synchronized(lock) {
            if (!closed && configuration != null) {
                if (analyticsEnabled && activity !is CekatNotificationPermissionActivity && configuration?.automaticPageTrackingEnabled == true && !frameworkNavigationActive && lastActivity.get() !== activity) {
                    val name = activity.javaClass.simpleName
                    if (name.isNotBlank() && name.toByteArray(Charsets.UTF_8).size <= 200) {
                        lastActivity = java.lang.ref.WeakReference(activity)
                        enqueueActivityLocked("mobile_page_view", name, emptyMap())
                    }
                }
                if (resumeSync?.isActive != true) resumeSync = scope.launch { refresh() }
            }
        }
    }
    private sealed interface IdentitySource {
        data class Asserted(val identity: PushIdentity) : IdentitySource
        data class Signed(val provider: IdentityTokenProvider, val identifier: String) : IdentitySource
    }
    private class Session(val generation: Long, val source: IdentitySource?, val job: Job) {
        var deletingForLogout = false
        var fingerprint: String? = null
        var signedIdentifier: String? = null
        var nonce: String? = null
        var bearer: String? = null
        var consent: Boolean? = null
        var expiresAt: Instant = Instant.MIN
        /** The server reported this installation contact-bound; anonymous renewal cannot succeed until identify. */
        var identityPending = false
    }
    private data class PendingEvent(val type: String, val metadata: Map<String, String>, val fingerprint: String,
        val nonce: String, val localId: String?, val eventId: String = UUID.randomUUID().toString(),
        val occurredAt: String, val queuedAt: Instant)
    private data class ActivityEvent(val id: String, val generation: Long, val installationId: String,
        val name: String, val page: String?, val properties: Map<String, String>, val occurredAt: Instant)
    /**
     * A collection request whose consent or epoch changed while it was pending. The toggle that changed it
     * schedules its own follow-up, so this is not a failure of the surrounding operation.
     */
    private class RequestSuperseded : CancellationException("request superseded")
    /**
     * The installation is bound to a contact (`409 installation_identified`) but this session has no identity yet,
     * as on a relaunch before [identify]. Push and analytics resume once [identify] supplies the identity.
     */
    private class IdentityPending : Exception("identity pending")

    override fun state(): StateFlow<PushState> = mutableState.asStateFlow()
    override fun notificationOpens(): Flow<NotificationOpen> = opens.asSharedFlow()
    override suspend fun initialize(config: PushClientConfiguration): PushState {
        val local = initializeLocally(config)
        return if (local.initialization == InitializationStatus.READY) refresh() else local
    }

    /** Local readiness precedes network enrollment so adapters can safely consume startup intents. */
    internal fun initializeLocally(config: PushClientConfiguration, resume: Boolean = true): PushState {
        synchronized(lock) {
            check(!closed) { "client is closed" }
            try {
                val firstInitialize = configuration == null
                notifications.validate(config)
                val previous = configuration ?: storage.configuration()
                if (previous != null && (previous.baseUrl != config.baseUrl || previous.appKey != config.appKey)) {
                    invalidateSession(); pending.clear(); activityPending.clear(); storage.rotateInstallation(); notifications.clearDisplayed(); appId = null
                }
                if (previous != null && previous.sdkKey != config.sdkKey) {
                    invalidateSession(); pending.clear(); activityPending.clear(); appId = null
                }
                notifications.setMessagingServiceEnabled(config.pushEnabled)
                if (config.pushEnabled) notifications.createChannels(config)
                val effective = if (previous != null && previous.baseUrl == config.baseUrl && previous.appKey == config.appKey && previous.sdkKey == config.sdkKey)
                    config.copy(analyticsEnabled = config.analyticsEnabled && previous.analyticsEnabled,
                        attributionEnabled = config.attributionEnabled && previous.attributionEnabled) else config
                if (previous != null && previous.analyticsEnabled != effective.analyticsEnabled) storage.consentDirty = true
                storage.saveConfiguration(effective)
                configuration = effective
                analyticsEnabled = effective.analyticsEnabled
                attributionEnabled = effective.attributionEnabled
                collectionEpoch++; attributionEpoch++
                if (!analyticsEnabled) { activityPending.clear(); lastActivity.clear() }
                if (resume) storage.notificationsDisabled = false
                val disabled = storage.notificationsDisabled
                if (session == null) session = newSession(null)
                mutableState.value = mutableState.value.copy(initialization = InitializationStatus.READY,
                    installationId = if (disabled) null else storage.installationId, preferenceVersion = storage.preferenceVersion,
                    association = if (disabled) AssociationStatus.UNREGISTERED
                        else if (mutableState.value.association == AssociationStatus.UNREGISTERED) AssociationStatus.ANONYMOUS
                        else mutableState.value.association,
                    sync = if (disabled) SyncStatus.IDLE else mutableState.value.sync,
                    provider = if (disabled || !effective.pushEnabled) ProviderStatus.UNAVAILABLE else mutableState.value.provider,
                    capabilities = notifications.capabilities(config, storage.permissionPrompted), error = null)
                application.unregisterActivityLifecycleCallbacks(lifecycle)
                application.registerActivityLifecycleCallbacks(lifecycle)
                if (firstInitialize && analyticsEnabled && config.automaticPageTrackingEnabled && !frameworkNavigationActive) {
                    CekatActivityTracker.current()?.takeUnless { it is CekatNotificationPermissionActivity }?.let { activity ->
                        val name = activity.javaClass.simpleName
                        if (name.isNotBlank() && name.toByteArray(Charsets.UTF_8).size <= 200) {
                            lastActivity = java.lang.ref.WeakReference(activity)
                            enqueueActivityLocked("mobile_page_view", name, emptyMap())
                        }
                    }
                }
                PushRuntimeBridge.attach(this)
            } catch (_: Exception) {
                mutableState.value = mutableState.value.copy(initialization = InitializationStatus.FAILED,
                    error = PushError(PushErrorCode.CONFIGURATION, "initialize"))
                return mutableState.value
            }
        }
        return mutableState.value
    }
    override suspend fun identify(identity: PushIdentity): PushState {
        identity.body()
        return identifySource(IdentitySource.Asserted(identity))
    }
    override suspend fun identify(tokenProvider: IdentityTokenProvider): PushState {
        val identifier = tokenProvider.identityIdentifier
        require(identifier.isNotBlank()) { "identity identifier is required" }
        return identifySource(IdentitySource.Signed(tokenProvider, identifier))
    }
    private fun attributionFingerprint(source: IdentitySource?): String = when (source) {
        null -> "anonymous"
        is IdentitySource.Asserted -> identityFingerprint(source.identity.email, source.identity.phone)
        is IdentitySource.Signed -> localFingerprint("signed\u0000${source.identifier}")
    }
    private fun transitionAttributionOwner(config: PushClientConfiguration, next: String?) {
        if (storage.attributionRecorded(config)) return
        val owner = storage.attributionOwner(config) ?: return
        when {
            next == null -> storage.abandonAttribution(config)
            owner == next -> Unit
            owner == "anonymous" -> storage.setAttributionOwner(config, next)
            else -> storage.abandonAttribution(config)
        }
    }
    private suspend fun identifySource(source: IdentitySource): PushState {
        val next = synchronized(lock) {
            checkReady()
            transitionAttributionOwner(configuration!!, attributionFingerprint(source))
            storage.notificationsDisabled = false
            invalidateSession()
            activityPending.clear()
            newSession(source).also {
                session = it
                mutableState.value = mutableState.value.copy(association = AssociationStatus.REGISTERING, sync = SyncStatus.IDLE, error = null)
            }
        }
        return sync(next)
    }
    override suspend fun refresh(): PushState {
        val current = synchronized(lock) {
            if (closed || configuration == null) return mutableState.value
            if (!pushActiveLocked() && !analyticsEnabled && !attributionEnabled && !storage.consentDirty &&
                session?.consent == false) return mutableState.value
            session ?: return mutableState.value
        }
        return sync(current)
    }
    private suspend fun sync(current: Session): PushState {
        var collect = false
        operation(current, "registration") {
            checkSignedIdentity(current)
            val config = config(current)
            loadConfiguration(current, config)
            var collectionFailure: PushError? = null
            var pushSynced = false
            val collecting = synchronized(lock) {
                analyticsEnabled || attributionEnabled || storage.consentDirty || current.consent != false && sessionValid(current)
            }
            if (collecting) {
                try {
                    if (!sessionValid(current)) pushSynced = renew(current, config, cachedPushBody(current, config))
                    try { syncAnalyticsConsent(current) }
                    catch (_: RequestSuperseded) { currentCoroutineContext().ensureActive() }
                    catch (error: CancellationException) { throw error } catch (error: IdentityPending) { throw error } catch (error: Exception) {
                        collectionFailure = (error as? PushFailure)?.pushError ?: PushError(PushErrorCode.NETWORK, "analytics_consent")
                    }
                } catch (error: CancellationException) { throw error }
                catch (error: IdentityPending) { throw error }
                catch (error: Exception) { collectionFailure = (error as? PushFailure)?.pushError ?: PushError(PushErrorCode.NETWORK, "analytics_registration") }
                // Activity and attribution run after this operation, so they never use up the registration timeout.
                collect = sessionValid(current)
            }
            if (config.pushEnabled && !storage.notificationsDisabled && !pushSynced) {
                val push = pushBody(current, config)
                if (!sessionValid(current)) renew(current, config, push) else {
                    val response = sessionRequest(current, "PUT", "/installations/${storage.installationId}", push.toString(), "refresh", 200)
                    successData(response, "refresh")
                }
            }
            synchronized(lock) {
                ensureCurrent(current)
                mutableState.value = mutableState.value.copy(installationId = if (storage.notificationsDisabled) null else storage.installationId, appId = appId,
                    preferenceVersion = storage.preferenceVersion, provider = if (!pushActiveLocked()) ProviderStatus.UNAVAILABLE else ProviderStatus.READY,
                    association = if (storage.notificationsDisabled) AssociationStatus.UNREGISTERED else if (current.source == null) AssociationStatus.ANONYMOUS else AssociationStatus.IDENTIFIED,
                    sync = if (collectionFailure == null) SyncStatus.SYNCED else SyncStatus.FAILED,
                    capabilities = notifications.capabilities(config, storage.permissionPrompted), error = collectionFailure)
            }
            flushPending(current)
        }
        if (collect) scheduleCollection(current)
        return mutableState.value
    }
    /**
     * Delivers queued activity and Play referrer attribution after registration, each under its own budget.
     * Failures stay silent; both retry on the next refresh. At most one collection pass runs per client.
     */
    private fun scheduleCollection(current: Session) {
        val job = synchronized(lock) {
            if (!isCurrent(current) || collectionJob?.isActive == true || !analyticsEnabled && !attributionEnabled) return
            scope.launch(current.job, start = CoroutineStart.LAZY) {
                if (synchronized(lock) { analyticsEnabled }) collection(current) { flushActivity(current) }
                if (synchronized(lock) { attributionEnabled }) deliverAttribution(current)
            }.also { collectionJob = it }
        }
        job.start()
    }
    private suspend fun collection(current: Session, block: suspend () -> Unit) {
        try { inSession(current) { syncMutex.withLock { withTimeout(18_000) { block() } } } }
        catch (_: CancellationException) { currentCoroutineContext().ensureActive() }
        catch (_: Exception) { }
    }
    private suspend fun loadConfiguration(current: Session, config: PushClientConfiguration) {
        if (synchronized(lock) { appId != null }) return
        val response = request(current, "GET", "${apiRoot(config)}/${config.appKey}/config", sdkHeaders(config), null, "config", setOf(200))
        val data = successData(response, "config")
        val id = validUuid(data.getString("app_id"))
        require(data.getInt("sdk_key_version") > 0)
        require(data.optString("android_application_id") == config.applicationId) { "server application ID mismatch" }
        synchronized(lock) { ensureCurrent(current); appId = id; mutableState.value = mutableState.value.copy(appId = id) }
    }
    private suspend fun pushBody(current: Session, config: PushClientConfiguration): JSONObject {
        val token = synchronized(lock) { ensureCurrent(current); providerToken } ?: fetchProviderToken(current)
        val capabilities = notifications.capabilities(config, storage.permissionPrompted)
        val packageInfo = context.packageManager.getPackageInfo(context.packageName, 0)
        val applicationVersion = packageInfo.versionName?.takeIf { it.isNotBlank() } ?: PackageInfoCompat.getLongVersionCode(packageInfo).toString()
        val osVersion = Build.VERSION.RELEASE.takeIf { it.isNotBlank() } ?: Build.VERSION.SDK_INT.toString()
        return JSONObject().put("platform", "android").put("token", token)
            .put("application_version", utf8Bounded(applicationVersion, 100)).put("sdk_version", BuildConfig.SDK_VERSION)
            .put("os_version", utf8Bounded(osVersion, 100)).put("locale", utf8Bounded(Locale.getDefault().toLanguageTag(), 35))
            .put("timezone", utf8Bounded(TimeZone.getDefault().id, 100))
            .put("os_authorization", capabilities.authorization.name.lowercase(Locale.ROOT))
            .put("display_capability", capabilities.displayCapability.name.lowercase(Locale.ROOT))
            .put("channel_states", JSONObject(capabilities.channelStates.mapValues { it.value.name.lowercase(Locale.ROOT) }))
            .apply { if (!config.disableTrackDeviceInfo) addDeviceInfo(context, this) }
    }
    /** The push body when a token is already known, without waiting for the provider; otherwise null. */
    private suspend fun cachedPushBody(current: Session, config: PushClientConfiguration): JSONObject? {
        if (!config.pushEnabled || storage.notificationsDisabled || synchronized(lock) { ensureCurrent(current); providerToken } == null) return null
        return pushBody(current, config)
    }
    private suspend fun fetchProviderToken(current: Session): String {
        synchronized(lock) { ensureCurrent(current); mutableState.value = mutableState.value.copy(provider = ProviderStatus.FETCHING) }
        try {
            val token = withTimeout(8_000) { tokenSource.token() }
            require(token.isNotEmpty() && token.toByteArray(Charsets.UTF_8).size <= 8192)
            return synchronized(lock) {
                ensureCurrent(current)
                val latest = providerToken ?: token.also { providerToken = it }
                mutableState.value = mutableState.value.copy(provider = ProviderStatus.READY)
                latest
            }
        } catch (error: CancellationException) {
            if (error !is TimeoutCancellationException || !currentCoroutineContext().isActive) throw error
            synchronized(lock) { if (isCurrent(current)) mutableState.value = mutableState.value.copy(provider = ProviderStatus.FAILED) }
            throw PushFailure(PushError(PushErrorCode.PROVIDER, "get_token_timeout"))
        } catch (_: Exception) {
            synchronized(lock) { if (isCurrent(current)) mutableState.value = mutableState.value.copy(provider = ProviderStatus.FAILED) }
            throw PushFailure(PushError(PushErrorCode.PROVIDER, "get_token"))
        }
    }
    private fun sdkHeaders(config: PushClientConfiguration, secret: String? = null): Map<String, String> =
        buildMap { put("X-Cekat-SDK-Key", config.sdkKey); secret?.let { put("X-Cekat-Installation-Secret", it) } }
    /**
     * Registers or renews the installation, then binds identity if one is set. [push] is included when the
     * device already has a token, so a renewal also refreshes push in the same request; without it the
     * server creates or renews the installation without touching its token. Returns whether push was sent.
     *
     * The request is never abandoned when consent changes mid-flight: the consent value actually sent is
     * recorded, so a later [syncAnalyticsConsent] sends the newer value. Every caller holds [syncMutex].
     */
    private suspend fun renew(current: Session, config: PushClientConfiguration, push: JSONObject?): Boolean {
        val consent = synchronized(lock) { ensureCurrent(current); analyticsEnabled }
        val registrationOperation = if (push == null) "analytics_registration" else "registration"
        var secret = storage.installationSecret
        if (current.source == null || secret == null) {
            if (current.source == null && current.identityPending) throw IdentityPending()
            val registration = JSONObject().put("installation_id", storage.installationId).put("analytics_enabled", consent)
            if (push != null && current.source == null) registration.put("push", push)
            val response = request(current, "POST", "${apiRoot(config)}/${config.appKey}/installations",
                sdkHeaders(config, secret), registration.toString(), registrationOperation, setOf(200, 201, 409),
                allowSecretReset = true, allowMissingInstallation = true)
            if (installationLost(response)) { resetInstallation(current); return renew(current, config, push) }
            if (response.status == 409) {
                if (current.source != null || responseCode(response) != "installation_identified")
                    throw httpFailure(response.status, registrationOperation, response.body)
                synchronized(lock) { ensureCurrent(current); current.identityPending = true }
                throw IdentityPending()
            }
            applySession(current, response, requireSecret = secret == null)
            recordConsent(current, consent)
            secret = storage.installationSecret
            if (current.source == null) { bindIdentity(current, "anonymous"); return push != null }
        }
        val source = current.source ?: return false
        val body = JSONObject().put("installation_id", storage.installationId).put("analytics_enabled", consent)
        if (push != null) body.put("push", push)
        when (source) {
            is IdentitySource.Asserted -> { bindIdentity(current, identityFingerprint(source.identity.email, source.identity.phone)); body.put("identity", source.identity.body()) }
            is IdentitySource.Signed -> body.put("identity_token", signedToken(current, source, force = false))
        }
        val url = "${apiRoot(config)}/${config.appKey}/installations/${storage.installationId}/identity"
        var response = request(current, "POST", url, sdkHeaders(config, secret), body.toString(), "identity", setOf(201),
            allowIdentityRetry = source is IdentitySource.Signed, allowSecretReset = true, allowMissingInstallation = true)
        if (installationLost(response)) { resetInstallation(current); return renew(current, config, push) }
        if (response.status == 401 && responseCode(response) == "identity_token_invalid" && source is IdentitySource.Signed) {
            body.put("identity_token", signedToken(current, source, force = true))
            response = request(current, "POST", url, sdkHeaders(config, secret), body.toString(), "identity", setOf(201))
        }
        applySession(current, response, requireSecret = false)
        recordConsent(current, consent)
        return push != null
    }
    private fun installationLost(response: PushHttpResponse) =
        response.status == 401 && responseCode(response) == "installation_secret_invalid" ||
            response.status == 404 && responseCode(response) == "installation_not_found"
    private fun resetInstallation(current: Session) = synchronized(lock) {
        ensureCurrent(current); storage.rotateInstallation(); pending.clear(); activityPending.clear(); notifications.clearDisplayed(); current.bearer = null
    }
    /** Records the consent the server acknowledged; the dirty flag clears only once it matches the local setting. */
    private fun recordConsent(current: Session, consent: Boolean) = synchronized(lock) {
        ensureCurrent(current)
        current.consent = consent
        if (consent == analyticsEnabled && storage.consentDirty) storage.consentDirty = false
    }
    /**
     * The push body a renewal should carry: none while notifications are unregistered, and only an already
     * known token while analytics or attribution need the session, so they never wait on the provider.
     */
    private suspend fun renewalPush(current: Session, config: PushClientConfiguration): JSONObject? = when {
        !config.pushEnabled || storage.notificationsDisabled -> null
        synchronized(lock) { analyticsEnabled || attributionEnabled } -> cachedPushBody(current, config)
        else -> pushBody(current, config)
    }
    /** [suffix] is rebuilt for each attempt, since a renewal may rotate the installation ID it contains. */
    private suspend fun analyticsRequest(current: Session, suffix: () -> String, body: String?, operation: String,
        statuses: Set<Int>, isRequestCurrent: () -> Boolean = { true }, method: String = "POST"): PushHttpResponse {
        val config = config(current)
        loadConfiguration(current, config)
        if (!sessionValid(current)) renew(current, config, null)
        synchronized(lock) { ensureCurrent(current); if (!isRequestCurrent()) throw RequestSuperseded() }
        fun url() = "${apiRoot(config)}/${synchronized(lock) { ensureCurrent(current); appId!! }}${suffix()}"
        var response = request(current, method, url(), mapOf("Authorization" to "Bearer ${current.bearer!!}"), body,
            operation, statuses, allowSessionRenewal = true, isRequestCurrent = isRequestCurrent)
        if (response.status == 401 || response.status == 404 && responseCode(response) == "installation_not_found") {
            synchronized(lock) { ensureCurrent(current); if (!isRequestCurrent()) throw RequestSuperseded(); current.bearer = null }
            renew(current, config, null)
            synchronized(lock) { ensureCurrent(current); if (!isRequestCurrent()) throw RequestSuperseded() }
            response = request(current, method, url(), mapOf("Authorization" to "Bearer ${current.bearer!!}"), body,
                operation, statuses, isRequestCurrent = isRequestCurrent)
        }
        return response
    }
    private suspend fun syncAnalyticsConsent(current: Session) {
        val pair = synchronized(lock) {
            ensureCurrent(current)
            if (current.consent == analyticsEnabled) { if (storage.consentDirty) storage.consentDirty = false; return }
            analyticsEnabled to collectionEpoch
        }
        val currentConsent = { synchronized(lock) { collectionEpoch == pair.second && analyticsEnabled == pair.first } }
        analyticsRequest(current, { "/installations/${storage.installationId}/consent" },
            JSONObject().put("analytics_enabled", pair.first).toString(), "analytics_consent", setOf(204), currentConsent, method = "PUT")
        synchronized(lock) { ensureCurrent(current); if (currentConsent()) recordConsent(current, pair.first) }
    }

    private fun enqueueActivityLocked(name: String, page: String?, properties: Map<String, String>) {
        if (!analyticsEnabled || closed) return
        val current = session ?: return
        if (activityPending.size >= 100) activityPending.removeFirst()
        activityPending.addLast(ActivityEvent(UUID.randomUUID().toString(), current.generation, storage.installationId,
            name, page, properties.toMap(), clock.instant()))
    }
    override suspend fun trackEvent(eventName: String, properties: Map<String, String>) {
        require(eventName.matches(Regex("[A-Za-z0-9][A-Za-z0-9_.-]{0,199}")) && eventName !in setOf("mobile_installation_linked", "mobile_page_view"))
        require(properties.size <= 32 && properties.all { (key, value) ->
            key.isNotEmpty() && key !in setOf("mobile.page_name", "mobile.identity_trust") && key.none { Character.isISOControl(it) } && Charsets.UTF_8.newEncoder().canEncode(key) &&
                key.toByteArray(Charsets.UTF_8).size <= 100 && Charsets.UTF_8.newEncoder().canEncode(value) && value.toByteArray(Charsets.UTF_8).size <= 1000
        })
        val current = synchronized(lock) { checkReady(); enqueueActivityLocked(eventName, null, properties); session }
        if (current != null) scope.launch(current.job) { deliverActivity(current) }
    }
    override suspend fun trackPage(pageName: String) {
        require(pageName.isNotBlank() && Charsets.UTF_8.newEncoder().canEncode(pageName) && pageName.toByteArray(Charsets.UTF_8).size <= 200)
        val current = synchronized(lock) { checkReady(); enqueueActivityLocked("mobile_page_view", pageName, emptyMap()); session }
        if (current != null) scope.launch(current.job) { deliverActivity(current) }
    }
    private suspend fun deliverActivity(current: Session) {
        operation(current, "activity", markSync = false) { flushActivity(current) }
    }
    private suspend fun flushActivity(current: Session) {
        syncAnalyticsConsent(current)
        while (true) {
            val pair = synchronized(lock) {
                ensureCurrent(current)
                activityPending.removeAll { it.generation != current.generation || it.installationId != storage.installationId ||
                    it.occurredAt.plusSeconds(24 * 60 * 60).isBefore(clock.instant()) }
                if (!analyticsEnabled || activityPending.isEmpty()) return
                activityPending.first() to collectionEpoch
            }
            val item = pair.first
            val enabled = { synchronized(lock) { analyticsEnabled && collectionEpoch == pair.second && activityPending.any { it.id == item.id } } }
            val config = config(current)
            val device = trackedDeviceId(config)
            val body = JSONObject().put("event_id", item.id).put("event_name", item.name)
                .put("occurred_at", item.occurredAt.toString()).put("client_installation_id", item.installationId)
                .put("device_id", device ?: JSONObject.NULL).put("properties", JSONObject(item.properties))
            item.page?.let { body.put("page_name", it) }
            try {
                analyticsRequest(current, { "/activity-events" }, body.toString(), "activity", setOf(202), enabled)
                synchronized(lock) { if (isCurrent(current)) activityPending.removeAll { it.id == item.id } }
            } catch (error: PushFailure) {
                if (!error.retryable) synchronized(lock) { if (isCurrent(current)) activityPending.removeAll { it.id == item.id } }
                throw error
            }
        }
    }
    override suspend fun setAnalyticsEnabled(enabled: Boolean) {
        val current = synchronized(lock) {
            checkReady(); analyticsEnabled = enabled; collectionEpoch++
            if (!enabled) { activityPending.clear(); lastActivity.clear() }
            session?.consent = null
            // Persisted before any request, so a failed or interrupted update is retried on a later launch.
            storage.consentDirty = true
            configuration = configuration!!.copy(analyticsEnabled = enabled)
            storage.saveConfiguration(configuration!!)
            session ?: throw IllegalStateException("session unavailable")
        }
        try {
            inSession(current) { syncMutex.withLock { withTimeout(18_000) { syncAnalyticsConsent(current) } } }
        } catch (error: RequestSuperseded) {
            // A newer setAnalyticsEnabled call owns the update now.
            currentCoroutineContext().ensureActive()
            return
        } catch (error: IdentityPending) {
            // Consent stays dirty and is sent by the registration that identify() runs.
            return
        } catch (error: CancellationException) { throw error }
        catch (error: Exception) {
            synchronized(lock) { if (isCurrent(current)) mutableState.value = mutableState.value.copy(sync = SyncStatus.FAILED,
                error = (error as? PushFailure)?.pushError?.copy(operation = "analytics_consent") ?: PushError(PushErrorCode.NETWORK, "analytics_consent")) }
            throw error
        }
        synchronized(lock) { if (isCurrent(current) && mutableState.value.error?.operation == "analytics_consent")
            mutableState.value = mutableState.value.copy(sync = SyncStatus.SYNCED, error = null) }
        if (enabled) scope.launch(current.job) { deliverActivity(current) }
    }
    override suspend fun setAttributionEnabled(enabled: Boolean) {
        val current = synchronized(lock) {
            checkReady(); attributionEnabled = enabled; attributionEpoch++
            configuration = configuration!!.copy(attributionEnabled = enabled); storage.saveConfiguration(configuration!!)
            session
        }
        if (enabled && current != null) scope.launch(current.job) { refresh() }
    }
    override suspend fun setFrameworkNavigationActive(active: Boolean) { setFrameworkNavigationActiveNow(active) }
    internal fun setFrameworkNavigationActiveNow(active: Boolean) { synchronized(lock) {
        if (frameworkNavigationActive != active) lastActivity.clear()
        frameworkNavigationActive = active
    } }

    /** Reads the Play referrer without holding [syncMutex], then submits it as a separate short operation. */
    private suspend fun deliverAttribution(current: Session) {
        try {
            inSession(current) {
                val config = config(current)
                val (epoch, payload) = captureReferrer(current, config) ?: return@inSession
                syncMutex.withLock { withTimeout(18_000) { submitAttribution(current, config, epoch, payload) } }
            }
        } catch (_: CancellationException) { currentCoroutineContext().ensureActive() }
        catch (_: Exception) { }
    }
    private suspend fun captureReferrer(current: Session, config: PushClientConfiguration): Pair<Long, JSONObject>? {
        val epoch = synchronized(lock) {
            ensureCurrent(current)
            if (!attributionEnabled || storage.attributionRecorded(config)) return null
            val owner = storage.attributionOwner(config)
            val intended = current.source?.let(::attributionFingerprint) ?: storage.fingerprint ?: "anonymous"
            if (owner == null) storage.setAttributionOwner(config, intended)
            else if (owner != intended) {
                transitionAttributionOwner(config, intended)
                if (storage.attributionRecorded(config)) return null
            }
            attributionEpoch
        }
        var result: ReferrerResult = ReferrerResult.Retry
        for (attempt in 0..2) {
            result = withTimeoutOrNull(4_000) { referrerSource.capture() } ?: ReferrerResult.Retry
            if (result != ReferrerResult.Retry) break
            if (attempt < 2) delay(if (attempt == 0) 250 else 1000)
            synchronized(lock) { ensureCurrent(current); if (!attributionEnabled || attributionEpoch != epoch) return null }
        }
        val payload = when (result) {
            is ReferrerResult.Captured -> result.payload
            is ReferrerResult.Terminal -> JSONObject().put("status", result.status).put("error_code", result.code)
            ReferrerResult.Retry -> return null
        }
        return epoch to payload
    }
    /**
     * The device ID sent with activity and attribution, read at send time. Track derives the visitor from it
     * when present, so every analytics request must send the same value to share one visitor.
     */
    private fun trackedDeviceId(config: PushClientConfiguration): String? = if (config.disableTrackDeviceInfo) null else try {
        Settings.Secure.getString(context.contentResolver, Settings.Secure.ANDROID_ID)?.takeIf {
            it.isNotBlank() && Charsets.UTF_8.newEncoder().canEncode(it) && it.toByteArray(Charsets.UTF_8).size <= 100
        }
    } catch (_: Exception) { null }
    private suspend fun submitAttribution(current: Session, config: PushClientConfiguration, epoch: Long, payload: JSONObject) {
        val enabled = { synchronized(lock) { attributionEnabled && attributionEpoch == epoch && !storage.attributionRecorded(config) } }
        if (!synchronized(lock) { ensureCurrent(current); enabled() }) return
        val body = JSONObject().put("event_id", UUID.randomUUID().toString()).put("app_install_id", storage.appInstallId)
            .put("source_type", "play_referrer").put("captured_at", clock.instant().toString()).put("payload", payload)
            .put("device_id", trackedDeviceId(config) ?: JSONObject.NULL)
        val response = analyticsRequest(current, { "/attributions" }, body.toString(), "attribution", setOf(200, 202), enabled)
        val data = successData(response, "attribution")
        require(data.optString("state") in setOf("recorded", "already_recorded"))
        synchronized(lock) { if (isCurrent(current) && enabled()) storage.markAttributionRecorded(config) }
    }
    private fun applySession(current: Session, response: PushHttpResponse, requireSecret: Boolean) {
        try {
            val data = successData(response, "session")
            require(data.getString("state") == "registered" && validUuid(data.getString("installation_id")) == storage.installationId)
            require(data.getLong("expires_in_seconds") == 900L)
            val bearer = data.getString("installation_session")
            require(bearer.isNotBlank())
            val secret = if (data.has("installation_secret")) data.getString("installation_secret") else null
            require(!requireSecret || !secret.isNullOrBlank())
            synchronized(lock) {
                ensureCurrent(current)
                secret?.let { require(it.isNotBlank()); storage.installationSecret = it }
                current.bearer = bearer; current.expiresAt = clock.instant().plusSeconds(900)
            }
        } catch (error: CancellationException) { throw error }
        catch (error: PushFailure) { throw error }
        catch (_: Exception) { throw PushFailure(PushError(PushErrorCode.INVALID_RESPONSE, "session", response.status)) }
    }
    private suspend fun signedToken(current: Session, source: IdentitySource.Signed, force: Boolean): String {
        checkSignedIdentity(current)
        val token = try {
            if (force) {
                source.provider.invalidateIdentityToken()
                checkSignedIdentity(current)
            }
            source.provider.identityToken()
        } catch (error: CancellationException) { throw error }
        catch (error: PushFailure) { throw error }
        catch (_: Exception) { throw PushFailure(PushError(PushErrorCode.AUTHENTICATION, "identity_token")) }
        require(token.isNotBlank() && token.none { it == '\r' || it == '\n' })
        checkSignedIdentity(current)
        return token
    }
    private fun checkSignedIdentity(current: Session) {
        val signed = current.source as? IdentitySource.Signed ?: return
        if (signed.provider.identityIdentifier != signed.identifier) {
            synchronized(lock) {
                ensureCurrent(current)
                transitionAttributionOwner(configuration!!, null)
                pending.clear(); activityPending.clear(); notifications.clearDisplayed()
                mutableState.value = mutableState.value.copy(association = AssociationStatus.FAILED, sync = SyncStatus.FAILED,
                    error = PushError(PushErrorCode.AUTHENTICATION, "identity_changed"))
                if (!current.deletingForLogout) invalidateSession()
            }
            throw PushFailure(PushError(PushErrorCode.AUTHENTICATION, "identity_changed"))
        }
        if (current.signedIdentifier == null) {
            bindIdentity(current, localFingerprint("signed\u0000${signed.identifier}"))
            current.signedIdentifier = signed.identifier
        }
    }
    private fun bindIdentity(current: Session, fingerprint: String) = synchronized(lock) {
        ensureCurrent(current)
        if (current.fingerprint != null && current.fingerprint != fingerprint) {
            transitionAttributionOwner(configuration!!, null)
            pending.clear(); activityPending.clear(); notifications.clearDisplayed(); current.bearer = null
            mutableState.value = mutableState.value.copy(association = AssociationStatus.FAILED, sync = SyncStatus.FAILED,
                error = PushError(PushErrorCode.AUTHENTICATION, "identity_changed"))
            if (!current.deletingForLogout) invalidateSession()
            throw PushFailure(PushError(PushErrorCode.AUTHENTICATION, "identity_changed"))
        }
        if (storage.fingerprint != fingerprint) { pending.clear(); notifications.clearDisplayed(); storage.bindIdentity(fingerprint) }
        current.fingerprint = fingerprint; current.nonce = storage.nonce
        mutableState.value = mutableState.value.copy(preferenceVersion = storage.preferenceVersion)
    }
    private fun sessionValid(current: Session): Boolean = current.bearer != null && current.expiresAt.isAfter(clock.instant().plusSeconds(30))
    private suspend fun sessionRequest(current: Session, method: String, suffix: String, body: String?, operation: String, status: Int,
        isRequestCurrent: () -> Boolean = { true }): PushHttpResponse {
        val config = config(current)
        checkSignedIdentity(current)
        loadConfiguration(current, config)
        if (!sessionValid(current)) renew(current, config, renewalPush(current, config))
        fun url(): String = "${apiRoot(config)}/${synchronized(lock) { ensureCurrent(current); appId!! }}" +
            if (suffix.startsWith("/installations/")) "/installations/${storage.installationId}" else suffix
        var response = request(current, method, url(), mapOf("Authorization" to "Bearer ${current.bearer!!}"), body, operation, setOf(status),
            allowSessionRenewal = true, isRequestCurrent = isRequestCurrent)
        if (response.status == 401 || (response.status == 404 && responseCode(response) == "installation_not_found") ||
            (response.status == 400 && responseCode(response) == "invalid_request" && operation == "refresh")) {
            synchronized(lock) { ensureCurrent(current); if (!isRequestCurrent()) throw RequestSuperseded() }
            current.bearer = null
            renew(current, config, renewalPush(current, config))
            if (operation == "preferences") synchronized(lock) {
                ensureCurrent(current)
                if (!isRequestCurrent()) throw RequestSuperseded()
                val version = JSONObject(body!!).getLong("version")
                storage.retainPreferenceVersion(version)
                mutableState.value = mutableState.value.copy(preferenceVersion = storage.preferenceVersion)
            }
            response = request(current, method, url(), mapOf("Authorization" to "Bearer ${current.bearer!!}"), body, operation, setOf(status),
                isRequestCurrent = isRequestCurrent)
        }
        return response
    }
    override suspend fun setPreferences(categories: Map<String, Boolean>): PushState {
        require(categories.size <= 32) { "at most 32 preference categories" }
        val snapshot = categories.toMap()
        val token = Any()
        val current = synchronized(lock) { checkReady(); (session ?: return mutableState.value).also { preferenceOperation = token } }
        val isLatest = { synchronized(lock) { preferenceOperation === token } }
        operation(current, "preferences", isOperationCurrent = isLatest) {
            val config = config(current)
            loadConfiguration(current, config)
            if (!sessionValid(current)) renew(current, config, renewalPush(current, config))
            var afterConflict = false
            while (true) {
                val version = synchronized(lock) {
                    ensureCurrent(current)
                    if (!isLatest()) return@operation
                    if (storage.preferenceVersion >= MAX_PREFERENCE_VERSION) {
                        throw PushFailure(PushError(PushErrorCode.CONFLICT, "preference_version_exhausted"))
                    }
                    storage.nextPreferenceVersion(afterConflict).also {
                        mutableState.value = mutableState.value.copy(preferenceVersion = it)
                    }
                }
                try {
                    val response = sessionRequest(current, "PUT", "/preferences", JSONObject().put("version", version)
                        .put("categories", JSONObject(snapshot)).toString(), "preferences", 200,
                        isRequestCurrent = isLatest)
                    require(successData(response, "preferences").getLong("version") == version)
                    break
                } catch (error: PushFailure) {
                    if (!isStalePreferenceFailure(error) || version == MAX_PREFERENCE_VERSION) throw error
                    afterConflict = true
                }
            }
        }
        return mutableState.value
    }
    override suspend fun reportAction(metadata: Map<String, String>) {
        require(metadata.size <= 16) { "at most 16 event metadata fields" }
        val current = synchronized(lock) { checkReady(); session } ?: return
        val item = synchronized(lock) {
            val fingerprint = current.fingerprint ?: storage.fingerprint ?: return
            val event = PendingEvent("notification_actioned", metadata.toMap(), fingerprint, current.nonce ?: storage.nonce,
                null, occurredAt = clock.instant().toString(), queuedAt = clock.instant())
            if (current.fingerprint != fingerprint || current.bearer == null) { enqueue(event); return }
            event
        }
        reportEvent(current, item)
    }
    override suspend fun unregister(): PushState {
        val current = synchronized(lock) { checkReady(); session } ?: return mutableState.value
        var deleted = false
        operation(current, "unregister") {
            val config = config(current)
            loadConfiguration(current, config)
            if (!sessionValid(current)) renew(current, config, renewalPush(current, config))
            sessionRequest(current, "DELETE", "/installations/${storage.installationId}", null, "unregister", 204)
            deleted = true
        }
        synchronized(lock) {
            if (deleted && isCurrent(current)) {
                storage.notificationsDisabled = true
                pending.clear(); notifications.clearDisplayed()
                mutableState.value = mutableState.value.copy(installationId = null,
                    association = AssociationStatus.UNREGISTERED, sync = SyncStatus.IDLE, error = null)
            }
        }
        return mutableState.value
    }
    override suspend fun logout(): PushState {
        val deleting = synchronized(lock) {
            checkReady()
            transitionAttributionOwner(configuration!!, null)
            val old = session
            invalidateSession(); pending.clear(); activityPending.clear(); notifications.clearDisplayed()
            newSession(old?.source).also {
                it.deletingForLogout = true
                it.signedIdentifier = old?.signedIdentifier
                it.bearer = old?.bearer; it.expiresAt = old?.expiresAt ?: Instant.MIN
                it.fingerprint = old?.fingerprint; it.nonce = old?.nonce
                it.identityPending = old?.identityPending == true
                session = it
            }
        }
        var logoutError: PushError? = null
        var callerCancellation: CancellationException? = null
        try {
            inSession(deleting) { syncMutex.withLock { withTimeout(18_000) {
                if (storage.installationSecret != null) {
                    // Revoking the installation also unregisters its push, so one request covers both.
                    analyticsRequest(deleting, { "/installations/${storage.installationId}?scope=installation" }, null, "logout", setOf(204), method = "DELETE")
                }
            } } }
        } catch (error: CancellationException) {
            if (!currentCoroutineContext().isActive) callerCancellation = error
            logoutError = PushError(PushErrorCode.LOGOUT, "logout")
        } catch (error: Exception) { logoutError = PushError(PushErrorCode.LOGOUT, "logout", if (error is IdentityPending) 409 else (error as? PushFailure)?.pushError?.httpStatus) }
        val anonymous = synchronized(lock) {
            if (!isCurrent(deleting)) {
                callerCancellation?.let { throw it }
                return mutableState.value
            }
            invalidateSession(); storage.rotateInstallation(); pending.clear(); activityPending.clear(); notifications.clearDisplayed()
            newSession(null).also { session = it; mutableState.value = mutableState.value.copy(installationId = storage.installationId,
                preferenceVersion = 0, association = AssociationStatus.ANONYMOUS, sync = SyncStatus.IDLE, error = logoutError) }
        }
        if (callerCancellation != null) {
            scope.launch {
                sync(anonymous)
                synchronized(lock) { if (isCurrent(anonymous) && logoutError != null) updateError(logoutError!!) }
            }
            currentCoroutineContext().ensureActive()
        }
        try { sync(anonymous) } finally {
            synchronized(lock) { if (isCurrent(anonymous) && logoutError != null) updateError(logoutError!!) }
        }
        return mutableState.value
    }
    override suspend fun onNewToken(token: String) {
        synchronized(lock) {
            if (closed) return
            if (token.isEmpty() || token.toByteArray(Charsets.UTF_8).size > 8192) {
                mutableState.value = mutableState.value.copy(provider = ProviderStatus.FAILED, error = PushError(PushErrorCode.PROVIDER, "token_callback")); return
            }
            providerToken = token
            mutableState.value = mutableState.value.copy(provider = ProviderStatus.READY)
        }
        refresh()
    }
    override suspend fun onDeletedMessages() { refresh() }
    override suspend fun requestNotificationPermission(activity: Activity): PermissionResult {
        val config = synchronized(lock) { checkReady(); require(activity.packageName == context.packageName); configuration!! }
        if (Build.VERSION.SDK_INT < 33) { refresh(); return PermissionResult.NOT_REQUIRED }
        if (notifications.capabilities(config, storage.permissionPrompted).authorization == NotificationAuthorization.AUTHORIZED) {
            refresh(); return PermissionResult.GRANTED
        }
        storage.permissionPrompted = true
        val result = try { PermissionRequests.request(activity) }
        catch (error: CancellationException) { throw error }
        catch (_: Exception) { synchronized(lock) { updateError(PushError(PushErrorCode.PERMISSION, "permission_request")) }; PermissionResult.DENIED }
        refresh()
        return result
    }
    override suspend fun onMessageReceived(message: RemoteMessage) {
        if (synchronized(lock) { configuration?.pushEnabled == false }) return
        val payload = try { NotificationPayload.parse(message.data) }
        catch (_: Exception) { synchronized(lock) { if (!closed) updateError(PushError(PushErrorCode.INVALID_PAYLOAD, "message")) }; return }
        val localId = message.messageId
        val display = synchronized(lock) {
            if (closed || storage.notificationsDisabled) return
            val config = configuration ?: return
            val nonce = storage.nonce
            if (message.notification != null && !lifecycle.isForeground) null else {
                val key = localId?.let { "display:$nonce:$it" }
                if (key != null && !storage.claim(key)) null else Triple(config, nonce, key)
            }
        }
        val imageTask = if (display != null) try {
            val imageUrl = NotificationImages.imageUrl(message.notification?.imageUrl?.toString(), payload.data)
            synchronized(lock) {
                if (!closed && configuration === display.first && storage.nonce == display.second)
                    notifications.display(display.first, payload, message.notification?.title, message.notification?.body,
                        message.notification?.channelId, display.second, localId, imageUrl) else null
            }
        } catch (_: Exception) {
            display.third?.let { storage.release(it) }
            synchronized(lock) { if (!closed) updateError(PushError(PushErrorCode.DISPLAY, "notification")) }
            null
        } else null
        queueNotification(payload, "notification_received", localId)
        // Keep the messaging service alive until the image update is posted (bounded below FCM's budget).
        imageTask?.let { task -> runInterruptible(Dispatchers.IO) { NotificationImages.await(task) } }
    }
    override fun handleLaunchIntent(intent: Intent): NotificationOpen? {
        val payload = try { NotificationPayload.parse(notificationData(intent)) }
        catch (_: Exception) { return null }
        val localId = if (intent.getBooleanExtra(TAP_MARKER, false)) intent.getStringExtra(TAP_LOCAL_ID)
            else intent.getStringExtra("google.message_id") ?: intent.getStringExtra("message_id")
        val result = synchronized(lock) {
            if (closed || configuration == null || !pushActiveLocked()) return null
            if (intent.getBooleanExtra(TAP_MARKER, false) && intent.getStringExtra(TAP_NONCE) != storage.nonce) return null
            if (localId != null && !storage.claim("open:${storage.nonce}:$localId")) return null
            NotificationOpen(payload).also { opens.tryEmit(it) } to storage.nonce
        }
        queueNotification(payload, "notification_opened", localId, result.second)
        return result.first
    }
    private fun queueNotification(payload: NotificationPayload, type: String, localId: String?, expectedNonce: String? = null) {
        val pair = synchronized(lock) {
            if (closed || expectedNonce != null && storage.nonce != expectedNonce) return
            try { session?.let(::checkSignedIdentity) }
            catch (_: Exception) { return }
            val config = configuration ?: return
            val metadata = try { config.eventMetadata(payload).toMap().also { require(it.size <= 16) } }
            catch (_: Exception) { updateError(PushError(PushErrorCode.INVALID_PAYLOAD, "event_metadata")); return }
            val current = session
            val queued = pending.firstOrNull { localId != null && it.localId == localId && it.type == type && it.nonce == storage.nonce }
            if (queued != null) {
                if (current != null && current.fingerprint == queued.fingerprint && current.bearer != null) {
                    scope.launch(current.job) { reportEvent(current, queued) }
                }
                return
            }
            val fingerprint = current?.fingerprint ?: storage.fingerprint ?: return
            val nonce = current?.nonce ?: storage.nonce
            val item = PendingEvent(type, metadata, fingerprint, nonce, localId,
                occurredAt = clock.instant().toString(), queuedAt = clock.instant())
            if (current == null || current.fingerprint != fingerprint || current.bearer == null) { enqueue(item); return }
            current to item
        }
        scope.launch(pair.first.job) { reportEvent(pair.first, pair.second) }
    }
    private suspend fun reportEvent(current: Session, event: PendingEvent) {
        operation(current, "event", markSync = false) { sendEvent(current, event) }
    }
    private suspend fun sendEvent(current: Session, event: PendingEvent) {
        val key = event.localId?.let { "event:${event.type}:${event.nonce}:$it" }
        synchronized(lock) {
            ensureCurrent(current)
            if (event.fingerprint != current.fingerprint || event.nonce != current.nonce) return
            if (key != null && !storage.claim(key)) return
        }
        try {
            val body = JSONObject().put("event_id", event.eventId).put("type", event.type)
                .put("occurred_at", event.occurredAt).put("metadata", JSONObject(event.metadata))
            successData(sessionRequest(current, "POST", "/events", body.toString(), "event", 202), "event")
            synchronized(lock) { if (isCurrent(current)) pending.removeAll { it.eventId == event.eventId } }
        } catch (error: CancellationException) {
            synchronized(lock) { if (isCurrent(current)) { key?.let { storage.release(it) }; enqueue(event) } }
            throw error
        } catch (error: Exception) {
            synchronized(lock) {
                if (isCurrent(current)) { key?.let { storage.release(it) }; if ((error as? PushFailure)?.retryable == true) enqueue(event) }
            }
            throw error
        }
    }
    private suspend fun flushPending(current: Session) {
        val events = synchronized(lock) {
            ensureCurrent(current)
            pending.removeAll { it.queuedAt.plusSeconds(7 * 24 * 60 * 60).isBefore(clock.instant()) }
            pending.toList().also { pending.clear() }
        }
        events.forEachIndexed { index, event ->
            try { sendEvent(current, event) }
            catch (error: CancellationException) {
                synchronized(lock) { if (isCurrent(current)) events.drop(index + 1).forEach(::enqueue) }
                throw error
            }
            catch (error: Exception) { synchronized(lock) { if (isCurrent(current)) updateError((error as? PushFailure)?.pushError ?: PushError(PushErrorCode.INVALID_RESPONSE, "event")) } }
        }
    }
    private fun enqueue(event: PendingEvent) {
        pending.removeAll { it.queuedAt.plusSeconds(7 * 24 * 60 * 60).isBefore(clock.instant()) }
        if (pending.none { it.eventId == event.eventId || (event.localId != null && it.localId == event.localId && it.type == event.type && it.nonce == event.nonce) }) {
            if (pending.size >= 16) pending.removeFirst()
            pending.addLast(event)
        }
    }
    private suspend fun request(current: Session, method: String, url: String, headers: Map<String, String>, body: String?,
        operation: String, statuses: Set<Int>, allowSessionRenewal: Boolean = false, allowIdentityRetry: Boolean = false,
        allowSecretReset: Boolean = false, allowMissingInstallation: Boolean = false, isRequestCurrent: () -> Boolean = { true }): PushHttpResponse {
        repeat(3) { attempt ->
            currentCoroutineContext().ensureActive()
            synchronized(lock) { ensureCurrent(current); if (!isRequestCurrent()) throw RequestSuperseded() }
            checkSignedIdentity(current)
            try {
                val response = try {
                    if (operation == "preferences") {
                        withTimeoutOrNull(10_000) {
                            transport.execute(method, url, headers, body) { synchronized(lock) { isCurrent(current) && isRequestCurrent() } }
                        } ?: throw PushFailure(PushError(PushErrorCode.NETWORK, "${operation}_timeout"), retryable = true)
                    } else transport.execute(method, url, headers, body) { synchronized(lock) { isCurrent(current) && isRequestCurrent() } }
                } catch (error: CancellationException) {
                    // The transport aborts with a plain cancellation when isCurrent turns false; keep supersession distinct.
                    if (error !is RequestSuperseded && currentCoroutineContext().isActive &&
                        synchronized(lock) { isCurrent(current) && !isRequestCurrent() }) throw RequestSuperseded()
                    throw error
                }
                synchronized(lock) { ensureCurrent(current); if (!isRequestCurrent()) throw RequestSuperseded() }
                checkSignedIdentity(current)
                if (response.status in statuses || (allowSessionRenewal && (response.status == 401 ||
                        response.status == 404 && responseCode(response) == "installation_not_found" ||
                        response.status == 400 && operation == "refresh" && responseCode(response) == "invalid_request")) ||
                    (allowIdentityRetry && response.status == 401 && responseCode(response) == "identity_token_invalid") ||
                    (allowSecretReset && response.status == 401 && responseCode(response) == "installation_secret_invalid") ||
                    (allowMissingInstallation && response.status == 404 && responseCode(response) == "installation_not_found")) return response
                throw httpFailure(response.status, operation, response.body)
            } catch (error: PushFailure) {
                if (!error.retryable || attempt == 2) throw error
                synchronized(lock) { ensureCurrent(current); if (!isRequestCurrent()) throw RequestSuperseded() }
                delay(if (attempt == 0) 250 else 1000)
            }
        }
        throw PushFailure(PushError(PushErrorCode.NETWORK, operation))
    }
    private suspend fun operation(current: Session, name: String, markSync: Boolean = true,
        isOperationCurrent: () -> Boolean = { true }, block: suspend () -> Unit) {
        try {
            inSession(current) { syncMutex.withLock { withTimeout(if (name == "preferences") 120_000 else 18_000) {
                suspend fun runOperation() {
                    synchronized(lock) {
                        ensureCurrent(current)
                        if (!isOperationCurrent()) throw CancellationException("operation superseded")
                        if (markSync) mutableState.value = mutableState.value.copy(sync = SyncStatus.SYNCING, error = null)
                    }
                    block()
                    synchronized(lock) {
                        ensureCurrent(current)
                        if (isOperationCurrent() && markSync && mutableState.value.error == null) mutableState.value = mutableState.value.copy(sync = SyncStatus.SYNCED)
                    }
                }
                runOperation()
            } } }
        } catch (_: RequestSuperseded) {
            // Whoever changed consent or the preference snapshot schedules the follow-up work.
            synchronized(lock) {
                if (isCurrent(current) && isOperationCurrent() && markSync && mutableState.value.sync == SyncStatus.SYNCING)
                    mutableState.value = mutableState.value.copy(sync = SyncStatus.IDLE)
            }
            currentCoroutineContext().ensureActive()
        } catch (_: IdentityPending) {
            synchronized(lock) {
                if (isCurrent(current) && isOperationCurrent()) mutableState.value = if (name == "registration")
                    mutableState.value.copy(association = AssociationStatus.REGISTERING, sync = SyncStatus.IDLE, error = null)
                else mutableState.value.copy(sync = if (markSync) SyncStatus.FAILED else mutableState.value.sync,
                    error = PushError(PushErrorCode.CONFLICT, name, 409))
            }
        } catch (error: CancellationException) {
            synchronized(lock) {
                if (isCurrent(current) && isOperationCurrent()) mutableState.value = mutableState.value.copy(
                    sync = if (markSync) SyncStatus.FAILED else mutableState.value.sync,
                    association = if (name == "registration") AssociationStatus.FAILED else mutableState.value.association,
                    error = PushError(PushErrorCode.NETWORK, if (error is TimeoutCancellationException) "${name}_timeout" else "${name}_cancelled"))
            }
            currentCoroutineContext().ensureActive()
        } catch (error: Exception) {
            synchronized(lock) { if (isCurrent(current) && isOperationCurrent()) mutableState.value = mutableState.value.copy(sync = if (markSync) SyncStatus.FAILED else mutableState.value.sync,
                association = if (name == "registration") AssociationStatus.FAILED else mutableState.value.association,
                error = (error as? PushFailure)?.pushError ?: PushError(PushErrorCode.INVALID_RESPONSE, name)) }
        }
    }
    private suspend fun <T> inSession(current: Session, block: suspend () -> T): T = coroutineScope {
        val operation = currentCoroutineContext()[Job]!!
        val cancellation = current.job.invokeOnCompletion { operation.cancel() }
        try { block() } finally { cancellation.dispose() }
    }
    private fun config(current: Session): PushClientConfiguration = synchronized(lock) { ensureCurrent(current); configuration!! }
    private fun newSession(source: IdentitySource?) = Session(generation, source, SupervisorJob(scope.coroutineContext[Job]))
    /** Push is configured on and not opted out by [unregister]. Callers hold [lock]. */
    private fun pushActiveLocked() = configuration?.pushEnabled != false && !storage.notificationsDisabled
    private fun checkReady() { check(!closed && configuration != null && mutableState.value.initialization == InitializationStatus.READY) { "initialize client first" } }
    private fun isCurrent(current: Session) = !closed && session === current && generation == current.generation && current.job.isActive
    private fun ensureCurrent(current: Session) { if (!isCurrent(current)) throw CancellationException("identity changed") }
    private fun invalidateSession() { generation++; session?.job?.cancel(); session = null }
    private fun updateError(error: PushError) { mutableState.value = mutableState.value.copy(error = error) }
    /** Includes persistent association rotation, not just the coroutine session generation. */
    internal fun associationGeneration(): String = synchronized(lock) { storage.nonce }
    override fun close() {
        synchronized(lock) {
            if (closed) return
            closed = true; invalidateSession(); providerToken = null; pending.clear(); activityPending.clear()
            application.unregisterActivityLifecycleCallbacks(lifecycle); PushRuntimeBridge.detach(this)
            mutableState.value = mutableState.value.copy(initialization = InitializationStatus.CLOSED, provider = ProviderStatus.UNAVAILABLE, sync = SyncStatus.IDLE)
        }
        scope.cancel()
    }
}

internal fun localFingerprint(value: String): String = MessageDigest.getInstance("SHA-256")
    .digest(value.toByteArray(Charsets.UTF_8)).joinToString("") { "%02x".format(it.toInt() and 255) }
internal fun identityFingerprint(email: String?, phone: String?): String {
    val emailValue = email?.trim()?.lowercase(Locale.ROOT).orEmpty()
    val phoneValue = phone?.trim().orEmpty()
    require(emailValue.isNotEmpty() || phoneValue.isNotEmpty())
    return localFingerprint("asserted\u0000$emailValue\u0000$phoneValue")
}
/** Device details are best-effort; one unavailable value must not prevent registration. */
internal fun addDeviceInfo(context: Context, push: JSONObject) {
    fun add(key: String, isIdentifier: Boolean = false, read: () -> String?) {
        val value = try { read() } catch (_: Exception) { null } ?: return
        if (!Charsets.UTF_8.newEncoder().canEncode(value)) return
        val bounded = utf8Bounded(value, 100)
        if (bounded.isNotBlank() && (!isIdentifier || bounded.length == value.length)) push.put(key, bounded)
    }
    add("device_id", isIdentifier = true) { Settings.Secure.getString(context.contentResolver, Settings.Secure.ANDROID_ID) }
    add("device_manufacturer") { Build.MANUFACTURER }
    add("device_model") { Build.MODEL }
    add("device_type") {
        val pm = context.packageManager
        val unsupported = pm.hasSystemFeature(PackageManager.FEATURE_WATCH) ||
            pm.hasSystemFeature(PackageManager.FEATURE_LEANBACK) ||
            pm.hasSystemFeature(PackageManager.FEATURE_AUTOMOTIVE) || pm.hasSystemFeature(PackageManager.FEATURE_EMBEDDED) ||
            pm.hasSystemFeature("android.hardware.type.pc")
        val configuration = context.resources.configuration
        val uiMode = configuration.uiMode and Configuration.UI_MODE_TYPE_MASK
        if (unsupported || (uiMode != Configuration.UI_MODE_TYPE_NORMAL && uiMode != Configuration.UI_MODE_TYPE_UNDEFINED)) null
        else if (configuration.smallestScreenWidthDp >= 600) "tablet" else "phone"
    }
}
internal fun utf8Bounded(value: String, limit: Int): String {
    var index = 0
    var bytes = 0
    while (index < value.length) {
        val point = value.codePointAt(index)
        val count = when { point <= 0x7f -> 1; point <= 0x7ff -> 2; point <= 0xffff -> 3; else -> 4 }
        if (bytes + count > limit) return value.substring(0, index)
        bytes += count
        index += Character.charCount(point)
    }
    return value
}
