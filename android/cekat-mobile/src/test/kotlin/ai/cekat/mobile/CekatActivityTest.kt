package ai.cekat.mobile

import android.app.Activity
import android.app.Application
import android.content.pm.ActivityInfo
import android.content.pm.ApplicationInfo
import android.provider.Settings
import androidx.navigation.NavController
import androidx.navigation.NavDestination
import androidx.navigation.NavDestinationBuilder
import androidx.navigation.Navigator
import androidx.navigation.createGraph
import androidx.navigation.get
import androidx.test.core.app.ApplicationProvider
import java.time.Clock
import java.util.concurrent.atomic.AtomicInteger
import javax.crypto.KeyGenerator
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNotEquals
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.async
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runTest
import org.json.JSONObject
import org.junit.After
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

@OptIn(ExperimentalCoroutinesApi::class)
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [33])
class CekatActivityTest {
    private lateinit var app: Application
    private lateinit var config: PushClientConfiguration
    private val key = KeyGenerator.getInstance("AES").apply { init(256) }.generateKey()
    private val clients = mutableListOf<CekatPushClient>()
    private val appId = "c2525141-0000-4000-8000-000000000001"
    @Before fun setup() {
        app = ApplicationProvider.getApplicationContext()
        app.getSharedPreferences("dev.cekat.mobile.push", 0).edit().clear().commit()
        app.applicationInfo.flags = app.applicationInfo.flags or ApplicationInfo.FLAG_DEBUGGABLE
        val activity = "${app.packageName}.HostActivity"
        shadowOf(app.packageManager).addOrUpdateActivity(ActivityInfo().apply {
            packageName = app.packageName; name = activity; applicationInfo = app.applicationInfo; enabled = true
        })
        config = PushClientConfiguration("https://api.example.com", "app_store", "key", app.packageName,
            android.R.drawable.ic_dialog_info, activity, automaticPageTrackingEnabled = false)
    }
    @After fun cleanup() { clients.forEach { it.close() } }
    private data class Call(val method: String, val url: String, val body: JSONObject?)
    private inner class Http : PushHttpTransport {
        val calls = mutableListOf<Call>()
        val secrets = mutableSetOf<String>()
        var failActivity = false
        var failConsent = false
        var failAttribution = false
        /** Suspends the next request whose URL ends with the key until the deferred completes. */
        val gates = mutableMapOf<String, CompletableDeferred<Unit>>()
        var rejectBearerOnce: String? = null
        var loseInstallationOnce = false
        override suspend fun execute(method: String, url: String, headers: Map<String, String>, body: String?, isCurrent: () -> Boolean): PushHttpResponse {
            check(isCurrent())
            val json = body?.let(::JSONObject)
            calls += Call(method, url, json)
            gates.entries.firstOrNull { url.endsWith(it.key) }?.let { gates.remove(it.key); it.value.await() }
            rejectBearerOnce?.takeIf { url.contains(it) }?.let { rejectBearerOnce = null; return PushHttpResponse(401, "{}") }
            if (loseInstallationOnce && method == "POST" && url.endsWith("/installations")) {
                loseInstallationOnce = false
                return PushHttpResponse(404, JSONObject().put("success", false).put("data", JSONObject().put("code", "installation_not_found")).toString())
            }
            if (url.endsWith("/config")) return response(200, JSONObject().put("app_id", appId).put("android_application_id", app.packageName).put("sdk_key_version", 1))
            if (url.endsWith("/activity-events")) return if (failActivity) PushHttpResponse(503, "{}") else response(202, JSONObject().put("state", "accepted"))
            if (url.endsWith("/attributions")) return if (failAttribution) PushHttpResponse(503, "{}") else response(202, JSONObject().put("state", "recorded").put("status", "unverified"))
            if (url.endsWith("/consent")) return if (failConsent) PushHttpResponse(503, "{}") else PushHttpResponse(204, "")
            if (method == "DELETE") return PushHttpResponse(204, "")
            if (method == "PUT") return response(200, JSONObject().put("state", "registered"))
            val id = json!!.getString("installation_id")
            val data = JSONObject().put("state", "registered").put("installation_id", id)
                .put("installation_session", "bearer").put("expires_in_seconds", 900)
            if (secrets.add(id)) data.put("installation_secret", "secret")
            return response(if (url.endsWith("/identity") || data.has("installation_secret")) 201 else 200, data)
        }
    }
    private fun response(status: Int, data: JSONObject) = PushHttpResponse(status, JSONObject().put("success", true).put("data", data).toString())
    private fun make(http: Http, dispatcher: kotlinx.coroutines.CoroutineDispatcher,
        token: PushTokenSource = PushTokenSource { "token" }, referrer: InstallReferrerSource = InstallReferrerSource { ReferrerResult.Retry }) =
        CekatPushClient(app, http, token, Clock.systemUTC(), dispatcher, referrer, { key }).also { clients += it }

