package ai.cekat.mobile

import android.Manifest
import android.app.Application
import android.app.NotificationManager
import android.content.ContextWrapper
import android.content.res.Resources
import android.content.Intent
import android.content.pm.ActivityInfo
import android.content.pm.ApplicationInfo
import androidx.test.core.app.ApplicationProvider
import ai.cekat.mobile.bridge.CekatPushAdapter
import ai.cekat.mobile.bridge.CekatPushAdapterException
import ai.cekat.mobile.bridge.MAX_WIRE_INTEGER
import ai.cekat.mobile.bridge.AdapterConfiguration
import ai.cekat.mobile.bridge.toWire
import java.time.Clock
import java.time.Instant
import java.time.ZoneId
import java.time.ZoneOffset
import javax.crypto.KeyGenerator
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNotEquals
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.async
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.json.JSONArray
import org.json.JSONObject
import org.junit.After
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

@OptIn(ExperimentalCoroutinesApi::class)
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [33])
class CekatPushAdapterTest {
    private lateinit var app: Application
    private val clients = mutableListOf<CekatPushClient>()
    private val adapters = mutableListOf<CekatPushAdapter>()
    private class MutableClock(var now: Instant = Instant.parse("2026-10-22T12:00:00Z")) : Clock() {
        override fun instant() = now
        override fun getZone(): ZoneId = ZoneOffset.UTC
        override fun withZone(zone: ZoneId): Clock = this
    }
    private val clock = MutableClock()
    private val appId = "c2525141-0000-4000-8000-000000000001"
    private val key = KeyGenerator.getInstance("AES").apply { init(256) }.generateKey()
    private val events = mutableListOf<Map<String, Any?>>()

    @Before fun setup() {
        app = ApplicationProvider.getApplicationContext()
        app.getSharedPreferences("dev.cekat.mobile.push", 0).edit().clear().commit()
        app.applicationInfo.flags = app.applicationInfo.flags or ApplicationInfo.FLAG_DEBUGGABLE
        shadowOf(app.packageManager).addOrUpdateActivity(ActivityInfo().apply {
            packageName = app.packageName; name = "${app.packageName}.HostActivity"
            applicationInfo = app.applicationInfo; enabled = true
        })
        shadowOf(app).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        shadowOf(app.getSystemService(NotificationManager::class.java)).setNotificationsEnabled(true)
    }
    @After fun cleanup() {
        adapters.forEach { it.disposeForTesting() }
        clients.forEach { it.close() }
    }

