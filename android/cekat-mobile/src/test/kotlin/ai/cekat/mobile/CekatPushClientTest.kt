package ai.cekat.mobile

import android.Manifest
import android.app.Activity
import android.app.Application
import android.app.NotificationManager
import android.content.ComponentName
import android.content.Intent
import android.content.pm.ActivityInfo
import android.content.pm.ApplicationInfo
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.provider.Settings
import android.os.Bundle
import androidx.test.core.app.ApplicationProvider
import com.google.firebase.messaging.RemoteMessage
import java.net.ServerSocket
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.time.Clock
import java.time.Instant
import java.time.ZoneId
import java.time.ZoneOffset
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotEquals
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.async
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.launch
import kotlinx.coroutines.delay
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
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
import org.robolectric.shadows.ShadowBuild

@OptIn(ExperimentalCoroutinesApi::class)
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [33])
class CekatPushClientTest {
    private lateinit var app: Application
    private lateinit var config: PushClientConfiguration
    private lateinit var key: SecretKey
    private val clients = mutableListOf<CekatPushClient>()
    private class MutableClock(var now: Instant = Instant.parse("2026-10-22T12:00:00Z")) : Clock() {
        override fun instant() = now
        override fun getZone(): ZoneId = ZoneOffset.UTC
        override fun withZone(zone: ZoneId): Clock = this
    }
    private val clock = MutableClock()
    private val appId = "c2525141-0000-4000-8000-000000000001"
    private val alice = PushIdentity("Alice", "alice@example.com")
    private val bob = PushIdentity("Bob", "bob@example.com")
    @Before fun setup() {
        app = ApplicationProvider.getApplicationContext()
        app.getSharedPreferences("dev.cekat.mobile.push", 0).edit().clear().commit()
        app.applicationInfo.flags = app.applicationInfo.flags or ApplicationInfo.FLAG_DEBUGGABLE
        val activity = ActivityInfo().apply {
            packageName = app.packageName; name = "${app.packageName}.HostActivity"
            applicationInfo = app.applicationInfo; enabled = true; exported = false
        }
        shadowOf(app.packageManager).addOrUpdateActivity(activity)
        shadowOf(app).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        val manager = app.getSystemService(NotificationManager::class.java)
        shadowOf(manager).setNotificationsEnabled(true)
        manager.activeNotifications.forEach { manager.cancel(it.tag, it.id) }
        key = KeyGenerator.getInstance("AES").apply { init(256) }.generateKey()
        config = PushClientConfiguration("https://api.example.com", "app_store", "sdk_v1_key", app.packageName,
            android.R.drawable.ic_dialog_info, activity.name, channels = listOf(PushNotificationChannel("orders", "Orders"),
                PushNotificationChannel("promotions", "Promotions")), defaultChannelId = "orders",
            eventMetadata = { payload -> payload.data.filterKeys { it == "order_number" } },
            analyticsEnabled = false, attributionEnabled = false)
    }
    @After fun teardown() { clients.forEach { it.close() }; NotificationImages.loader = defaultImageLoader }
    private val defaultImageLoader = NotificationImages.loader
    private data class Call(val method: String, val url: String, val headers: Map<String, String>, val body: String?)
    private inner class Http : PushHttpTransport {
        val calls = mutableListOf<Call>()
        val secrets = mutableMapOf<String, String>()
        val identified = mutableSetOf<String>()
        var count = 0
        var responder: (suspend (Call) -> PushHttpResponse?)? = null
        override suspend fun execute(method: String, url: String, headers: Map<String, String>, body: String?, isCurrent: () -> Boolean): PushHttpResponse {
            check(isCurrent())
            val call = Call(method, url, headers, body).also { calls.add(it) }
            responder?.invoke(call)?.let { return it }
            val json = body?.let(::JSONObject)
            return when {
                url.endsWith("/config") -> response(200, JSONObject().put("app_id", appId).put("android_application_id", app.packageName).put("sdk_key_version", 1))
                method == "DELETE" -> PushHttpResponse(204, "")
                url.endsWith("/preferences") -> response(200, JSONObject().put("version", json!!.getLong("version")))
                url.endsWith("/events") -> response(202, JSONObject().put("state", "recorded"))
                method == "PUT" -> response(200, JSONObject().put("client_installation_id", url.substringAfterLast('/')))
                else -> {
                    val id = json!!.getString("installation_id")
                    if (url.endsWith("/installations") && id in identified) return error(409, "installation_identified")
                    if (url.endsWith("/identity")) identified.add(id)
                    val new = !secrets.containsKey(id)
                    val secret = secrets.getOrPut(id) { "a".repeat(64) }
                    val data = JSONObject().put("state", "registered").put("installation_id", id)
                        .put("installation_session", "session-${++count}").put("expires_in_seconds", 900)
                    if (new) data.put("installation_secret", secret)
                    response(if (new || url.endsWith("/identity")) 201 else 200, data)
                }
            }
        }
    }
    private fun response(status: Int, data: JSONObject) = PushHttpResponse(status, JSONObject().put("success", true).put("data", data).toString())
    private fun error(status: Int, code: String) = PushHttpResponse(status, """{"success":false,"data":{"code":"$code"}}""")
    private fun client(http: PushHttpTransport, dispatcher: kotlinx.coroutines.CoroutineDispatcher,
        tokens: PushTokenSource = PushTokenSource { "fcm-token" }) = CekatPushClient(app, http, tokens, clock, dispatcher, encryptionKey = { key }).also { clients.add(it) }
    private fun storage() = PushStorage(app, clock) { key }
    private fun data(category: String = "orders") = mapOf("category" to category, "order_number" to "ORD-1", "deep_link" to "mailto:shop@example.com", "custom" to "all fields stay")
    private fun message(id: String, data: Map<String, String> = data()) = RemoteMessage.Builder("recipient").setMessageId(id).setData(data).build()
    private fun launchIntent(id: String, data: Map<String, String> = data()) = Intent().apply {
        data.forEach { (key, value) -> putExtra(key, value) }
        putExtra("google.message_id", id); putExtra("gcm.n.title", "Provider title"); putExtra("from", "sender"); putExtra("collapse_key", "provider-collapse")
    }
    @Test fun anonymousInitializationUsesConfigAndRegistrationAndEncryptsSecret() = runTest {
        val http = Http()
        val sdk = client(http, UnconfinedTestDispatcher(testScheduler))
        val state = sdk.initialize(config)
        assertEquals(AssociationStatus.ANONYMOUS, state.association)
        assertEquals(SyncStatus.SYNCED, state.sync)
        assertEquals(listOf("GET", "POST"), http.calls.map { it.method })
        assertEquals("https://api.example.com/v1/sdk/apps/app_store/config", http.calls.first().url)
        assertEquals(mapOf("X-Cekat-SDK-Key" to "sdk_v1_key"), http.calls.first().headers)
        val registration = JSONObject(http.calls.last().body!!)
        assertEquals(setOf("installation_id", "push", "analytics_enabled"), registration.keys().asSequence().toSet())
        val push = registration.getJSONObject("push")
        assertEquals("fcm-token", push.getString("token")); assertEquals("authorized", push.getString("os_authorization"))
        assertFalse(push.has("schema_version")); assertFalse(push.has("provider")); assertFalse(push.has("authorization"))
        assertEquals(setOf("orders", "promotions"), push.getJSONObject("channel_states").keys().asSequence().toSet())
        assertEquals("a".repeat(64), storage().installationSecret)
        val persisted = app.getSharedPreferences("dev.cekat.mobile.push", 0).all.values.joinToString()
        assertFalse(persisted.contains("a".repeat(64))); assertFalse(persisted.contains("session-")); assertFalse(persisted.contains("fcm-token"))
        assertEquals(storage().installationId, state.installationId)
    }
    @Test @Config(sdk = [24, 33]) fun registrationFallsBackToPackageVersionCode() = runTest {
        val packageManager = shadowOf(app.packageManager)
        val info = app.packageManager.getPackageInfo(app.packageName, 0)
        info.versionName = ""
        @Suppress("DEPRECATION")
        info.versionCode = 42
        packageManager.installPackage(info)
        packageManager.addOrUpdateActivity(ActivityInfo().apply {
            packageName = app.packageName; name = config.launchActivityClassName
            applicationInfo = app.applicationInfo; enabled = true; exported = false
        })
        val http = Http(); val sdk = client(http, UnconfinedTestDispatcher(testScheduler))
        sdk.initialize(config)
        assertEquals("42", JSONObject(http.calls.last().body!!).getJSONObject("push").getString("application_version"))
    }
    @Test fun leanbackDeviceDoesNotReportPhoneOrTablet() {
        shadowOf(app.packageManager).setSystemFeature(PackageManager.FEATURE_LEANBACK, true)
        try {
            val push = JSONObject(); addDeviceInfo(app, push)
            assertFalse(push.has("device_type"))
        } finally {
            shadowOf(app.packageManager).setSystemFeature(PackageManager.FEATURE_LEANBACK, false)
        }
    }
    @Test fun deviceInfoIsSentForRegistrationIdentityAndRefresh() = runTest {
        Settings.Secure.putString(app.contentResolver, Settings.Secure.ANDROID_ID, "android-test-id")
        ShadowBuild.setManufacturer("Example Manufacturer")
        ShadowBuild.setModel("Example Model")
        val http = Http(); val sdk = client(http, UnconfinedTestDispatcher(testScheduler))
        sdk.initialize(config)
        fun assertDetails(push: JSONObject) {
            assertEquals("android-test-id", push.getString("device_id"))
            assertFalse(storage().installationId == push.getString("device_id"))
            assertEquals("Example Manufacturer", push.getString("device_manufacturer"))
            assertEquals("Example Model", push.getString("device_model"))
            assertEquals(if (app.resources.configuration.smallestScreenWidthDp >= 600) "tablet" else "phone", push.getString("device_type"))
        }
        assertDetails(JSONObject(http.calls.last().body!!).getJSONObject("push"))
        sdk.identify(alice)
        assertDetails(JSONObject(http.calls.last().body!!).getJSONObject("push"))
        sdk.onNewToken("new-token")
        assertDetails(JSONObject(http.calls.last().body!!))
    }
    @Test fun disabledDeviceInfoIsOmittedAndPersistsAcrossRestart() = runTest {
        Settings.Secure.putString(app.contentResolver, Settings.Secure.ANDROID_ID, "android-test-id")
        val http = Http(); val dispatcher = UnconfinedTestDispatcher(testScheduler)
        val sdk = client(http, dispatcher)
        sdk.initialize(config)
        sdk.initialize(config.copy(disableTrackDeviceInfo = true))
        fun assertOmitted(push: JSONObject) {
            listOf("device_id", "device_manufacturer", "device_model", "device_type").forEach { assertFalse(push.has(it)) }
            assertTrue(push.has("token"))
        }
        assertOmitted(JSONObject(http.calls.last().body!!))
        assertTrue(storage().configuration()!!.disableTrackDeviceInfo)
        sdk.identify(alice)
        assertOmitted(JSONObject(http.calls.last().body!!).getJSONObject("push"))
        sdk.onNewToken("new-token")
        assertOmitted(JSONObject(http.calls.last().body!!))
        sdk.logout()
        assertOmitted(JSONObject(http.calls.last().body!!).getJSONObject("push"))
        sdk.close()
        val restored = storage().configuration()!!
        val restarted = client(http, dispatcher)
        restarted.initialize(restored)
        assertOmitted(JSONObject(http.calls.last().body!!).getJSONObject("push"))
        restarted.onNewToken("restart-token")
        assertOmitted(JSONObject(http.calls.last().body!!))
        restarted.logout()
        assertOmitted(JSONObject(http.calls.last().body!!).getJSONObject("push"))
    }
    @Test fun oldStoredConfigurationEnablesDeviceInfoByDefault() {
        val storage = storage()
        storage.saveConfiguration(config.copy(disableTrackDeviceInfo = true))
        val prefs = app.getSharedPreferences("dev.cekat.mobile.push", 0)
        val json = JSONObject(prefs.getString("configuration", null)!!).apply { remove("disableTrackDeviceInfo") }
        prefs.edit().putString("configuration", json.toString()).commit()
        assertFalse(storage.configuration()!!.disableTrackDeviceInfo)
    }
    @Test fun androidDeviceInfoHandlesUnavailableIdentifiersAndUnsupportedTypes() {
        val wrapped = object : android.content.ContextWrapper(app) {
            override fun getContentResolver(): android.content.ContentResolver = throw SecurityException("unavailable")
        }
        val push = JSONObject()
        addDeviceInfo(wrapped, push)
        assertFalse(push.has("device_id"))
        assertTrue(push.has("device_type"))
        val configuration = Configuration(app.resources.configuration)
        val original = app.resources.configuration.uiMode
        try {
            configuration.uiMode = Configuration.UI_MODE_TYPE_TELEVISION
            app.resources.updateConfiguration(configuration, app.resources.displayMetrics)
            val tv = JSONObject(); addDeviceInfo(app, tv)
            assertFalse(tv.has("device_type"))
        } finally {
            configuration.uiMode = original
            app.resources.updateConfiguration(configuration, app.resources.displayMetrics)
        }
    }
    @Test fun androidDeviceInfoOmitsInvalidAndBoundsUtf8Values() {
        Settings.Secure.putString(app.contentResolver, Settings.Secure.ANDROID_ID, " ")
        ShadowBuild.setManufacturer(" ")
        ShadowBuild.setModel("é".repeat(51))
        val push = JSONObject(); addDeviceInfo(app, push)
        assertFalse(push.has("device_id"))
        assertFalse(push.has("device_manufacturer"))
        assertEquals("é".repeat(50), push.getString("device_model"))
        Settings.Secure.putString(app.contentResolver, Settings.Secure.ANDROID_ID, "é".repeat(51))
        val oversizedId = JSONObject(); addDeviceInfo(app, oversizedId)
        assertFalse(oversizedId.has("device_id"))
        assertEquals("é".repeat(50), oversizedId.getString("device_model"))
        ShadowBuild.setModel("\uD800")
        val invalid = JSONObject(); addDeviceInfo(app, invalid)
        assertFalse(invalid.has("device_model"))
    }
    @Test fun androidDeviceTypeUsesSmallestWidth() {
        val configuration = Configuration(app.resources.configuration)
        val original = configuration.smallestScreenWidthDp
        try {
            configuration.smallestScreenWidthDp = 599
            app.resources.updateConfiguration(configuration, app.resources.displayMetrics)
            val phone = JSONObject(); addDeviceInfo(app, phone)
            assertEquals("phone", phone.getString("device_type"))
            configuration.smallestScreenWidthDp = 600
            app.resources.updateConfiguration(configuration, app.resources.displayMetrics)
            val tablet = JSONObject(); addDeviceInfo(app, tablet)
            assertEquals("tablet", tablet.getString("device_type"))
        } finally {
            configuration.smallestScreenWidthDp = original
            app.resources.updateConfiguration(configuration, app.resources.displayMetrics)
        }
    }
    @Test fun refreshUsesAppIdBearerAndExpiredAnonymousRenewalUsesSecret() = runTest {
        val http = Http(); val sdk = client(http, UnconfinedTestDispatcher(testScheduler)); sdk.initialize(config)
        sdk.onNewToken("x".repeat(8192))
        val refresh = http.calls.last()
        assertEquals("PUT", refresh.method); assertTrue(refresh.url.contains("/sdk/apps/$appId/installations/"))
        assertEquals(mapOf("Authorization" to "Bearer session-1"), refresh.headers)
        assertEquals(8192, JSONObject(refresh.body!!).getString("token").length)
        assertFalse(JSONObject(refresh.body!!).has("push"))
        clock.now = clock.now.plusSeconds(901); sdk.refresh()
        assertEquals("POST", http.calls.last().method)
        assertEquals("a".repeat(64), http.calls.last().headers["X-Cekat-Installation-Secret"])
        sdk.refresh(); assertEquals("Bearer session-2", http.calls.last().headers["Authorization"])
    }
    @Test fun providerCallbackDuringFetchWinsOverStaleFetchResult() = runTest {
        val http = Http(); val token = CompletableDeferred<String>()
        val sdk = client(http, UnconfinedTestDispatcher(testScheduler), PushTokenSource { token.await() })
        val initialization = launch(start = CoroutineStart.UNDISPATCHED) { sdk.initialize(config) }
        val rotation = launch(start = CoroutineStart.UNDISPATCHED) { sdk.onNewToken("latest-token") }
        token.complete("stale-token"); initialization.join(); rotation.join()
        val registration = http.calls.first { it.method == "POST" }
        assertEquals("latest-token", JSONObject(registration.body!!).getJSONObject("push").getString("token"))
        assertEquals("latest-token", JSONObject(http.calls.last().body!!).getString("token"))
    }
    @Test fun rotationDuringRenewalAlwaysUpdatesServerAfterOlderRenewalCompletes() = runTest {
        val http = Http(); val sdk = client(http, UnconfinedTestDispatcher(testScheduler)); sdk.initialize(config)
        clock.now = clock.now.plusSeconds(901)
        val waiting = CompletableDeferred<PushHttpResponse>(); var first = true
        http.responder = { if (it.method == "POST" && first) { first = false; waiting.await() } else null }
        val renewal = launch(start = CoroutineStart.UNDISPATCHED) { sdk.refresh() }
        val rotation = launch(start = CoroutineStart.UNDISPATCHED) { sdk.onNewToken("rotated-token") }
        waiting.complete(response(200, JSONObject().put("state", "registered").put("installation_id", storage().installationId)
            .put("installation_session", "renewed-session").put("expires_in_seconds", 900)))
        renewal.join(); rotation.join()
        assertEquals("PUT", http.calls.last().method)
        assertEquals("rotated-token", JSONObject(http.calls.last().body!!).getString("token"))
        assertEquals("Bearer renewed-session", http.calls.last().headers["Authorization"])
    }
    @Test fun identifiedRenewalUsesIdentityAndPreferencesPersistAcrossUsers() = runTest {
        val http = Http(); val sdk = client(http, UnconfinedTestDispatcher(testScheduler)); sdk.initialize(config)
        assertEquals(AssociationStatus.IDENTIFIED, sdk.identify(alice).association)
        val identity = http.calls.last(); assertTrue(identity.url.endsWith("/identity"))
        assertEquals(setOf("X-Cekat-SDK-Key", "X-Cekat-Installation-Secret"), identity.headers.keys)
        assertEquals("Alice", JSONObject(identity.body!!).getJSONObject("identity").getString("display_name"))
        sdk.setPreferences(mapOf("arbitrary_category" to false)); sdk.setPreferences(mapOf("orders" to true))
        assertEquals(2L, storage().preferenceVersion)
        clock.now = clock.now.plusSeconds(901); sdk.refresh(); assertTrue(http.calls.last().url.endsWith("/identity"))
        sdk.close(); val restarted = client(http, UnconfinedTestDispatcher(testScheduler)); restarted.initialize(config); restarted.identify(alice)
        assertEquals(2L, restarted.state().value.preferenceVersion)
        restarted.identify(bob); assertEquals(2L, storage().preferenceVersion)
        assertEquals(3L, restarted.setPreferences(mapOf("orders" to false)).preferenceVersion)
        val request = JSONObject(http.calls.last().body!!)
        assertEquals(setOf("version", "categories"), request.keys().asSequence().toSet())
    }
    @Test fun identityFirstCreatesMissingInstallationBeforeIdentifyAfterProviderRecovery() = runTest {
        val http = Http(); var available = false
        val sdk = client(http, UnconfinedTestDispatcher(testScheduler), PushTokenSource { if (!available) error("offline") else "fcm" })
        assertEquals(PushErrorCode.PROVIDER, sdk.initialize(config).error?.code)
        available = true; sdk.identify(alice)
        assertEquals(listOf("GET", "POST", "POST"), http.calls.map { it.method })
        assertTrue(http.calls.last().url.endsWith("/identity")); assertNull(http.calls[1].headers["X-Cekat-Installation-Secret"])
        assertNotNull(http.calls[2].headers["X-Cekat-Installation-Secret"])
    }
    @Test fun signedProviderFetchesFreshOnIdentityErrorAndNoOidcClaimsRequired() = runTest {
        val http = Http(); val sdk = client(http, UnconfinedTestDispatcher(testScheduler)); sdk.initialize(config)
        var tokens = 0; var invalidations = 0
        val provider = object : IdentityTokenProvider {
            override val identityIdentifier = "account-alice"
            override suspend fun identityToken(): String { tokens++; return "business.jwt.$tokens" }
            override suspend fun invalidateIdentityToken() { invalidations++ }
        }
        var invalid = true
        http.responder = { if (it.url.endsWith("/identity") && invalid) { invalid = false; error(401, "identity_token_invalid") } else null }
        assertEquals(AssociationStatus.IDENTIFIED, sdk.identify(provider).association)
        assertEquals(2, tokens); assertEquals(1, invalidations)
        val request = JSONObject(http.calls.last().body!!)
        assertEquals("business.jwt.2", request.getString("identity_token")); assertFalse(request.has("identity"))
    }
    @Test fun session401RenewsThenReplaysSameFlatRequest() = runTest {
        val http = Http(); val sdk = client(http, UnconfinedTestDispatcher(testScheduler)); sdk.initialize(config); sdk.identify(alice)
        var expired = true
        http.responder = { if (it.method == "PUT" && expired) { expired = false; error(401, "unauthorized") } else null }
        sdk.refresh()
        assertEquals(listOf("PUT", "POST", "PUT"), http.calls.takeLast(3).map { it.method })
        assertEquals(http.calls[http.calls.size - 3].body, http.calls.last().body)
        assertTrue(http.calls[http.calls.size - 2].url.endsWith("/identity"))
    }
    @Test fun invalidSecretRotatesThenRegistersFresh() = runTest {
        val http = Http(); val sdk = client(http, UnconfinedTestDispatcher(testScheduler)); sdk.initialize(config)
        val previous = storage().installationId; clock.now = clock.now.plusSeconds(901)
        var invalid = true
        http.responder = { if (it.method == "POST" && invalid) { invalid = false; error(401, "installation_secret_invalid") } else null }
        assertEquals(AssociationStatus.ANONYMOUS, sdk.refresh().association)
        assertFalse(previous == storage().installationId); assertNull(http.calls.last().headers["X-Cekat-Installation-Secret"])
    }
    @Test fun lateIdentityCannotApplyAfterReplacement() = runTest {
        val http = Http(); val sdk = client(http, UnconfinedTestDispatcher(testScheduler)); sdk.initialize(config)
        val waiting = CompletableDeferred<PushHttpResponse>(); var first = true
        http.responder = { if (it.url.endsWith("/identity") && first) { first = false; waiting.await() } else null }
        val old = launch(start = CoroutineStart.UNDISPATCHED) { sdk.identify(alice) }
        assertEquals(AssociationStatus.IDENTIFIED, sdk.identify(bob).association)
        waiting.complete(PushHttpResponse(201, "invalid stale response")); old.join()
        assertEquals(identityFingerprint(bob.email, bob.phone), storage().fingerprint); assertNull(sdk.state().value.error)
    }
    @Test fun lateProviderResultCannotApplyAfterClose() = runTest {
        val http = Http(); val token = CompletableDeferred<String>()
        val sdk = client(http, UnconfinedTestDispatcher(testScheduler), PushTokenSource { token.await() })
        val initialization = launch(start = CoroutineStart.UNDISPATCHED) { sdk.initialize(config) }
        sdk.close(); token.complete("stale-provider-token"); initialization.join()
        assertEquals(InitializationStatus.CLOSED, sdk.state().value.initialization)
        assertTrue(http.calls.none { it.method == "POST" })
    }
    @Test fun cancellationAfterLogoutCannotRestorePriorAssociation() = runTest {
        val http = Http(); val sdk = client(http, UnconfinedTestDispatcher(testScheduler)); sdk.initialize(config)
        val waiting = CompletableDeferred<PushHttpResponse>(); var first = true
        http.responder = { if (it.url.endsWith("/identity") && first) { first = false; waiting.await() } else null }
        val identifying = launch(start = CoroutineStart.UNDISPATCHED) { sdk.identify(alice) }
        val previous = storage().installationId
        assertEquals(AssociationStatus.ANONYMOUS, sdk.logout().association)
        waiting.complete(PushHttpResponse(201, "stale-response")); identifying.join()
        assertFalse(previous == storage().installationId); assertEquals("anonymous", storage().fingerprint)
        assertNull(sdk.state().value.error)
    }
    @Test fun changedSignedAccountFailsClosedUntilExplicitIdentify() = runTest {
        val http = Http(); val sdk = client(http, UnconfinedTestDispatcher(testScheduler)); sdk.initialize(config)
        var account = "alice"
        val provider = object : IdentityTokenProvider {
            override val identityIdentifier get() = account
            override suspend fun identityToken() = "signed"
            override suspend fun invalidateIdentityToken() {}
        }
        sdk.identify(provider); val count = http.calls.size; account = "bob"; sdk.refresh()
        assertEquals(count, http.calls.size); assertEquals(PushErrorCode.AUTHENTICATION, sdk.state().value.error?.code)
        sdk.onNewToken("new-token"); assertEquals(count, http.calls.size)
        assertEquals(AssociationStatus.IDENTIFIED, sdk.identify(provider).association)
    }
    @Test fun signedAccountChangedDuringTokenAwaitCannotBindReplacement() = runTest {
        val http = Http(); val sdk = client(http, UnconfinedTestDispatcher(testScheduler)); sdk.initialize(config)
        var account = "alice"
        val waiting = CompletableDeferred<String>()
        val provider = object : IdentityTokenProvider {
            override val identityIdentifier get() = account
            override suspend fun identityToken() = waiting.await()
            override suspend fun invalidateIdentityToken() {}
        }
        val identification = launch(start = CoroutineStart.UNDISPATCHED) { sdk.identify(provider) }
        val count = http.calls.size
        account = "bob"; waiting.complete("stale-alice-token"); identification.join()
        assertEquals(count, http.calls.size)
        assertEquals(localFingerprint("signed\u0000alice"), storage().fingerprint)
        assertEquals(PushErrorCode.AUTHENTICATION, sdk.state().value.error?.code)
        assertEquals("identity_changed", sdk.state().value.error?.operation)
    }
    @Test fun signedAccountChangedDuringInvalidationDoesNotRequestReplacement() = runTest {
        val http = Http(); val sdk = client(http, UnconfinedTestDispatcher(testScheduler)); sdk.initialize(config)
        var account = "alice"; var tokens = 0
        val waiting = CompletableDeferred<Unit>()
        val provider = object : IdentityTokenProvider {
            override val identityIdentifier get() = account
            override suspend fun identityToken(): String { tokens++; return "business-signed-token" }
            override suspend fun invalidateIdentityToken() { waiting.await() }
        }
        http.responder = { if (it.url.endsWith("/identity")) error(401, "identity_token_invalid") else null }
        val identification = launch(start = CoroutineStart.UNDISPATCHED) { sdk.identify(provider) }
        account = "bob"; waiting.complete(Unit); identification.join()
        assertEquals(1, tokens)
        assertEquals(1, http.calls.count { it.url.endsWith("/identity") })
        assertEquals(PushErrorCode.AUTHENTICATION, sdk.state().value.error?.code)
    }
    @Test fun logoutUnregistersRotatesAndReRegistersAnonymousEvenWhenDeleteFails() = runTest {
        val http = Http(); val sdk = client(http, UnconfinedTestDispatcher(testScheduler)); sdk.initialize(config); sdk.identify(alice)
        sdk.setPreferences(mapOf("orders" to true)); assertEquals(1L, storage().preferenceVersion)
        val previous = storage().installationId
        http.responder = { if (it.method == "DELETE") error(503, "unavailable") else null }
        val result = sdk.logout()
        assertEquals(AssociationStatus.ANONYMOUS, result.association); assertEquals(PushErrorCode.LOGOUT, result.error?.code)
        assertFalse(previous == storage().installationId); assertNotNull(storage().installationSecret)
        assertEquals(0L, storage().preferenceVersion); assertEquals("anonymous", storage().fingerprint)
        // One installation revoke (which also unregisters push), retried by the transport.
        val deletes = http.calls.filter { it.method == "DELETE" }
        assertEquals(3, deletes.size); assertTrue(deletes.all { it.url.endsWith("/installations/$previous?scope=installation") })
        assertEquals("POST", http.calls.last().method)
        assertNull(http.calls.last().headers["X-Cekat-Installation-Secret"])
    }
    @Test fun logoutRotatesWhenSignedIdentityChangesBeforeDelete() = runTest {
        val http = Http(); val sdk = client(http, UnconfinedTestDispatcher(testScheduler)); sdk.initialize(config)
        var account = "alice"
        val provider = object : IdentityTokenProvider {
            override val identityIdentifier get() = account
            override suspend fun identityToken() = "signed"
            override suspend fun invalidateIdentityToken() {}
        }
        sdk.identify(provider); val previous = storage().installationId
        val requests = http.calls.size; account = "bob"
        val state = sdk.logout()
        assertFalse(previous == storage().installationId)
        assertEquals("anonymous", storage().fingerprint)
        assertEquals(AssociationStatus.ANONYMOUS, state.association)
        assertEquals(PushErrorCode.LOGOUT, state.error?.code)
        assertTrue(http.calls.drop(requests).none { it.method == "DELETE" || it.url.endsWith("/identity") })
    }
    @Test fun logoutDriftDuringRenewalDoesNotRotateConcurrentReplacement() = runTest {
        val http = Http(); val sdk = client(http, UnconfinedTestDispatcher(testScheduler)); sdk.initialize(config)
        var account = "alice"; var suspendToken = false
        val waiting = CompletableDeferred<String>()
        val provider = object : IdentityTokenProvider {
            override val identityIdentifier get() = account
            override suspend fun identityToken() = if (suspendToken) waiting.await() else "signed"
            override suspend fun invalidateIdentityToken() {}
        }
        sdk.identify(provider); val previous = storage().installationId
        clock.now = clock.now.plusSeconds(901); suspendToken = true
        val logout = launch(start = CoroutineStart.UNDISPATCHED) { sdk.logout() }
        account = "bob"
        assertEquals(AssociationStatus.IDENTIFIED, sdk.identify(bob).association)
        waiting.complete("stale"); logout.join()
        assertEquals(previous, storage().installationId)
        assertEquals(identityFingerprint(bob.email, bob.phone), storage().fingerprint)
        assertEquals(AssociationStatus.IDENTIFIED, sdk.state().value.association)
        assertNull(sdk.state().value.error)
    }
    @Test fun logoutRotatesWhenSignedIdentityChangesDuringRenewal() = runTest {
        val http = Http(); val sdk = client(http, UnconfinedTestDispatcher(testScheduler)); sdk.initialize(config)
        var account = "alice"; var suspendToken = false
        val waiting = CompletableDeferred<String>()
        val provider = object : IdentityTokenProvider {
            override val identityIdentifier get() = account
            override suspend fun identityToken() = if (suspendToken) waiting.await() else "signed"
            override suspend fun invalidateIdentityToken() {}
        }
        sdk.identify(provider); val previous = storage().installationId
        clock.now = clock.now.plusSeconds(901); suspendToken = true
        val logout = launch(start = CoroutineStart.UNDISPATCHED) { sdk.logout() }
        account = "bob"; waiting.complete("stale"); logout.join()
        assertFalse(previous == storage().installationId)
        assertEquals("anonymous", storage().fingerprint)
        assertEquals(PushErrorCode.LOGOUT, sdk.state().value.error?.code)
        assertTrue(http.calls.none { it.method == "DELETE" })
    }
    @Test fun preferencesRetryFailedIdentityBeforeCallingPreferences() = runTest {
        val http = Http(); val sdk = client(http, UnconfinedTestDispatcher(testScheduler)); sdk.initialize(config)
        http.responder = { if (it.url.endsWith("/identity")) error(400, "invalid_identity") else null }
        assertEquals(PushErrorCode.SERVER, sdk.identify(alice).error?.code)
        val state = sdk.setPreferences(mapOf("orders" to false))
        assertEquals(PushErrorCode.SERVER, state.error?.code)
        assertTrue(http.calls.last().url.endsWith("/identity"))
    }
    @Test fun correctedIdentityRecoversLegacyStalePreferencesInOneCall() = runTest {
        val http = Http(); val sdk = client(http, UnconfinedTestDispatcher(testScheduler)); sdk.initialize(config)
        sdk.setPreferences(mapOf("orders" to true))
        http.responder = { if (it.url.endsWith("/identity")) error(400, "invalid_identity") else null }
        assertEquals(AssociationStatus.FAILED, sdk.identify(alice).association)
        assertEquals(1L, storage().preferenceVersion)
        assertEquals(PushErrorCode.SERVER, sdk.setPreferences(mapOf("orders" to false)).error?.code)
        assertEquals(1L, storage().preferenceVersion)
        http.responder = { call ->
            if (call.url.endsWith("/preferences")) {
                val version = JSONObject(call.body!!).getLong("version")
                assertEquals(version, storage().preferenceVersion)
                if (version <= 20) error(409, "stale_preference_version") else null
            } else null
        }
        assertEquals(AssociationStatus.IDENTIFIED, sdk.identify(bob).association)
        val categories = mapOf("orders" to false, "promotions" to true)
        val state = sdk.setPreferences(categories)
        val requests = http.calls.filter { it.url.endsWith("/preferences") }.drop(1).map { JSONObject(it.body!!) }
        assertEquals(listOf(2L, 4L, 8L, 16L, 32L), requests.map { it.getLong("version") })
        requests.forEach { body ->
            val sent = body.getJSONObject("categories")
            assertEquals(categories, sent.keys().asSequence().associateWith { sent.getBoolean(it) })
        }
        assertEquals(32L, state.preferenceVersion); assertEquals(SyncStatus.SYNCED, state.sync)
        assertNull(state.error)
    }
    @Test fun httpTransportCancellationDoesNotWaitForBlockedResponseBody() = runTest {
        withContext(Dispatchers.IO) {
            ServerSocket(0).use { server ->
                val responseStarted = CompletableDeferred<Unit>()
                val release = CountDownLatch(1)
                val thread = Thread {
                    server.accept().use { socket ->
                        val reader = socket.getInputStream().bufferedReader()
                        while (!reader.readLine().isNullOrEmpty()) { }
                        socket.getOutputStream().write("HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nx".toByteArray())
                        socket.getOutputStream().flush()
                        responseStarted.complete(Unit)
                        release.await(10, TimeUnit.SECONDS)
                    }
                }.apply { isDaemon = true; start() }
                try {
                    val request = async {
                        try {
                            withTimeout(2_000) {
                                UrlConnectionPushTransport().execute("GET", "http://127.0.0.1:${server.localPort}/", emptyMap(), null) { true }
                            }
                            false
                        } catch (_: TimeoutCancellationException) { true }
                    }
                    withTimeout(5_000) { responseStarted.await() }
                    assertTrue(withTimeout(3_000) { request.await() })
                } finally {
                    release.countDown()
                    thread.join(2_000)
                }
            }
        }
    }