    @Test fun tokenFailureDoesNotPreventAnonymousActivity() = runTest {
        val http = Http(); val sdk = make(http, UnconfinedTestDispatcher(testScheduler), PushTokenSource { error("no token") })
        sdk.initialize(config.copy(attributionEnabled = false, disableTrackDeviceInfo = true))
        sdk.trackEvent("1.purchase-completed", mapOf("product 名" to "", "price.usd" to "20")); advanceUntilIdle()
        val enrollment = http.calls.first { it.method == "POST" && it.url.endsWith("/installations") }.body!!
        assertTrue(enrollment.getBoolean("analytics_enabled"))
        val event = http.calls.last { it.url.endsWith("/activity-events") }.body!!
        assertEquals("1.purchase-completed", event.getString("event_name"))
        assertEquals("", event.getJSONObject("properties").getString("product 名"))
        assertTrue(event.isNull("device_id")); assertFalse(event.has("identity"))
        sdk.trackPage("/(tabs)/item/[id]"); advanceUntilIdle()
        assertEquals("/(tabs)/item/[id]", http.calls.last { it.url.endsWith("/activity-events") }.body!!.getString("page_name"))
        assertFailsWith<IllegalArgumentException> { sdk.trackEvent("mobile_installation_linked", emptyMap()) }
        assertFailsWith<IllegalArgumentException> { sdk.trackEvent("purchase", mapOf("mobile.page_name" to "x")) }
    }

    @Test fun knownTokenRegistersWithInstallationAndLogoutRevokesOnce() = runTest {
        val http = Http(); val sdk = make(http, UnconfinedTestDispatcher(testScheduler))
        sdk.initialize(config.copy(attributionEnabled = false)); advanceUntilIdle()
        val first = sdk.state().value.installationId!!
        // First launch: no token is cached yet, so the token is attached after registration.
        assertFalse(http.calls.first { it.method == "POST" && it.url.endsWith("/installations") }.body!!.has("push"))
        assertTrue(http.calls.any { it.method == "PUT" && it.url.endsWith("/installations/$first") })
        sdk.logout(); advanceUntilIdle()
        val deletes = http.calls.filter { it.method == "DELETE" }
        assertEquals(1, deletes.size)
        assertTrue(deletes.single().url.endsWith("/installations/$first?scope=installation"))
        // The next installation registers with the known token in one request, without a separate PUT.
        val next = sdk.state().value.installationId!!
        assertNotEquals(first, next)
        val registration = http.calls.last { it.method == "POST" && it.url.endsWith("/installations") }.body!!
        assertEquals(next, registration.getString("installation_id"))
        assertEquals("token", registration.getJSONObject("push").getString("token"))
        assertFalse(http.calls.any { it.method == "PUT" && it.url.endsWith("/installations/$next") })
    }

    @Test fun laterPushTokenPromotesSameAnalyticsInstallation() = runTest {
        val http = Http(); var available = false
        val sdk = make(http, UnconfinedTestDispatcher(testScheduler), PushTokenSource {
            if (!available) error("unavailable") else "later-token"
        })
        sdk.initialize(config.copy(attributionEnabled = false))
        val registered = http.calls.first { it.method == "POST" && it.url.endsWith("/installations") }.body!!.getString("installation_id")
        sdk.identify(PushIdentity("Alice", "alice@example.com"))
        available = true; sdk.refresh()
        val promotion = http.calls.last { it.method == "PUT" && it.url.endsWith("/installations/$registered") }
        assertEquals("later-token", promotion.body!!.getString("token"))
        assertEquals(registered, sdk.state().value.installationId)
    }