    private fun config() = mapOf<String, Any?>(
        "baseUrl" to "https://api.example.com", "appKey" to "app_store", "sdkKey" to "sdk_v1_key",
        "analyticsEnabled" to false, "attributionEnabled" to false,
        "eventMetadataKeys" to listOf("order_number"),
        "android" to mapOf("smallNotificationIcon" to "cekat_push_notification", "launchActivityClassName" to "${app.packageName}.HostActivity",
            "notificationColor" to null),
    )
    private data class Call(val method: String, val url: String, val body: JSONObject?)
    private inner class Http : PushHttpTransport {
        val calls = mutableListOf<Call>()
        var rejectIdentityOnce = false
        var failConfig = false
        var sequence = 0
        val secrets = mutableSetOf<String>()
        override suspend fun execute(method: String, url: String, headers: Map<String, String>, body: String?, isCurrent: () -> Boolean): PushHttpResponse {
            check(isCurrent())
            val json = body?.let(::JSONObject)
            calls.add(Call(method, url, json))
            if (url.endsWith("/config")) return if (failConfig) PushHttpResponse(403, "untrusted server detail") else response(200,
                JSONObject().put("app_id", appId).put("android_application_id", app.packageName).put("sdk_key_version", 1))
            if (method == "DELETE") return PushHttpResponse(204, "")
            if (url.endsWith("/events")) return response(202, JSONObject().put("state", "recorded"))
            if (url.endsWith("/preferences")) return response(200, JSONObject().put("version", json!!.getLong("version")))
            if (method == "PUT" && url.endsWith("/consent")) return PushHttpResponse(204, "")
            if (method == "PUT") return response(200, JSONObject().put("state", "registered"))
            if (url.endsWith("/identity") && rejectIdentityOnce) {
                rejectIdentityOnce = false
                return PushHttpResponse(401, """{"success":false,"data":{"code":"identity_token_invalid"}}""")
            }
            val id = json!!.getString("installation_id")
            val data = JSONObject().put("state", "registered").put("installation_id", id)
                .put("installation_session", "session-${++sequence}").put("expires_in_seconds", 900)
            if (secrets.add(id)) data.put("installation_secret", "a".repeat(64))
            return response(if (url.endsWith("/identity") || data.has("installation_secret")) 201 else 200, data)
        }
    }
    private fun response(status: Int, data: JSONObject) = PushHttpResponse(status, JSONObject().put("success", true).put("data", data).toString())
    private fun adapter(http: Http, dispatcher: kotlinx.coroutines.CoroutineDispatcher, eventDispatcher: kotlinx.coroutines.CoroutineDispatcher = dispatcher,
        timeout: Long = 30_000): CekatPushAdapter {
        val client = CekatPushClient(app, http, PushTokenSource { "fcm-token" }, clock, dispatcher, encryptionKey = { key }).also { clients.add(it) }
        return CekatPushAdapter(app, client, dispatcher, eventDispatcher, timeout).also { adapters.add(it) }
    }
    @Suppress("UNCHECKED_CAST") private fun Map<String, Any?>.data() = get("data") as Map<String, Any?>
    private fun request(type: String = "identityTokenRequested") = events.last { it["type"] == type }.data()
    private suspend fun answer(adapter: CekatPushAdapter, data: Map<String, Any?>, token: String? = "signed-opaque-business-token") {
        adapter.resolveIdentityRequest(data["requestId"] as String, data["generation"] as String, token, false)
    }
    private fun intent(index: Int) = Intent().putExtra("category", "orders").putExtra("order_number", index.toString())
    private fun opens() = events.filter { it["type"] == "notificationOpen" }.map {
        @Suppress("UNCHECKED_CAST") val payload = it.data()["payload"] as Map<String, Any?>
        @Suppress("UNCHECKED_CAST") val data = payload["data"] as Map<String, String>
        data["order_number"]!!.toInt()
    }

    @Test fun bridgeParsesDeviceInfoOptOutAndRejectsWrongType() {
        assertFalse(AdapterConfiguration.parse(app, config()).native.disableTrackDeviceInfo)
        assertTrue(AdapterConfiguration.parse(app, config() + ("disableTrackDeviceInfo" to true)).native.disableTrackDeviceInfo)
        assertFalse(AdapterConfiguration.parse(app, config() + ("disableTrackDeviceInfo" to false)).native.disableTrackDeviceInfo)
        assertFailsWith<CekatPushAdapterException> { AdapterConfiguration.parse(app, config() + ("disableTrackDeviceInfo" to "true")) }
    }

    @Test fun bridgeTrackingOnlyNeedsNoAndroidNotificationSettings() {
        val trackingOnly = AdapterConfiguration.parse(app, config() - "android" + ("pushEnabled" to false)).native
        assertFalse(trackingOnly.pushEnabled)
        assertTrue(AdapterConfiguration.parse(app, config()).native.pushEnabled)
        assertFailsWith<CekatPushAdapterException> { AdapterConfiguration.parse(app, config() + ("pushEnabled" to "false")) }
    }

    @Test fun bridgeParsesCollectionFlagsBeforeBootstrap() {
        val defaults = AdapterConfiguration.parse(app, config() - "analyticsEnabled" - "attributionEnabled").native
        assertTrue(defaults.analyticsEnabled); assertTrue(defaults.attributionEnabled); assertTrue(defaults.automaticPageTrackingEnabled)
        val disabled = AdapterConfiguration.parse(app, config() + ("automaticPageTrackingEnabled" to false)).native
        assertFalse(disabled.analyticsEnabled); assertFalse(disabled.attributionEnabled); assertFalse(disabled.automaticPageTrackingEnabled)
        assertFailsWith<CekatPushAdapterException> { AdapterConfiguration.parse(app, config() + ("analyticsEnabled" to "false")) }
    }