    @Test fun latePreferenceResponseAfterTimeoutCannotMutateState() = runTest {
        val http = Http(); val sdk = client(http, UnconfinedTestDispatcher(testScheduler)); sdk.initialize(config)
        var attempts = 0
        http.responder = { call ->
            if (call.url.endsWith("/preferences")) {
                attempts++
                if (attempts == 1) {
                    withContext(NonCancellable) { delay(11_000) }
                    response(200, JSONObject().put("version", JSONObject(call.body!!).getLong("version")))
                } else error(400, "invalid_preferences")
            } else null
        }
        val state = sdk.setPreferences(mapOf("orders" to false))
        assertEquals(2, attempts)
        assertEquals(SyncStatus.FAILED, state.sync)
        assertEquals(400, state.error?.httpStatus)
        assertEquals(1L, state.preferenceVersion)
    }

    @Test fun bootstrapDoesNotReplaceActiveSignedSession() = runTest {
        val http = Http(); val sdk = client(http, UnconfinedTestDispatcher(testScheduler)); sdk.initialize(config)
        val provider = object : IdentityTokenProvider {
            override val identityIdentifier = "alice"
            override suspend fun identityToken() = "signed"
            override suspend fun invalidateIdentityToken() {}
        }
        sdk.identify(provider)
        sdk.initializeLocally(config, resume = false); sdk.refresh()
        assertEquals(AssociationStatus.IDENTIFIED, sdk.state().value.association)
        assertEquals(localFingerprint("signed\u0000alice"), storage().fingerprint)
    }