    @Test fun fallbackDedupeAndConsentTransitions() = runTest {
        val http = Http(); val sdk = make(http, UnconfinedTestDispatcher(testScheduler))
        sdk.initialize(config.copy(analyticsEnabled = false, attributionEnabled = false, automaticPageTrackingEnabled = true))
        val first = Robolectric.buildActivity(Activity::class.java).setup()
        advanceUntilIdle()
        assertEquals(0, http.calls.count { it.url.endsWith("/activity-events") })
        sdk.setAnalyticsEnabled(true)
        first.pause().resume(); advanceUntilIdle()
        assertEquals(1, http.calls.count { it.url.endsWith("/activity-events") })
        first.pause().resume(); advanceUntilIdle()
        assertEquals(1, http.calls.count { it.url.endsWith("/activity-events") })
        sdk.setFrameworkNavigationActive(true)
        first.pause().resume(); advanceUntilIdle()
        assertEquals(1, http.calls.count { it.url.endsWith("/activity-events") })
        sdk.setFrameworkNavigationActive(false)
        first.pause().resume(); advanceUntilIdle()
        assertEquals(2, http.calls.count { it.url.endsWith("/activity-events") })
        first.pause().stop().destroy()
    }

    @Test fun failedActivityIsNotSentUnderReplacementIdentity() = runTest {
        val http = Http(); val sdk = make(http, UnconfinedTestDispatcher(testScheduler))
        sdk.initialize(config.copy(attributionEnabled = false)); http.failActivity = true
        sdk.trackEvent("old", emptyMap()); advanceUntilIdle()
        val beforeIdentity = http.calls.count { it.url.endsWith("/activity-events") }
        http.failActivity = false; sdk.identify(PushIdentity("Alice", "alice@example.com")); advanceUntilIdle()
        sdk.refresh(); assertEquals(beforeIdentity, http.calls.count { it.url.endsWith("/activity-events") })
        assertTrue(http.calls.any { it.url.contains("/installations/") && it.url.endsWith("/identity") })
    }

    @Test fun disablingClearsQueueAndReportsRemoteFailure() = runTest {
        val http = Http(); val sdk = make(http, UnconfinedTestDispatcher(testScheduler))
        sdk.initialize(config.copy(attributionEnabled = false)); http.failActivity = true
        sdk.trackEvent("queued", emptyMap()); advanceUntilIdle(); val count = http.calls.count { it.url.endsWith("/activity-events") }
        http.failConsent = true
        try { sdk.setAnalyticsEnabled(false); error("expected consent failure") } catch (_: PushFailure) { }
        http.failActivity = false; http.failConsent = false
        sdk.setAnalyticsEnabled(false); sdk.refresh()
        assertEquals(count, http.calls.count { it.url.endsWith("/activity-events") })
        assertFalse(http.calls.last { it.url.endsWith("/consent") }.body!!.getBoolean("analytics_enabled"))
    }

    @Test fun consentOptOutSurvivesBootstrapAndExplicitReinitialize() = runTest {
        val http = Http(); val dispatcher = UnconfinedTestDispatcher(testScheduler)
        val sdk = make(http, dispatcher)
        sdk.initialize(config.copy(attributionEnabled = false))
        sdk.setAnalyticsEnabled(false); sdk.close()
        val restarted = make(http, dispatcher)
        restarted.initialize(config.copy(attributionEnabled = false))
        val count = http.calls.count { it.url.endsWith("/activity-events") }
        restarted.trackEvent("suppressed", emptyMap()); advanceUntilIdle()
        assertEquals(count, http.calls.count { it.url.endsWith("/activity-events") })
        restarted.setAnalyticsEnabled(true); restarted.trackEvent("allowed", emptyMap()); advanceUntilIdle()
        assertEquals("allowed", http.calls.last { it.url.endsWith("/activity-events") }.body!!.getString("event_name"))
    }

