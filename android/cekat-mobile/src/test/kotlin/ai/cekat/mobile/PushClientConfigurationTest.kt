package ai.cekat.mobile

import kotlin.test.Test
import kotlin.test.assertFailsWith

class PushClientConfigurationTest {
    private val config = PushClientConfiguration(
        baseUrl = "https://api.example.com/v1",
        appKey = "app_customer",
        sdkKey = "sdk_v1_customer",
        applicationId = "ai.cekat.customer",
        smallNotificationIcon = android.R.drawable.ic_dialog_info,
        launchActivityClassName = "ai.cekat.customer.MainActivity",
    )

    private fun validate(config: PushClientConfiguration = this.config, debug: Boolean = false) =
        config.validate("ai.cekat.customer", debug)

    @Test fun acceptsHttpsApiEndpoints() {
        validate()
        for (url in listOf("HTTPS://API.EXAMPLE.COM:443/v1", "https://127.0.0.1/v1", "https://[2001:db8::1]/v1")) {
            validate(config.copy(baseUrl = url))
        }
    }

    @Test fun permitsHttpOnlyForExplicitDebugLoopbackHosts() {
        for (host in listOf("localhost", "127.0.0.1", "[::1]")) {
            val local = config.copy(baseUrl = "http://$host:8080/v1")
            validate(local, debug = true)
            assertFailsWith<IllegalArgumentException>(host) { validate(local) }
        }
        for (url in listOf("http://api.example.com", "http://localhost.example", "http://127.0.0.2", "http://[::2]")) {
            assertFailsWith<IllegalArgumentException>(url) { validate(config.copy(baseUrl = url), debug = true) }
        }
    }

    @Test fun rejectsMalformedOpaqueCredentialedFragmentedAndInvalidPortApiUrls() {
        for (url in listOf("https:api.example.com", "https:/v1", "https:///v1", "https://", "not a URL",
            "https://user@api.example.com", "https://user:password@api.example.com", "https://api.example.com#fragment",
            "https://bad_host/v1", "https://-bad.example", "https://example.", "https://256.1.1.1",
            "https://[::1%25en0]", "https://[not-ipv6]", "https://api.example.com:0", "https://api.example.com:65536",
            "https://api.example.com:", "https://api.example.com:invalid", "ftp://api.example.com", "https://api.example.com?tenant=customer")) {
            assertFailsWith<IllegalArgumentException>(url) { validate(config.copy(baseUrl = url), debug = true) }
        }
    }

    @Test fun requiresMatchingRuntimeApplicationId() {
        assertFailsWith<IllegalArgumentException> { config.validate("ai.cekat.other", debugBuild = false) }
    }

    @Test fun requiresAppSdkKeysIconAndActivity() {
        assertFailsWith<IllegalArgumentException> { validate(config.copy(appKey = "app/customer")) }
        assertFailsWith<IllegalArgumentException> { validate(config.copy(sdkKey = "")) }
        assertFailsWith<IllegalArgumentException> { validate(config.copy(smallNotificationIcon = 0)) }
        assertFailsWith<IllegalArgumentException> { validate(config.copy(launchActivityClassName = "")) }
    }

    @Test fun trackingOnlyNeedsNoNotificationSettings() {
        val trackingOnly = PushClientConfiguration(baseUrl = "https://api.example.com/v1", appKey = "app_customer",
            sdkKey = "sdk_v1_customer", applicationId = "ai.cekat.customer", pushEnabled = false)
        validate(trackingOnly)
        validate(trackingOnly.copy(channels = emptyList()))
        assertFailsWith<IllegalArgumentException> { validate(trackingOnly.copy(sdkKey = "")) }
        assertFailsWith<IllegalArgumentException> { validate(trackingOnly.copy(pushEnabled = true)) }
    }
}