    @Test fun resourceBootstrapOmitsDeviceInfoFromFirstRegistrationAndRefresh() = runTest {
        val http = Http(); val dispatcher = UnconfinedTestDispatcher(testScheduler)
        val source = app.resources
        val androidConfig = JSONObject(config()["android"] as Map<*, *>).put("notificationColor", JSONObject.NULL)
        val json = JSONObject(config()).put("android", androidConfig)
            .put("eventMetadataKeys", JSONArray(listOf("order_number"))).put("disableTrackDeviceInfo", true).toString()
        val resources = object : Resources(source.assets, source.displayMetrics, source.configuration) {
            override fun getIdentifier(name: String, defType: String?, defPackage: String?): Int =
                if (name == "cekat_push_configuration" && defType == "string") -1 else source.getIdentifier(name, defType, defPackage)
            override fun getString(id: Int): String = if (id == -1) json else source.getString(id)
        }
        val wrapped = object : ContextWrapper(app) {
            override fun getApplicationContext() = this
            override fun getResources() = resources
        }
        fun create(): CekatPushAdapter {
            val client = CekatPushClient(app, http, PushTokenSource { "fcm-token" }, clock, dispatcher, encryptionKey = { key }).also { clients.add(it) }
            return CekatPushAdapter(wrapped, client, dispatcher, dispatcher).also { adapters.add(it) }
        }
        fun assertOmitted(push: JSONObject) {
            listOf("device_id", "device_manufacturer", "device_model", "device_type").forEach { assertFalse(push.has(it)) }
        }
        val first = create()
        assertEquals("synced", first.initializeFromResources()!!["sync"])
        assertOmitted(http.calls.last().body!!.getJSONObject("push"))
        first.onNewToken("rotated")
        assertOmitted(http.calls.last().body!!)
        assertTrue(PushStorage(app, clock) { key }.configuration()!!.disableTrackDeviceInfo)
        assertFailsWith<CekatPushAdapterException> { first.initialize(config()) }
        first.disposeForTesting(); clients.last().close()
        val restarted = create()
        assertEquals("synced", restarted.initializeFromResources()!!["sync"])
        assertOmitted(http.calls.last().body!!.getJSONObject("push"))
    }

    @Test fun resourceBootstrapDoesNotUndoPersistentUnregister() = runTest {
        val http = Http()
        val dispatcher = UnconfinedTestDispatcher(testScheduler)
        val source = app.resources
        val androidConfig = JSONObject(config()["android"] as Map<*, *>).put("notificationColor", JSONObject.NULL)
        val resourceJson = JSONObject(config()).put("android", androidConfig)
            .put("eventMetadataKeys", JSONArray(listOf("order_number"))).toString()
        val resources = object : Resources(source.assets, source.displayMetrics, source.configuration) {
            override fun getIdentifier(name: String, defType: String?, defPackage: String?): Int =
                if (name == "cekat_push_configuration" && defType == "string") -1 else source.getIdentifier(name, defType, defPackage)
            override fun getString(id: Int): String = if (id == -1) resourceJson else source.getString(id)
        }
        val wrapped = object : ContextWrapper(app) {
            override fun getApplicationContext() = this
            override fun getResources() = resources
        }
        fun create(): CekatPushAdapter {
            val client = CekatPushClient(app, http, PushTokenSource { "fcm-token" }, clock, dispatcher, encryptionKey = { key }).also { clients.add(it) }
            return CekatPushAdapter(wrapped, client, dispatcher, dispatcher).also { adapters.add(it) }
        }
        val first = create()
        assertEquals("anonymous", first.initializeFromResources()!!["association"])
        assertEquals("unregistered", first.unregister()["association"])
        val count = http.calls.size
        assertEquals("unregistered", first.initializeFromResources()!!["association"])
        first.onNewToken("new-token"); assertEquals(count, http.calls.size)
        first.disposeForTesting(); clients.last().close()
        val restarted = create()
        val disabled = restarted.initializeFromResources()!!
        assertEquals("ready", disabled["initialization"]); assertEquals("unregistered", disabled["association"])
        assertNull(disabled["installationId"])
        restarted.onNewToken("replacement-token")
        restarted.refresh()
        val bootstrapCalls = http.calls.drop(count)
        assertEquals(listOf("GET"), bootstrapCalls.map { it.method })
        assertTrue(bootstrapCalls.single().url.endsWith("/config"))
        val identified = restarted.identify(mapOf("displayName" to "Alice", "email" to "alice@example.com"))
        assertEquals("identified", identified["association"])
        val installationId = identified["installationId"]
        assertEquals("unregistered", restarted.unregister()["association"])
        assertEquals("unregistered", restarted.initializeFromResources()!!["association"])
        val resumed = restarted.initialize(config())
        assertEquals("identified", resumed["association"])
        assertEquals(installationId, resumed["installationId"])
        assertTrue(http.calls.last().url.endsWith("/installations/$installationId"))
        assertEquals("PUT", http.calls.last().method)
    }