    @Test fun consentToggleDuringRefreshDoesNotFailRegistration() = runTest {
        val http = Http(); val sdk = make(http, UnconfinedTestDispatcher(testScheduler))
        sdk.initialize(config.copy(attributionEnabled = false))
        http.failConsent = true
        assertFailsWith<PushFailure> { sdk.setAnalyticsEnabled(false) }
        http.failConsent = false
        val consentGate = CompletableDeferred<Unit>(); http.gates["/consent"] = consentGate
        val refreshing = async(start = CoroutineStart.UNDISPATCHED) { sdk.refresh() }
        val toggling = async(start = CoroutineStart.UNDISPATCHED) { sdk.setAnalyticsEnabled(true) }
        consentGate.complete(Unit)
        val state = refreshing.await(); toggling.await()
        assertEquals(AssociationStatus.ANONYMOUS, state.association)
        assertEquals(SyncStatus.SYNCED, state.sync)
        assertEquals(null, state.error)
        assertTrue(http.calls.last { it.url.endsWith("/consent") }.body!!.getBoolean("analytics_enabled"))
    }

    @Test fun consentChangedDuringRenewalIsSentAfterwards() = runTest {
        val http = Http(); val sdk = make(http, UnconfinedTestDispatcher(testScheduler))
        val registrationGate = CompletableDeferred<Unit>(); http.gates["/installations"] = registrationGate
        val initializing = async(start = CoroutineStart.UNDISPATCHED) {
            sdk.initialize(config.copy(analyticsEnabled = false, attributionEnabled = false))
        }
        val toggling = async(start = CoroutineStart.UNDISPATCHED) { sdk.setAnalyticsEnabled(true) }
        registrationGate.complete(Unit)
        initializing.await(); toggling.await()
        assertFalse(http.calls.first { it.method == "POST" && it.url.endsWith("/installations") }.body!!.getBoolean("analytics_enabled"))
        assertTrue(http.calls.last { it.url.endsWith("/consent") }.body!!.getBoolean("analytics_enabled"))
        assertFalse(PushStorage(app, Clock.systemUTC()) { key }.consentDirty)
    }

    @Test fun failedOptOutIsRetriedWhileUnregisteredWithAttributionOff() = runTest {
        val http = Http(); val dispatcher = UnconfinedTestDispatcher(testScheduler)
        val sdk = make(http, dispatcher)
        sdk.initialize(config.copy(attributionEnabled = false)); sdk.unregister()
        http.failConsent = true
        assertFailsWith<PushFailure> { sdk.setAnalyticsEnabled(false) }
        sdk.close(); http.failConsent = false
        val before = http.calls.size
        // Automatic bootstrap keeps the installation unregistered.
        val restarted = make(http, dispatcher)
        restarted.initializeLocally(config.copy(attributionEnabled = false), resume = false); restarted.refresh()
        // The renewal itself carries the opt-out, without re-registering push.
        val renewal = http.calls.drop(before).single { it.method == "POST" && it.url.endsWith("/installations") }.body!!
        assertFalse(renewal.getBoolean("analytics_enabled"))
        assertFalse(renewal.has("push"))
        assertFalse(PushStorage(app, Clock.systemUTC()) { key }.consentDirty)
        assertEquals(AssociationStatus.UNREGISTERED, restarted.state().value.association)
    }

    @Test fun logoutRevokesTheInstallationThatRenewalRotatedTo() = runTest {
        val http = Http(); val sdk = make(http, UnconfinedTestDispatcher(testScheduler))
        sdk.initialize(config.copy(attributionEnabled = false))
        val original = sdk.state().value.installationId!!
        http.rejectBearerOnce = "?scope=installation"; http.loseInstallationOnce = true
        sdk.logout(); advanceUntilIdle()
        val deletes = http.calls.filter { it.method == "DELETE" }
        assertEquals(2, deletes.size)
        assertTrue(deletes.first().url.contains("/installations/$original?"))
        assertFalse(deletes.last().url.contains(original))
        assertNull(sdk.state().value.error)
    }

    @Test fun navigationTrackingNeverCrashesTheHost() = runTest {
        @Navigator.Name("test") class TestNavigator : Navigator<NavDestination>() {
            override fun createDestination() = NavDestination(this)
        }
        val http = Http(); val sdk = make(http, UnconfinedTestDispatcher(testScheduler))
        val controller = NavController(app).apply { navigatorProvider.addNavigator(TestNavigator()) }
        val long = "detail/" + "x".repeat(250)
        controller.graph = controller.createGraph(startDestination = "home") {
            destination(NavDestinationBuilder(provider[TestNavigator::class], "home"))
            destination(NavDestinationBuilder(provider[TestNavigator::class], "next"))
            destination(NavDestinationBuilder(provider[TestNavigator::class], long))
        }
        // Not initialized yet: the first destination is reported immediately on attach.
        val tracking = sdk.trackNavigation(controller, this); advanceUntilIdle()
        sdk.initialize(config.copy(attributionEnabled = false))
        controller.navigate(long); advanceUntilIdle()
        controller.navigate("next"); advanceUntilIdle()
        tracking.close(); advanceUntilIdle()
        val pages = http.calls.filter { it.url.endsWith("/activity-events") }.map { it.body!!.getString("page_name") }
        assertEquals(listOf("next"), pages)
    }