    @Test fun preferenceRecoveryContinuesBeyondEighteenSeconds() = runTest {
        val http = Http(); val sdk = client(http, UnconfinedTestDispatcher(testScheduler)); sdk.initialize(config)
        http.responder = { call ->
            if (call.url.endsWith("/preferences")) {
                delay(1_000)
                if (JSONObject(call.body!!).getLong("version") < (1L shl 20)) error(409, "stale_preference_version") else null
            } else null
        }
        val state = sdk.setPreferences(mapOf("orders" to false))
        assertEquals(1L shl 20, state.preferenceVersion)
        assertEquals(21, http.calls.count { it.url.endsWith("/preferences") })
        assertEquals(SyncStatus.SYNCED, state.sync); assertNull(state.error)
    }
    @Test fun preferenceRequestTimeoutCancelsAttemptsAndFailsSync() = runTest {
        val http = Http(); val sdk = client(http, UnconfinedTestDispatcher(testScheduler)); sdk.initialize(config)
        var cancellations = 0
        http.responder = { call ->
            if (call.url.endsWith("/preferences")) {
                try { CompletableDeferred<PushHttpResponse>().await() } finally { cancellations++ }
            } else null
        }
        val operation = launch(start = CoroutineStart.UNDISPATCHED) { sdk.setPreferences(mapOf("orders" to false)) }
        advanceUntilIdle(); operation.join()
        assertEquals(3, cancellations)
        assertEquals(3, http.calls.count { it.url.endsWith("/preferences") })
        assertEquals(SyncStatus.FAILED, sdk.state().value.sync)
        assertEquals("preferences_timeout", sdk.state().value.error?.operation)
    }
    @Test fun preferenceRecoveryOverallTimeoutFailsSync() = runTest {
        val http = Http(); val sdk = client(http, UnconfinedTestDispatcher(testScheduler)); sdk.initialize(config)
        var cancelled = false
        http.responder = { call ->
            if (call.url.endsWith("/preferences")) {
                try { delay(4_000) } catch (error: kotlinx.coroutines.CancellationException) { cancelled = true; throw error }
                error(409, "stale_preference_version")
            } else null
        }
        val operation = launch(start = CoroutineStart.UNDISPATCHED) { sdk.setPreferences(mapOf("orders" to false)) }
        advanceTimeBy(120_001); runCurrent(); operation.join()
        assertTrue(cancelled)
        assertEquals(SyncStatus.FAILED, sdk.state().value.sync)
        assertEquals("preferences_timeout", sdk.state().value.error?.operation)
    }
    @Test fun callerCancellationDoesNotLeaveSyncInProgress() = runTest {
        val http = Http(); val sdk = client(http, UnconfinedTestDispatcher(testScheduler)); sdk.initialize(config)
        http.responder = { call -> if (call.url.endsWith("/preferences")) CompletableDeferred<PushHttpResponse>().await() else null }
        val operation = launch(start = CoroutineStart.UNDISPATCHED) { sdk.setPreferences(mapOf("orders" to false)) }
        operation.cancel(); operation.join()
        assertEquals(SyncStatus.FAILED, sdk.state().value.sync)
        assertEquals("preferences_cancelled", sdk.state().value.error?.operation)
    }
    @Test fun preferenceCatchUpOnlyHandlesStructuredStaleConflict() = runTest {
        val http = Http(); val sdk = client(http, UnconfinedTestDispatcher(testScheduler)); sdk.initialize(config)
        val failures = listOf(
            error(409, "different_conflict"),
            PushHttpResponse(409, "not-json"),
            PushHttpResponse(409, """{"code":"stale_preference_version"}"""),
            error(400, "stale_preference_version"),
            error(403, "stale_preference_version"),
        )
        failures.forEachIndexed { index, failure ->
            http.responder = { if (it.url.endsWith("/preferences")) failure else null }
            val before = http.calls.count { it.url.endsWith("/preferences") }
            val state = sdk.setPreferences(mapOf("orders" to false))
            assertEquals(before + 1, http.calls.count { it.url.endsWith("/preferences") })
            assertEquals(index + 1L, state.preferenceVersion)
            assertEquals(failure.status, state.error?.httpStatus)
        }
    }
    @Test fun preferenceServerFailureKeepsExistingTransportRetryWithoutVersionBump() = runTest {
        val http = Http(); val sdk = client(http, UnconfinedTestDispatcher(testScheduler)); sdk.initialize(config)
        http.responder = { if (it.url.endsWith("/preferences")) error(503, "unavailable") else null }
        val state = sdk.setPreferences(mapOf("orders" to false))
        val requests = http.calls.filter { it.url.endsWith("/preferences") }.map { JSONObject(it.body!!) }
        assertEquals(listOf(1L, 1L, 1L), requests.map { it.getLong("version") })
        assertEquals(1L, storage().preferenceVersion); assertEquals(503, state.error?.httpStatus)
    }
    @Test fun preferenceCatchUpReachesSafeMaximumAndStopsOnConflict() = runTest {
        val http = Http(); val sdk = client(http, UnconfinedTestDispatcher(testScheduler)); sdk.initialize(config)
        http.responder = { call ->
            if (call.url.endsWith("/preferences")) {
                assertEquals(JSONObject(call.body!!).getLong("version"), storage().preferenceVersion)
                error(409, "stale_preference_version")
            } else null
        }
        val state = sdk.setPreferences(mapOf("orders" to true))
        val versions = http.calls.filter { it.url.endsWith("/preferences") }.map { JSONObject(it.body!!).getLong("version") }
        assertEquals(54, versions.size); assertEquals(1L, versions.first()); assertEquals(MAX_PREFERENCE_VERSION, versions.last())
        assertTrue(versions.zipWithNext().all { (a, b) -> b > a && b <= MAX_PREFERENCE_VERSION })
        assertEquals(MAX_PREFERENCE_VERSION, state.preferenceVersion)
        assertEquals(PushErrorCode.CONFLICT, state.error?.code); assertEquals(409, state.error?.httpStatus)
        sdk.setPreferences(mapOf("orders" to false))
        assertEquals(54, http.calls.count { it.url.endsWith("/preferences") })
        assertEquals("preference_version_exhausted", sdk.state().value.error?.operation)
    }
    @Test fun newerPreferencesSupersedeOlderConflictRetry() = runTest {
        val http = Http(); val sdk = client(http, UnconfinedTestDispatcher(testScheduler)); sdk.initialize(config)
        val waiting = CompletableDeferred<PushHttpResponse>(); var first = true
        http.responder = { call ->
            if (call.url.endsWith("/preferences") && first) { first = false; waiting.await() } else null
        }
        val old = launch(start = CoroutineStart.UNDISPATCHED) { sdk.setPreferences(mapOf("orders" to false)) }
        val newer = launch(start = CoroutineStart.UNDISPATCHED) { sdk.setPreferences(mapOf("orders" to true)) }
        waiting.complete(error(409, "stale_preference_version")); old.join(); newer.join()
        val requests = http.calls.filter { it.url.endsWith("/preferences") }.map { JSONObject(it.body!!) }
        assertEquals(listOf(1L, 2L), requests.map { it.getLong("version") })
        assertFalse(requests[0].getJSONObject("categories").getBoolean("orders"))
        assertTrue(requests[1].getJSONObject("categories").getBoolean("orders"))
        assertEquals(SyncStatus.SYNCED, sdk.state().value.sync); assertNull(sdk.state().value.error)
    }
    @Test fun identityChangeCannotReplayOldPreferenceConflict() = runTest {
        val http = Http(); val sdk = client(http, UnconfinedTestDispatcher(testScheduler)); sdk.initialize(config); sdk.identify(alice)
        val waiting = CompletableDeferred<PushHttpResponse>(); var first = true
        http.responder = { call ->
            if (call.url.endsWith("/preferences") && first) { first = false; waiting.await() } else null
        }
        val old = launch(start = CoroutineStart.UNDISPATCHED) { sdk.setPreferences(mapOf("orders" to false)) }
        assertEquals(AssociationStatus.IDENTIFIED, sdk.identify(bob).association)
        waiting.complete(error(409, "stale_preference_version")); old.join()
        assertEquals(1, http.calls.count { it.url.endsWith("/preferences") })
        assertEquals(1L, storage().preferenceVersion)
        assertEquals(2L, sdk.setPreferences(mapOf("orders" to true)).preferenceVersion)
        assertEquals(identityFingerprint(bob.email, bob.phone), storage().fingerprint)
    }
    @Test fun preferenceSafeMaximumCanBeSentOnceAndCannotOverflow() = runTest {
        val http = Http(); val sdk = client(http, UnconfinedTestDispatcher(testScheduler)); sdk.initialize(config)
        app.getSharedPreferences("dev.cekat.mobile.push", 0).edit().putLong("preference_version", MAX_PREFERENCE_VERSION - 1).commit()
        val state = sdk.setPreferences(mapOf("orders" to true))
        assertEquals(MAX_PREFERENCE_VERSION, state.preferenceVersion); assertNull(state.error)
        assertEquals(MAX_PREFERENCE_VERSION, JSONObject(http.calls.last().body!!).getLong("version"))
        val calls = http.calls.size
        val exhausted = sdk.setPreferences(mapOf("orders" to false))
        assertEquals(calls, http.calls.size); assertEquals(PushErrorCode.CONFLICT, exhausted.error?.code)
    }
    @Test fun preferenceSessionRenewalPersistsVersionAcrossInstallationRotation() = runTest {
        val http = Http(); val sdk = client(http, UnconfinedTestDispatcher(testScheduler)); sdk.initialize(config); sdk.identify(alice)
        sdk.setPreferences(mapOf("orders" to true))
        val oldInstallation = storage().installationId
        var unauthorized = true; var missing = true
        http.responder = { call ->
            when {
                call.url.endsWith("/preferences") && unauthorized -> { unauthorized = false; error(401, "unauthorized") }
                call.url.endsWith("/identity") && missing -> { missing = false; error(404, "installation_not_found") }
                call.url.endsWith("/preferences") -> {
                    assertEquals(JSONObject(call.body!!).getLong("version"), storage().preferenceVersion); null
                }
                else -> null
            }
        }
        val state = sdk.setPreferences(mapOf("orders" to false))
        assertFalse(oldInstallation == storage().installationId)
        assertEquals(2L, state.preferenceVersion); assertNull(state.error)
        val requests = http.calls.filter { it.url.endsWith("/preferences") }
        assertEquals(requests[1].body, requests[2].body)
        assertEquals(3L, sdk.setPreferences(mapOf("orders" to true)).preferenceVersion)
    }
    @Test fun bootstrapAfterUnregisterRemainsDisabledAcrossRestartUntilExplicitResume() = runTest {
        val http = Http(); val sdk = client(http, UnconfinedTestDispatcher(testScheduler)); sdk.initialize(config)
        sdk.unregister(); val count = http.calls.size
        val local = sdk.initializeLocally(config, resume = false)
        assertEquals(InitializationStatus.READY, local.initialization)
        assertEquals(AssociationStatus.UNREGISTERED, local.association)
        assertNull(local.installationId)
        sdk.refresh(); sdk.onNewToken("token")
        assertEquals(count, http.calls.size); assertTrue(storage().notificationsDisabled)
        sdk.close()
        val restarted = client(http, UnconfinedTestDispatcher(testScheduler))
        val restored = restarted.initializeLocally(config, resume = false)
        assertEquals(AssociationStatus.UNREGISTERED, restored.association); assertNull(restored.installationId)
        restarted.refresh(); restarted.onMessageReceived(message("disabled")); restarted.onNewToken("replacement-token"); restarted.refresh()
        val bootstrapCalls = http.calls.drop(count)
        assertEquals(listOf("GET"), bootstrapCalls.map { it.method })
        assertTrue(bootstrapCalls.single().url.endsWith("/config"))
        assertTrue(storage().notificationsDisabled)
        assertFalse(storage().configuration()!!.analyticsEnabled)
        assertFalse(storage().configuration()!!.attributionEnabled)
        assertTrue(app.getSystemService(NotificationManager::class.java).activeNotifications.isEmpty())
        assertEquals(AssociationStatus.IDENTIFIED, restarted.identify(alice).association)
        assertFalse(storage().notificationsDisabled)
    }
    @Test fun unregisterStopsRefreshAndDefaultServiceUntilExplicitInitialize() = runTest {
        val http = Http(); val sdk = client(http, UnconfinedTestDispatcher(testScheduler)); sdk.initialize(config)
        assertEquals(AssociationStatus.UNREGISTERED, sdk.unregister().association)
        val count = http.calls.size; sdk.refresh(); sdk.onNewToken("new-token")
        assertEquals(count, http.calls.size); assertTrue(storage().notificationsDisabled)
        sdk.initialize(config); assertEquals(AssociationStatus.ANONYMOUS, sdk.state().value.association)
    }
    @Test fun customDataDisplaysAndTapRetainsEverythingExceptProviderFields() = runTest {
        val http = Http(); val sdk = client(http, UnconfinedTestDispatcher(testScheduler)); sdk.initialize(config)
        val raw = data("custom-template") - "deep_link"
        sdk.onMessageReceived(message("fcm-123", raw)); sdk.onMessageReceived(message("fcm-123", raw))
        val manager = app.getSystemService(NotificationManager::class.java)
        assertEquals(1, manager.activeNotifications.size)
        val notification = manager.activeNotifications.single().notification
        assertEquals("orders", notification.channelId)
        val tap = shadowOf(notification.contentIntent).savedIntent
        assertEquals(ComponentName(app.packageName, config.launchActivityClassName), tap.component)
        val opened = sdk.handleLaunchIntent(tap)!!; assertEquals(raw, opened.payload.data); assertNull(opened.payload.deepLink)
        assertNull(sdk.handleLaunchIntent(tap)); advanceUntilIdle()
        val events = http.calls.filter { it.url.endsWith("/events") }.map { JSONObject(it.body!!) }
        assertEquals(setOf("notification_received", "notification_opened"), events.map { it.getString("type") }.toSet())
        events.forEach {
            assertEquals(setOf("event_id", "type", "occurred_at", "metadata"), it.keys().asSequence().toSet())
            assertEquals("ORD-1", it.getJSONObject("metadata").getString("order_number")); assertFalse(it.toString().contains("fcm-123"))
        }
        val osOpen = sdk.handleLaunchIntent(launchIntent("fcm-456", data()))!!
        assertEquals(data(), osOpen.payload.data); assertFalse(osOpen.payload.data.containsKey("google.message_id"))
        sdk.logout(); assertNull(sdk.handleLaunchIntent(tap)); assertTrue(manager.activeNotifications.isEmpty())
    }
    @Test fun systemTrayTapKeepsCekatMessageIdForTheOpenEvent() = runTest {
        val http = Http()
        val sdk = CekatPushClient(app, http, { "fcm-token" }, clock, UnconfinedTestDispatcher(testScheduler), encryptionKey = { key }).also { clients.add(it) }
        sdk.initialize(config.copy(eventMetadata = { payload -> payload.data.filterKeys { it == "message_id" || it == "order_number" } }))
        val delivery = "230f8356-1ec4-44f7-bca9-f17b32b8f3e6"
        val tap = launchIntent("0:fcm-provider-id", data() + ("message_id" to delivery))
        assertEquals(delivery, notificationData(tap)["message_id"])
        assertNotNull(sdk.handleLaunchIntent(tap)); advanceUntilIdle()
        val open = http.calls.filter { it.url.endsWith("/events") }.map { JSONObject(it.body!!) }.single()
        assertEquals("notification_opened", open.getString("type"))
        assertEquals(delivery, open.getJSONObject("metadata").getString("message_id"))
        assertFalse(open.toString().contains("fcm-provider-id"))
        assertNull(sdk.handleLaunchIntent(tap))
    }
    @Test fun backgroundProviderPresentationIsNotDisplayedTwiceAndForegroundKeepsTitleSeparate() = runTest {
        val sdk = client(Http(), UnconfinedTestDispatcher(testScheduler)); sdk.initialize(config)
        val bundle = Bundle().apply {
            putString("from", "sender"); putString("google.message_id", "provider-1")
            data().forEach { (key, value) -> putString(key, value) }
            putString("gcm.n.e", "1"); putString("gcm.n.title", "Provider title"); putString("gcm.n.body", "Provider body")
        }
        val message = RemoteMessage(bundle); val manager = app.getSystemService(NotificationManager::class.java)
        sdk.onMessageReceived(message); assertTrue(manager.activeNotifications.isEmpty())
        val host = Robolectric.buildActivity(Activity::class.java).setup(); sdk.onMessageReceived(message)
        assertEquals("Provider title", manager.activeNotifications.single().notification.extras.getString("android.title"))
        host.pause().stop().destroy()
    }
    private fun providerMessage(id: String, image: String?) = RemoteMessage(Bundle().apply {
        putString("from", "sender"); putString("google.message_id", id)
        data().forEach { (key, value) -> putString(key, value) }
        putString("gcm.n.e", "1"); putString("gcm.n.title", "Provider title"); putString("gcm.n.body", "Provider body")
        image?.let { putString("gcm.n.image", it) }
    })
    private fun template(notification: android.app.Notification) = notification.extras.getString("android.template")
    private val bigPicture = "android.app.Notification\$BigPictureStyle"
    @Test fun foregroundProviderImageIsAttachedToTheSameNotificationAndKeepsTheTap() = runTest {
        val loaded = mutableListOf<String>()
        NotificationImages.loader = { url -> loaded.add(url.toString()); android.graphics.Bitmap.createBitmap(8, 8, android.graphics.Bitmap.Config.ARGB_8888) }
        val sdk = client(Http(), UnconfinedTestDispatcher(testScheduler)); sdk.initialize(config)
        val manager = app.getSystemService(NotificationManager::class.java)
        val host = Robolectric.buildActivity(Activity::class.java).setup()
        sdk.onMessageReceived(providerMessage("provider-image", "https://cdn.example.com/order.jpg"))
        assertEquals(listOf("https://cdn.example.com/order.jpg"), loaded)
        val shown = manager.activeNotifications.single()
        assertEquals("cekat:provider-image", shown.tag); assertEquals(bigPicture, template(shown.notification))
        assertEquals("Provider title", shown.notification.extras.getString("android.title"))
        assertEquals("orders", shown.notification.channelId)
        val opened = sdk.handleLaunchIntent(shadowOf(shown.notification.contentIntent).savedIntent)!!
        assertEquals(data(), opened.payload.data)
        host.pause().stop().destroy()
    }
    @Test fun dataOnlyImageRequiresImageLayoutLikeIos() = runTest {
        val loaded = mutableListOf<String>()
        NotificationImages.loader = { url -> loaded.add(url.toString()); android.graphics.Bitmap.createBitmap(8, 8, android.graphics.Bitmap.Config.ARGB_8888) }
        val sdk = client(Http(), UnconfinedTestDispatcher(testScheduler)); sdk.initialize(config)
        val manager = app.getSystemService(NotificationManager::class.java)
        sdk.onMessageReceived(message("plain", data() + ("image_url" to "https://cdn.example.com/a.png")))
        assertTrue(loaded.isEmpty()); assertTrue(template(manager.activeNotifications.single().notification) != bigPicture)
        sdk.onMessageReceived(message("image", data() + mapOf("layout" to "image", "image_url" to "https://cdn.example.com/b.png")))
        assertEquals(listOf("https://cdn.example.com/b.png"), loaded)
        assertEquals(bigPicture, template(manager.activeNotifications.single { it.tag == "cekat:image" }.notification))
    }
    @Test fun failedOrUnsafeImagesKeepTheTextNotification() = runTest {
        val loaded = mutableListOf<String>()
        NotificationImages.loader = { url -> loaded.add(url.toString()); null }
        val sdk = client(Http(), UnconfinedTestDispatcher(testScheduler)); sdk.initialize(config)
        val manager = app.getSystemService(NotificationManager::class.java)
        val host = Robolectric.buildActivity(Activity::class.java).setup()
        sdk.onMessageReceived(providerMessage("failed", "https://cdn.example.com/missing.jpg"))
        sdk.onMessageReceived(providerMessage("http", "http://cdn.example.com/plain.jpg"))
        sdk.onMessageReceived(providerMessage("userinfo", "https://user:pass@cdn.example.com/a.jpg"))
        assertEquals(listOf("https://cdn.example.com/missing.jpg"), loaded)
        assertEquals(setOf("cekat:failed", "cekat:http", "cekat:userinfo"), manager.activeNotifications.map { it.tag }.toSet())
        manager.activeNotifications.forEach { assertTrue(template(it.notification) != bigPicture) }
        NotificationImages.loader = { error("network down") }
        sdk.onMessageReceived(providerMessage("throws", "https://cdn.example.com/x.jpg"))
        assertTrue(template(manager.activeNotifications.single { it.tag == "cekat:throws" }.notification) != bigPicture)
        host.pause().stop().destroy()
    }
    @Test fun imageNeverResurrectsANotificationRemovedBeforeItLoaded() = runTest {
        val manager = app.getSystemService(NotificationManager::class.java)
        NotificationImages.loader = {
            manager.activeNotifications.forEach { manager.cancel(it.tag, it.id) }
            android.graphics.Bitmap.createBitmap(8, 8, android.graphics.Bitmap.Config.ARGB_8888)
        }
        val sdk = client(Http(), UnconfinedTestDispatcher(testScheduler)); sdk.initialize(config)
        sdk.onMessageReceived(message("dismissed", data() + mapOf("layout" to "image", "image_url" to "https://cdn.example.com/c.png")))
        assertTrue(manager.activeNotifications.isEmpty())
    }
    @Test fun backgroundProviderImageIsLeftToFirebase() = runTest {
        var calls = 0
        NotificationImages.loader = { calls++; null }
        val sdk = client(Http(), UnconfinedTestDispatcher(testScheduler)); sdk.initialize(config)
        sdk.onMessageReceived(providerMessage("background", "https://cdn.example.com/order.jpg"))
        assertEquals(0, calls); assertTrue(app.getSystemService(NotificationManager::class.java).activeNotifications.isEmpty())
    }
    @Test fun imageUrlSelectionMatchesProviderThenImageLayout() {
        assertEquals("https://a.example/p.jpg", NotificationImages.imageUrl("https://a.example/p.jpg",
            mapOf("layout" to "image", "image_url" to "https://b.example/d.jpg")).toString())
        assertEquals("https://b.example/d.jpg", NotificationImages.imageUrl("http://a.example/p.jpg",
            mapOf("layout" to "image", "image_url" to "https://b.example/d.jpg")).toString())
        assertNull(NotificationImages.imageUrl(null, mapOf("layout" to "carousel", "image_url" to "https://b.example/d.jpg")))
        assertNull(NotificationImages.safeUrl("https://" + "a".repeat(1100) + ".example/x.jpg"))
        assertNull(NotificationImages.safeUrl("not a url")); assertNull(NotificationImages.safeUrl("https:///x.jpg"))
        assertNotNull(NotificationImages.safeUrl("HTTPS://cdn.example.com/x.jpg"))
    }
    @Test fun offlineEventRetryRetainsUuidTimestampAndNeverCrossesUserQueue() = runTest {
        val http = Http(); val sdk = client(http, UnconfinedTestDispatcher(testScheduler)); sdk.initialize(config); sdk.identify(alice)
        http.responder = { if (it.url.endsWith("/events")) error(503, "offline") else null }
        sdk.reportAction(mapOf("business_action" to "accept")); val original = http.calls.last().body
        clock.now = clock.now.plusSeconds(10); http.responder = null; sdk.refresh()
        assertEquals(original, http.calls.last().body)
        http.responder = { if (it.url.endsWith("/events")) error(503, "offline") else null }
        sdk.reportAction(mapOf("old_user" to "alice")); val eventCount = http.calls.count { it.url.endsWith("/events") }
        http.responder = null; sdk.identify(bob); sdk.refresh()
        assertEquals(eventCount, http.calls.count { it.url.endsWith("/events") })
    }
    @Test fun identifiedRelaunchWaitsForIdentifyInsteadOfFailing() = runTest {
        val http = Http(); val sdk = client(http, UnconfinedTestDispatcher(testScheduler)); sdk.initialize(config); sdk.identify(alice); sdk.close()
        val restarted = client(http, UnconfinedTestDispatcher(testScheduler))
        val state = restarted.initialize(config)
        assertEquals(AssociationStatus.REGISTERING, state.association)
        assertEquals(SyncStatus.IDLE, state.sync)
        assertNull(state.error)
        val registrations = http.calls.count { it.url.endsWith("/installations") }
        restarted.refresh(); restarted.setAnalyticsEnabled(false)
        assertEquals(registrations, http.calls.count { it.url.endsWith("/installations") })
        assertNull(restarted.state().value.error)
        val identified = restarted.identify(alice)
        assertEquals(AssociationStatus.IDENTIFIED, identified.association)
        assertEquals(SyncStatus.SYNCED, identified.sync)
        assertFalse(JSONObject(http.calls.last { it.url.endsWith("/identity") }.body!!).getBoolean("analytics_enabled"))
    }
    @Test fun logoutBeforeIdentifyOnIdentifiedRelaunchRotatesAndHandsTheTokenToTheNewInstallation() = runTest {
        val http = Http(); val sdk = client(http, UnconfinedTestDispatcher(testScheduler)); sdk.initialize(config); sdk.identify(alice); sdk.close()
        val restarted = client(http, UnconfinedTestDispatcher(testScheduler)); val old = restarted.initialize(config).installationId!!
        val before = http.calls.size
        val state = restarted.logout()
        val calls = http.calls.drop(before)
        // Revocation needs a bearer, which an identified installation only gets from identify().
        assertTrue(calls.none { it.method == "DELETE" || it.body?.contains(old) == true })
        assertNotEquals(old, state.installationId)
        assertEquals(PushError(PushErrorCode.LOGOUT, "logout", 409), state.error)
        assertEquals(AssociationStatus.ANONYMOUS, state.association)
        val registration = JSONObject(calls.last { it.url.endsWith("/installations") }.body!!)
        assertEquals(state.installationId, registration.getString("installation_id"))
        assertEquals("fcm-token", registration.getJSONObject("push").getString("token"))
    }
    @Test fun otherRegistrationConflictsStillFail() = runTest {
        val http = Http(); val sdk = client(http, UnconfinedTestDispatcher(testScheduler)); sdk.initialize(config); sdk.close()
        http.responder = { if (it.url.endsWith("/installations")) error(409, "installation_conflict") else null }
        val state = client(http, UnconfinedTestDispatcher(testScheduler)).initialize(config)
        assertEquals(AssociationStatus.FAILED, state.association)
        assertEquals(PushErrorCode.CONFLICT, state.error?.code)
    }
    @Test fun coldStartOpenQueuesForPersistedIdentityOnlyUntilMatchingIdentify() = runTest {
        val http = Http(); val sdk = client(http, UnconfinedTestDispatcher(testScheduler)); sdk.initialize(config); sdk.identify(alice); sdk.close()
        http.responder = { if (it.url.endsWith("/installations") && it.headers.containsKey("X-Cekat-Installation-Secret")) error(409, "installation_identified") else null }
        val restarted = client(http, UnconfinedTestDispatcher(testScheduler)); restarted.initialize(config)
        assertNotNull(restarted.handleLaunchIntent(launchIntent("cold-open"))); restarted.identify(alice)
        assertEquals(1, http.calls.count { it.url.endsWith("/events") })
    }
    @Test fun serviceRestoresArbitraryDataDisplayWithoutSessionOrNetwork() = runTest {
        val http = Http(); val sdk = client(http, UnconfinedTestDispatcher(testScheduler)); sdk.initialize(config); sdk.close()
        val count = http.calls.size
        PushRuntimeBridge.message(app, message("cold-service", mapOf("category" to "new-category", "custom" to "value")))
        val manager = app.getSystemService(NotificationManager::class.java)
        assertEquals(1, manager.activeNotifications.size)
        val tap = shadowOf(manager.activeNotifications.single().notification.contentIntent).savedIntent
        assertEquals(mapOf("category" to "new-category", "custom" to "value"), notificationData(tap))
        assertEquals(count, http.calls.size)
    }
    @Test fun channelsAndPermissionsRefreshWithoutPermissionLifecycleEvents() = runTest {
        val http = Http(); val sdk = client(http, UnconfinedTestDispatcher(testScheduler)); sdk.initialize(config)
        val manager = app.getSystemService(NotificationManager::class.java)
        manager.deleteNotificationChannel("promotions")
        manager.createNotificationChannel(android.app.NotificationChannel("promotions", "Promotions", NotificationManager.IMPORTANCE_NONE))
        assertEquals(ChannelState.DISABLED, sdk.refresh().capabilities!!.channelStates["promotions"])
        shadowOf(app).denyPermissions(Manifest.permission.POST_NOTIFICATIONS)
        assertEquals(DisplayCapability.PERMISSION_DENIED, sdk.refresh().capabilities!!.displayCapability)
        assertTrue(http.calls.none { it.url.endsWith("/events") })
    }
    @Test fun dedupeIsBoundedAndTransportTtlIsNotPayloadExpiry() {
        val store = storage(); val expiry = clock.instant().plusSeconds(60)
        assertTrue(store.claim("one", expiry)); assertFalse(storage().claim("one", expiry))
        repeat(300) { store.claim("id-$it", expiry) }
        assertTrue(JSONObject(app.getSharedPreferences("dev.cekat.mobile.push", 0).getString("dedupe", "{}")!!).length() <= 256)
        clock.now = clock.now.plusSeconds(61); assertTrue(store.claim("one"))
    }
}