    @Test fun attachAcknowledgesGenerationOfQueuedState() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val sdk = adapter(Http(), dispatcher, dispatcher)
        val initialization = async { sdk.initialize(config()) }
        runCurrent(); initialization.await()
        val generation = sdk.attach("test", events::add)
        assertTrue(events.isEmpty())
        runCurrent()
        val state = events.last { it["type"] == "state" }
        assertEquals(generation, state["generation"])
        val replacementGeneration = sdk.attach("test", events::add)
        assertEquals(generation, replacementGeneration)
        runCurrent()
        assertEquals(replacementGeneration, events.last { it["type"] == "state" }["generation"])
    }

    @Test fun invalidIdentityDoesNotChangeGenerationOrCancelPendingProvider() = runTest {
        val sdk = adapter(Http(), UnconfinedTestDispatcher(testScheduler))
        sdk.initialize(config()); sdk.attach("test", events::add)
        val pending = async(start = CoroutineStart.UNDISPATCHED) { sdk.identifyVerified("alice") }
        val request = request()
        val current = events.last()["generation"]
        val error = assertFailsWith<CekatPushAdapterException> { sdk.identify(mapOf("displayName" to " ", "email" to "alice@example.com")) }
        assertEquals("invalid_argument", error.code)
        assertEquals(current, events.last()["generation"])
        answer(sdk, request)
        assertEquals("identified", pending.await()["association"])
    }

    @Test fun actualNativeVerifiedIdentifyAwaitsInvalidationBeforeOneReplacement() = runTest {
        val http = Http().apply { rejectIdentityOnce = true }
        val sdk = adapter(http, UnconfinedTestDispatcher(testScheduler))
        sdk.initialize(config()); sdk.attach("test", events::add)
        val identification = async(start = CoroutineStart.UNDISPATCHED) { sdk.identifyVerified("alice") }
        answer(sdk, request(), "rejected-token")
        val invalidation = request("identityTokenInvalidated")
        assertFalse(identification.isCompleted)
        assertEquals(1, events.count { it["type"] == "identityTokenRequested" })
        answer(sdk, invalidation, null)
        assertEquals(2, events.count { it["type"] == "identityTokenRequested" })
        answer(sdk, request(), "replacement-token")
        assertEquals("identified", identification.await()["association"])
        assertEquals(listOf("rejected-token", "replacement-token"), http.calls.filter { it.url.endsWith("/identity") }.map { it.body!!.getString("identity_token") })
        assertFailsWith<CekatPushAdapterException> { answer(sdk, invalidation, null) }
    }

    @Test fun pushOnlyUnregisterPreservesVerifiedProviderForAnalyticsRenewal() = runTest {
        val http = Http()
        val sdk = adapter(http, UnconfinedTestDispatcher(testScheduler))
        sdk.initialize(config()); sdk.attach("test", events::add)
        val identify = async(start = CoroutineStart.UNDISPATCHED) { sdk.identifyVerified("alice") }
        answer(sdk, request(), "initial-token")
        val identified = identify.await()
        val installationId = identified["installationId"]
        val providerGeneration = request()["generation"]
        sdk.setAnalyticsEnabled(true)
        assertEquals("unregistered", sdk.unregister()["association"])
        clock.now = clock.now.plusSeconds(901)
        val before = http.calls.size
        val renewal = async(start = CoroutineStart.UNDISPATCHED) { sdk.refresh() }
        val tokenRequest = request()
        assertEquals("alice", tokenRequest["identityIdentifier"])
        assertEquals(providerGeneration, tokenRequest["generation"])
        assertFalse(renewal.isCompleted)
        answer(sdk, tokenRequest, "renewed-token")
        assertEquals("unregistered", renewal.await()["association"])
        val requests = http.calls.drop(before)
        val identity = requests.single { it.url.endsWith("/identity") }
        assertTrue(identity.url.contains("/installations/$installationId/identity") && !identity.url.contains("/analytics/"))
        assertEquals("renewed-token", identity.body!!.getString("identity_token"))
        assertTrue(requests.none { it.method == "PUT" && it.url.endsWith("/installations/$installationId") })
        val resumed = sdk.initialize(config())
        assertEquals("identified", resumed["association"])
        assertEquals(installationId, resumed["installationId"])
    }

    @Test fun scheduledNativeStateCollectorCannotCancelNewAccountTokenRequest() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val sdk = adapter(Http(), dispatcher, dispatcher)
        val initialization = async { sdk.initialize(config()) }
        runCurrent(); initialization.await()
        sdk.attach("test", events::add); runCurrent()
        val identification = async { sdk.identifyVerified("alice") }
        runCurrent()
        assertFalse(identification.isCompleted)
        answer(sdk, request()); runCurrent()
        assertEquals("identified", identification.await()["association"])
        assertEquals("synced", sdk.getState()["sync"])
    }
    @Test fun replacementAccountAndRuntimeDetachRejectLateRepliesWithoutClosingNative() = runTest {
        val sdk = adapter(Http(), UnconfinedTestDispatcher(testScheduler))
        sdk.initialize(config()); sdk.attach("test", events::add)
        val alice = async(start = CoroutineStart.UNDISPATCHED) { sdk.identifyVerified("alice") }
        val old = request()
        val bob = async(start = CoroutineStart.UNDISPATCHED) { sdk.identifyVerified("bob") }
        val current = request()
        assertNotEquals(old["generation"], current["generation"])
        assertFailsWith<CekatPushAdapterException> { answer(sdk, old) }
        answer(sdk, current)
        assertEquals("identified", bob.await()["association"])
        alice.await()
        val pending = async(start = CoroutineStart.UNDISPATCHED) { sdk.identifyVerified("charlie") }
        val detached = request()
        sdk.detach("test")
        assertFailsWith<CekatPushAdapterException> { answer(sdk, detached) }
        pending.await()
        assertEquals("ready", sdk.getState()["initialization"])
        sdk.attach("test", events::add)
        assertEquals("synced", sdk.identify(mapOf("displayName" to "Bob", "email" to "bob@example.com"))["sync"])
    }

    @Test fun sameOwnerReplacementCancelsRequestsAndDistinctOwnerIsRejected() = runTest {
        val sdk = adapter(Http(), UnconfinedTestDispatcher(testScheduler))
        sdk.initialize(config()); sdk.attach("test", events::add)
        assertFailsWith<CekatPushAdapterException> { sdk.attach("different", events::add) }
        val pending = async(start = CoroutineStart.UNDISPATCHED) { sdk.identifyVerified("alice") }
        val stale = request()
        sdk.attach("test", events::add)
        assertFailsWith<CekatPushAdapterException> { answer(sdk, stale) }
        pending.await()
        assertEquals("ready", sdk.getState()["initialization"])
    }

    @Test fun startupAndDetachedOpensUseBoundedNativeReturnedFifoAndClearOnAccountTransition() = runTest {
        val sdk = adapter(Http(), UnconfinedTestDispatcher(testScheduler))
        repeat(40) { sdk.handleLaunchIntent(intent(it)) }
        sdk.initialize(config()); sdk.attach("test", events::add)
        assertEquals((8..39).toList(), opens())
        events.clear(); sdk.detach("test")
        repeat(40) { sdk.handleLaunchIntent(intent(it)) }
        sdk.attach("test", events::add)
        assertEquals((8..39).toList(), opens())
        events.clear(); sdk.detach("test")
        sdk.handleLaunchIntent(intent(100))
        sdk.identify(mapOf("displayName" to "Alice", "email" to "alice@example.com"))
        sdk.attach("test", events::add)
        assertTrue(opens().isEmpty())
    }

    @Test fun queuedDeliveryIsDroppedWhenIdentityChangesBeforeMainDrain() = runTest {
        val sdk = adapter(Http(), UnconfinedTestDispatcher(testScheduler), StandardTestDispatcher(testScheduler))
        sdk.initialize(config()); sdk.attach("test", events::add); runCurrent()
        sdk.handleLaunchIntent(intent(1))
        sdk.identify(mapOf("displayName" to "Alice", "email" to "alice@example.com"))
        runCurrent()
        assertTrue(opens().isEmpty())
        assertTrue(events.all { it["generation"] is String })
    }

    @Test fun expiredVerifiedLogoutKeepsProviderForRemoteDeleteThenRotatesAnonymous() = runTest {
        val http = Http()
        val sdk = adapter(http, UnconfinedTestDispatcher(testScheduler))
        sdk.initialize(config()); sdk.attach("test", events::add)
        val identify = async(start = CoroutineStart.UNDISPATCHED) { sdk.identifyVerified("alice") }
        answer(sdk, request()); identify.await()
        val generation = request()["generation"]
        clock.now = clock.now.plusSeconds(901)
        val logout = async(start = CoroutineStart.UNDISPATCHED) { sdk.logout() }
        val renewal = request()
        assertNotEquals(generation, renewal["generation"])
        assertEquals("alice", renewal["identityIdentifier"])
        answer(sdk, renewal)
        val state = logout.await()
        assertEquals("anonymous", state["association"])
        assertEquals("synced", state["sync"])
        assertNull(state["error"])
        assertTrue(http.calls.any { it.method == "DELETE" })
    }

    @Test fun expiredVerifiedUnregisterRequestsRenewalUnderFreshAdapterGeneration() = runTest {
        val http = Http()
        val sdk = adapter(http, UnconfinedTestDispatcher(testScheduler))
        sdk.initialize(config()); sdk.attach("test", events::add)
        val identify = async(start = CoroutineStart.UNDISPATCHED) { sdk.identifyVerified("alice") }
        answer(sdk, request()); identify.await()
        val providerGeneration = request()["generation"]
        val retired = events.last()["generation"]
        clock.now = clock.now.plusSeconds(901)
        val unregister = async(start = CoroutineStart.UNDISPATCHED) { sdk.unregister() }
        val renewal = events.last { it["type"] == "identityTokenRequested" }
        // The runtime rejects token requests that still carry the generation it retired for this command.
        assertNotEquals(retired, renewal["generation"])
        assertEquals(providerGeneration, renewal.data()["generation"])
        answer(sdk, renewal.data())
        val state = unregister.await()
        assertEquals("unregistered", state["association"])
        assertNull(state["error"])
        assertTrue(http.calls.any { it.method == "DELETE" })
    }

    @Test fun providerTimeoutAndBadReplyDoNotYieldSuccessfulIdentification() = runTest {
        val sdk = adapter(Http(), UnconfinedTestDispatcher(testScheduler), timeout = 1_000)
        sdk.initialize(config()); sdk.attach("test", events::add)
        val pending = async(start = CoroutineStart.UNDISPATCHED) { sdk.identifyVerified("alice") }
        advanceTimeBy(1_001); runCurrent()
        val state = pending.await()
        assertEquals("failed", state["sync"])
        assertEquals("authentication", (state["error"] as Map<*, *>)["code"])
        val invalid = async(start = CoroutineStart.UNDISPATCHED) { sdk.identifyVerified("bob") }
        assertFailsWith<CekatPushAdapterException> { answer(sdk, request(), "bad\nheader") }
        assertEquals("failed", invalid.await()["association"])
    }

    @Test fun nativeFailureAndJavascriptIntegerBoundaryArePreserved() = runTest {
        val sdk = adapter(Http().apply { failConfig = true }, UnconfinedTestDispatcher(testScheduler))
        val state = sdk.initialize(config())
        assertEquals("ready", state["initialization"])
        assertEquals("failed", state["sync"])
        assertEquals(403, (state["error"] as Map<*, *>)["httpStatus"])
        assertFalse(state.toString().contains("untrusted server detail"))
        assertEquals(MAX_WIRE_INTEGER, PushState(preferenceVersion = MAX_WIRE_INTEGER).toWire()["preferenceVersion"])
        assertFailsWith<CekatPushAdapterException> { PushState(preferenceVersion = MAX_WIRE_INTEGER + 1).toWire() }
        assertFailsWith<CekatPushAdapterException> { sdk.setPreferences((0..32).associate { it.toString() to true }) }
        assertFailsWith<CekatPushAdapterException> { sdk.initialize(config() + ("sdkKey" to "other_key")) }
    }
}