    @Test fun logoutRevokesAnalyticsWithPushUnavailableAndBothControlsDisabled() = runTest {
        val http = Http(); val sdk = make(http, UnconfinedTestDispatcher(testScheduler), PushTokenSource { error("unavailable") })
        sdk.initialize(config.copy(attributionEnabled = false))
        sdk.setAnalyticsEnabled(false)
        val previous = sdk.state().value.installationId
        sdk.logout(); advanceUntilIdle()
        assertTrue(http.calls.any { it.method == "DELETE" && it.url.endsWith("/installations/$previous?scope=installation") })
    }

    @Test fun pendingAnonymousAttributionCanRetryAfterFirstIdentify() = runTest {
        val http = Http().apply { failAttribution = true }
        val attempts = AtomicInteger()
        val source = InstallReferrerSource {
            attempts.incrementAndGet()
            ReferrerResult.Captured(JSONObject().put("referrer", "utm_source=example")
                .put("referrer_click_timestamp_seconds", 1).put("install_begin_timestamp_seconds", 2))
        }
        val sdk = make(http, UnconfinedTestDispatcher(testScheduler), referrer = source)
        sdk.initialize(config)
        val failedAttempts = http.calls.count { it.url.endsWith("/attributions") }
        assertTrue(failedAttempts > 0)
        http.failAttribution = false
        sdk.identify(PushIdentity("Alice", "alice@example.com"))
        assertTrue(http.calls.count { it.url.endsWith("/attributions") } > failedAttempts)
        assertEquals(2, attempts.get())
    }

    @Test fun pendingAttributionNeverTransfersAcrossAccountSwitchOrRestart() = runTest {
        val http = Http().apply { failAttribution = true }
        val attempts = AtomicInteger()
        val source = InstallReferrerSource {
            attempts.incrementAndGet()
            ReferrerResult.Captured(JSONObject().put("referrer", "utm_source=example")
                .put("referrer_click_timestamp_seconds", 1).put("install_begin_timestamp_seconds", 2))
        }
        val dispatcher = UnconfinedTestDispatcher(testScheduler)
        val sdk = make(http, dispatcher, referrer = source)
        sdk.initialize(config)
        sdk.identify(PushIdentity("Alice", "alice@example.com"))
        val captures = attempts.get(); val submissions = http.calls.count { it.url.endsWith("/attributions") }
        sdk.setAttributionEnabled(false)
        sdk.identify(PushIdentity("Bob", "bob@example.com"))
        http.failAttribution = false; sdk.setAttributionEnabled(true); advanceUntilIdle()
        assertEquals(captures, attempts.get())
        assertEquals(submissions, http.calls.count { it.url.endsWith("/attributions") })
        sdk.close()
        val restarted = make(http, dispatcher, referrer = source)
        restarted.initialize(config); restarted.identify(PushIdentity("Bob", "bob@example.com"))
        assertEquals(captures, attempts.get())
        assertEquals(submissions, http.calls.count { it.url.endsWith("/attributions") })
    }

    @Test fun pendingAttributionIsAbandonedAtLogoutEvenWhenDisabled() = runTest {
        val http = Http().apply { failAttribution = true }
        val attempts = AtomicInteger()
        val source = InstallReferrerSource {
            attempts.incrementAndGet()
            ReferrerResult.Captured(JSONObject().put("referrer", "utm_source=example")
                .put("referrer_click_timestamp_seconds", 1).put("install_begin_timestamp_seconds", 2))
        }
        val sdk = make(http, UnconfinedTestDispatcher(testScheduler), referrer = source)
        sdk.initialize(config); sdk.identify(PushIdentity("Alice", "alice@example.com"))
        val captures = attempts.get(); val submissions = http.calls.count { it.url.endsWith("/attributions") }
        sdk.setAttributionEnabled(false); sdk.logout()
        http.failAttribution = false; sdk.setAttributionEnabled(true); advanceUntilIdle()
        sdk.identify(PushIdentity("Bob", "bob@example.com"))
        assertEquals(captures, attempts.get())
        assertEquals(submissions, http.calls.count { it.url.endsWith("/attributions") })
    }

    @Test fun logoutAbandonsInFlightReferrerBeforeNextAccount() = runTest {
        val http = Http(); val waiting = CompletableDeferred<ReferrerResult>(); val attempts = AtomicInteger()
        val source = InstallReferrerSource { attempts.incrementAndGet(); waiting.await() }
        val sdk = make(http, UnconfinedTestDispatcher(testScheduler), referrer = source)
        val initializing = async(start = CoroutineStart.UNDISPATCHED) { sdk.initialize(config) }
        assertEquals(1, attempts.get())
        sdk.setAttributionEnabled(false)
        sdk.logout()
        waiting.complete(ReferrerResult.Captured(JSONObject().put("referrer", "utm_source=example")
            .put("referrer_click_timestamp_seconds", 1).put("install_begin_timestamp_seconds", 2)))
        initializing.await()
        sdk.setAttributionEnabled(true); advanceUntilIdle()
        sdk.identify(PushIdentity("Bob", "bob@example.com"))
        assertEquals(1, attempts.get())
        assertTrue(http.calls.none { it.url.endsWith("/attributions") })
    }

    @Test fun attributionRetriesAndPersistsAcrossLogoutRotation() = runTest {
        val http = Http(); val attempts = AtomicInteger()
        val source = InstallReferrerSource {
            if (attempts.incrementAndGet() == 1) ReferrerResult.Retry else ReferrerResult.Captured(JSONObject()
                .put("referrer", "utm_source=meta&encrypted_data=a%2Bb%3D").put("referrer_click_timestamp_seconds", 1)
                .put("install_begin_timestamp_seconds", 2))
        }
        val sdk = make(http, UnconfinedTestDispatcher(testScheduler), referrer = source)
        // Attribution runs after registration, so its referrer retry delay elapses in the background.
        sdk.initialize(config); advanceUntilIdle()
        val attribution = http.calls.first { it.url.endsWith("/attributions") }.body!!
        val marker = attribution.getString("app_install_id"); val installation = sdk.state().value.installationId
        assertEquals("utm_source=meta&encrypted_data=a%2Bb%3D", attribution.getJSONObject("payload").getString("referrer"))
        sdk.logout(); advanceUntilIdle()
        assertNotEquals(installation, sdk.state().value.installationId)
        assertEquals(1, http.calls.count { it.url.endsWith("/attributions") })
        assertEquals(marker, PushStorage(app, Clock.systemUTC()) { key }.appInstallId)
        assertTrue(http.calls.any { it.method == "DELETE" && it.url.endsWith("?scope=installation") })
    }
    @Test fun attributionSendsTheSameDeviceIdAsActivity() = runTest {
        Settings.Secure.putString(app.contentResolver, Settings.Secure.ANDROID_ID, "android-test-id")
        val source = InstallReferrerSource { ReferrerResult.Captured(JSONObject().put("referrer", "utm_source=example")) }
        val http = Http(); val sdk = make(http, UnconfinedTestDispatcher(testScheduler), referrer = source)
        sdk.initialize(config); sdk.trackEvent("purchase", emptyMap()); advanceUntilIdle()
        val attribution = http.calls.single { it.url.endsWith("/attributions") }.body!!
        val activity = http.calls.last { it.url.endsWith("/activity-events") }.body!!
        assertEquals("android-test-id", attribution.getString("device_id"))
        assertEquals(activity.getString("device_id"), attribution.getString("device_id"))
    }

    @Test fun attributionOmitsDeviceIdWhenDeviceInfoIsDisabled() = runTest {
        Settings.Secure.putString(app.contentResolver, Settings.Secure.ANDROID_ID, "android-test-id")
        val source = InstallReferrerSource { ReferrerResult.Captured(JSONObject().put("referrer", "utm_source=example")) }
        val http = Http(); val sdk = make(http, UnconfinedTestDispatcher(testScheduler), referrer = source)
        sdk.initialize(config.copy(disableTrackDeviceInfo = true)); advanceUntilIdle()
        assertTrue(http.calls.single { it.url.endsWith("/attributions") }.body!!.isNull("device_id"))
    }

    @Test fun trackingOnlyNeverTouchesFirebaseOrNotifications() = runTest {
        val http = Http(); var tokenCalls = 0
        val sdk = make(http, UnconfinedTestDispatcher(testScheduler), PushTokenSource { tokenCalls++; "token" })
        val trackingOnly = PushClientConfiguration("https://api.example.com", "app_store", "key", app.packageName,
            attributionEnabled = false, automaticPageTrackingEnabled = false, pushEnabled = false)
        val state = sdk.initialize(trackingOnly); advanceUntilIdle()
        assertEquals(InitializationStatus.READY, state.initialization)
        assertEquals(AssociationStatus.ANONYMOUS, state.association)
        assertEquals(SyncStatus.SYNCED, state.sync)
        assertEquals(ProviderStatus.UNAVAILABLE, state.provider)
        assertNull(state.error)
        sdk.trackEvent("checkout_started"); sdk.identify(PushIdentity("Alice", "alice@example.com")); sdk.refresh(); advanceUntilIdle()
        sdk.onNewToken("late-token"); advanceUntilIdle()
        assertEquals(0, tokenCalls)
        assertEquals(AssociationStatus.IDENTIFIED, sdk.state().value.association)
        assertTrue(http.calls.any { it.url.endsWith("/activity-events") })
        assertTrue(http.calls.any { it.url.endsWith("/identity") && !it.body!!.has("push") })
        assertFalse(http.calls.any { it.method == "PUT" && it.url.contains("/installations/") && !it.url.endsWith("/consent") })
        assertFalse(http.calls.any { it.body?.has("push") == true || it.body?.has("token") == true })
        val manager = app.getSystemService(android.app.NotificationManager::class.java)
        assertTrue(manager.notificationChannels.isEmpty())
        // Another FCM service in the app receives messages instead of Cekat's.
        assertEquals(android.content.pm.PackageManager.COMPONENT_ENABLED_STATE_DISABLED, messagingServiceState())
    }

    private fun messagingServiceState() = app.packageManager.getComponentEnabledSetting(
        android.content.ComponentName(app, CekatFirebaseMessagingService::class.java))

    @Test fun enablingPushLaterEnrollsTheSameTrackingInstallation() = runTest {
        val http = Http()
        val trackingOnly = PushClientConfiguration("https://api.example.com", "app_store", "key", app.packageName,
            attributionEnabled = false, automaticPageTrackingEnabled = false, pushEnabled = false)
        val first = make(http, UnconfinedTestDispatcher(testScheduler))
        first.initialize(trackingOnly); first.trackEvent("checkout_started"); advanceUntilIdle()
        val installation = first.state().value.installationId!!
        assertEquals(android.content.pm.PackageManager.COMPONENT_ENABLED_STATE_DISABLED, messagingServiceState())
        first.close(); clients.remove(first)
        // The next app version turns push on; the installation, its secret and its history carry over.
        val upgraded = make(http, UnconfinedTestDispatcher(testScheduler))
        val state = upgraded.initialize(config.copy(attributionEnabled = false)); advanceUntilIdle()
        assertEquals(installation, state.installationId)
        assertEquals(ProviderStatus.READY, state.provider)
        assertEquals(android.content.pm.PackageManager.COMPONENT_ENABLED_STATE_DEFAULT, messagingServiceState())
        val promotion = http.calls.last { it.method == "PUT" && it.url.endsWith("/installations/$installation") }
        assertEquals("token", promotion.body!!.getString("token"))
        assertTrue(http.calls.none { it.method == "DELETE" })
    }

    @Test fun unregisterWorksInTrackingOnlyMode() = runTest {
        val http = Http()
        val sdk = make(http, UnconfinedTestDispatcher(testScheduler))
        sdk.initialize(config.copy(attributionEnabled = false, pushEnabled = false)); advanceUntilIdle()
        assertEquals(AssociationStatus.UNREGISTERED, sdk.unregister().association)
        assertFalse(http.calls.any { it.body?.has("token") == true })
    }
}
