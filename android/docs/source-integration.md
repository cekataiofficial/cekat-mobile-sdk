# Android integration

## Host setup

1. Add `implementation("ai.cekat:cekat-mobile:0.1.0")` from Maven Central (the `mavenCentral()` repository). Configure Firebase Messaging and `google-services.json` in the host app for the business's Firebase project; no sender credentials belong in this module.
2. Enable AndroidX, JVM 17 and core-library desugaring in the consuming app when supporting API 24/25 (`com.android.tools:desugar_jdk_libs:2.1.5`). The module exports coroutines and Firebase Messaging.
3. Construct one `CekatPushClient(applicationContext)` per process. Supply the Pushapp `baseUrl`, business `appKey`, shipped `sdkKey`, runtime package ID, small icon and explicit launch Activity. Configure the channel IDs used by the business's templates, plus a default channel. Category and channel ID are independent: foreground display uses the provider channel when configured, then a matching category channel, otherwise the default.
4. Call `initialize(configuration)` after Firebase setup. It validates local configuration/resources, creates channels, reads `/v1/sdk/apps/{app_key}/config` with `X-Cekat-SDK-Key`, verifies the configured Android application ID, and enrolls one installation shared by analytics and push. Analytics enrollment does not depend on obtaining an FCM token; push is attached when a token is available. Initialization never prompts for notification permission. Origins and URLs ending in `/v1` are accepted; HTTP is restricted to explicit loopback debug builds.
5. On login, call `identify(PushIdentity(displayName, email, phone))` for asserted identity, or `identify(IdentityTokenProvider)` when the business requires verified identity. Display name and at least one email/phone are required for asserted identity. The business validates email and E.164 phone. A missing installation is registered before identification. Identification and renewal use the app-key identity route with SDK key and installation secret, not a host access token.
6. Inspect `state().value`: installation/app IDs, association (`ANONYMOUS` or `IDENTIFIED`), provider, sync, preferences counter and typed errors. Call `refresh()` after device changes; token callbacks, permission results and Activity resume refresh automatically.
7. On logout, call `logout()`: revoke push and analytics using the current installation session, discard/rotate installation ID and secret, clear identity-local queues/preferences/displayed notifications, and register a new anonymous installation. Local rotation still happens when a DELETE fails; the returned error then reports `LOGOUT` (remote revocation could not be guaranteed). `unregister()` disables and deletes **push only**, retaining the installation and identity used by analytics and attribution. Explicit `initialize` or `identify` resumes push enrollment.

**Event tracking only.** Set `pushEnabled = false` to use the SDK without push. Firebase, `google-services.json`, `smallNotificationIcon`, `launchActivityClassName` and channels are then not needed: the SDK never fetches an FCM token, creates no notification channels, and ignores incoming messages and notification intents. `state.provider` stays `UNAVAILABLE`. The SDK also disables its own `CekatFirebaseMessagingService` component at `initialize`, so an FCM service of the host's receives messages instead, and re-enables it when push is turned on. Messages that arrive before the first `initialize` of a fresh install may still reach the SDK service, which ignores them. Turning `pushEnabled` on in a later app version registers the token on the same installation, keeping its activity history. Identified installations attach the token at the next `identify`.

```kotlin
val push = CekatPushClient(applicationContext)
val state = push.initialize(PushClientConfiguration(
    baseUrl = "https://push.example.com",
    appKey = "app_store",
    sdkKey = "sdk_v1_business_key",
    applicationId = packageName,
    smallNotificationIcon = R.drawable.ic_notification,
    launchActivityClassName = MainActivity::class.java.name,
    channels = listOf(PushNotificationChannel("orders", "Orders"),
        PushNotificationChannel("promotions", "Promotions")),
    defaultChannelId = "orders",
    eventMetadata = { payload -> payload.data.filterKeys { it == "order_number" } },
))
push.identify(PushIdentity("Jane Doe", "jane@example.com", "+628123456789"))
push.setPreferences(mapOf("orders" to true, "promotions" to false))
// From contextual host UI: push.requestNotificationPermission(this)
// From onCreate/onNewIntent: push.handleLaunchIntent(intent)?.let { routeAndAuthorize(it.payload) }
// For a host action: push.reportAction(mapOf("order_number" to "ORD-123"))
// At logout: push.logout()
```
Device metadata is enabled by default. Set `disableTrackDeviceInfo = true` in `PushClientConfiguration` to omit `device_id`, `device_manufacturer`, `device_model`, and `device_type` from registration, identification and refresh. Pushapp clears previously saved values on the next update. Android uses `ANDROID_ID`, `Build.MANUFACTURER`, `Build.MODEL`, and a screen-size heuristic for phone/tablet; the identifier may change after a factory reset or signing key change and must not be used for authentication. Review privacy disclosures before enabling collection.

## Activity analytics and attribution

`analyticsEnabled`, `attributionEnabled`, and `automaticPageTrackingEnabled` default to `true`. Set the first two to `false` in the configuration **before initialization/bootstrap** when consent is not yet granted. Expo resource bootstrap must contain the same top-level flags as runtime configuration. The two collection controls are independent of notification registration; `disableTrackDeviceInfo` also removes `device_id` from activity events. Set `automaticPageTrackingEnabled = false` before bootstrap when a framework will report its own screens.

Runtime opt-outs persist for the same credentials across reinitialization and process restart, including resource bootstrap. Grant consent again with `setAnalyticsEnabled(true)` or `setAttributionEnabled(true)`; merely supplying a configuration that defaults to `true` does not reverse an earlier opt-out.


```kotlin
push.trackEvent("checkout.completed", mapOf("order total" to "25.00", "currency" to "USD"))
push.trackPage("checkout/review")
push.setAnalyticsEnabled(false)    // clears queued activity and awaits server consent update
push.setAttributionEnabled(false) // stops acquisition collection
```

Analytics consent changes are sent to Pushapp and may fail; callers must handle errors instead of assuming a remote opt-out succeeded while offline. Disabling locally immediately drops unsent activity. Events use a bounded in-memory queue of at most 100, expire after 24 hours, and can be lost on process termination. Each is associated with the installation/account generation at capture; logout, identity replacement, credential change, or installation rotation cannot transfer old events to the next account. Event bodies contain no email, phone, display name, or signed identity token. Event names match `[A-Za-z0-9][A-Za-z0-9_.-]{0,199}`; `mobile_page_view` and `mobile_installation_linked` are reserved. Up to 32 string properties are accepted; keys are nonempty UTF-8 without control characters, at most 100 bytes, except reserved `mobile.page_name` and `mobile.identity_trust`; values are at most 1000 UTF-8 bytes. Page names are nonblank and at most 200 UTF-8 bytes.

The native fallback records the current Activity name on initialization or navigation to another Activity, not every foreground resume. For AndroidX Navigation (including Compose `NavHostController`), install the optional helper on the main thread and close it with the host lifecycle:

```kotlin
val tracking = push.trackNavigation(navController, lifecycleScope)
// On teardown: tracking.close()
```

The helper reports the destination's route template or resource entry name, never navigation arguments, and suppresses the Activity fallback while attached. Framework integrations use `setFrameworkNavigationActive` for the same suppression. Hosts must choose static routes and avoid embedding user data in route names. The module exports AndroidX Navigation for this helper.

Attribution uses the official Google Play Install Referrer library, forwarding the complete referrer string and Play timestamps without decoding or logging Meta encrypted data. Transient Play/transport failures are retried on subsequent refreshes; unsupported/developer errors are reported distinctly and never assumed organic. A private `app_install_id` and successful first-capture marker survive SDK logout/installation rotation but not uninstall or backup. Pushapp handles Meta decryption and attribution; clients never receive Meta keys. Play availability is limited to approximately 90 days after install.
Pending acquisition is bound to a local account fingerprint before Play is queried. A first anonymous-to-identified transition can continue it; logout or replacement by a different account abandons it permanently, even if attribution was disabled while pending, so it cannot be retried under another user. This favors account isolation over attribution completeness after a failed capture.

When using adapter bootstrap, set `disableTrackDeviceInfo` in both the `cekat_push_configuration` resource and the framework initialization configuration before startup. Adapter configuration is immutable within the process.


### Verified identity provider

`IdentityTokenProvider.identityIdentifier` must be a stable host account identifier used only for local queue isolation; it is never sent to Pushapp. `identityToken()` supplies the business-signed JWT (audience is `appKey`; backend claims use `iat`, `exp`, email or `phone_number`, optional name). No OIDC issuer/subject is required. The provider owns secure caching until `exp`, refreshes expired tokens, and implements `invalidateIdentityToken()` to discard a rejected token. The SDK invokes invalidation on `401 identity_token_invalid`, fetches a replacement and retries identification once. Never return another user's token under the same identifier. If the identifier changes without explicit `identify`, the SDK fails closed and discards pending work until explicit identification.

The installation UUID, preference counter and opaque identity fingerprint persist in app-private storage. The installation secret is AES-GCM encrypted with an Android Keystore nonexportable key and authenticated against the installation UUID. Session bearers are opaque, memory-only, valid for 15 minutes, renewed 30 seconds before expiry or after a session expiry response. Identify again when restoring a logged-in host after process restart; anonymous renewal of an identified installation returns `installation_identified` and never silently unbinds the user. Sessions/FCM tokens/asserted identity/JWTs are not persisted by the SDK. Exclude `dev.cekat.mobile.push.xml` from host cloud/device backup so encrypted installation state is not transferred without its Keystore key. Do not log credentials or provider tokens.

## Firebase and notification handling

The library declares Internet and `POST_NOTIFICATIONS` permissions. Call `requestNotificationPermission(activity)` only from contextual UI; Android 13+ uses a non-exported permission Activity and earlier versions return `NOT_REQUIRED`. Authorization, display capability and configured channel state are sent as flat push-device fields. Permission lifecycle events are not uploaded.

The default non-exported `CekatFirebaseMessagingService` forwards callbacks. If the host owns an FCM service, remove the SDK service using manifest merger `tools:node="remove"` and forward `onMessageReceived`, `onNewToken`, `onDeletedMessages` to the same client. Never install two competing `MESSAGING_EVENT` services.

The actual notification contract is a flat string data map: `category` is an arbitrary template string, `deep_link` is optional, and all other template fields are preserved. `NotificationPayload.parse(data)` has no pointer/schema version, mandatory message/resource identifier, category enum, collapse key or expiry requirement. The renderer can overwrite category/deep link with template data. Deep links stay uninterpreted strings, including `mailto:` or host-owned/custom formats; the host decides navigation, destination trust and resource authorization. `contracts/notification-payload.schema.json` documents this data shape, separately from the API snapshot under the repository's root docs.

Firebase title/body are provider presentation, not parsed business data. Notification+data background delivery is displayed by Firebase/Android; foreground receipt displays once locally. Data-only delivery uses the configured channel name as fallback presentation. Notifications the SDK displays itself (foreground receipt and data-only delivery) attach a single image: Firebase's `notification.image` first, otherwise the data `image_url` when `layout` is `image` (the iOS extension rule). The text notification is posted immediately and silently updated with `BigPictureStyle` once the image loads; the image must be HTTPS without credentials, at most 1024 URL characters and 10 MiB, reachable within about 8 seconds (up to 3 HTTPS redirects), and is downsampled to 1024 px. Failures leave the text notification and its tap intact, and a notification dismissed or cleared before the image arrives is not shown again. Carousel and timer layouts are not supported. Explicit immutable tap intents store all template data separately from SDK bookkeeping. Raw Firebase launch extras exclude provider-reserved transport/presentation fields, while arbitrary business strings survive. `handleLaunchIntent` returns `NotificationOpen`; `notificationOpens()` also streams live opens. Choose one navigation consumption path to avoid routing twice. No URL is opened automatically. Process recreation can restore display configuration and bounded local dedupe, never a session bearer.

FCM transport message IDs are used only for local receipt/display/open dedupe, never as Pushapp notification IDs or event metadata. Messages without a provider ID are still accepted. Provider TTL handles expiry; the SDK does not invent a notification timeout from template fields. Old local tap intents are invalidated when user/installation association changes.

## Preferences and events

`setPreferences(categories)` sends exactly `{version,categories}` to `/v1/sdk/apps/{app_id}/preferences` with the installation session. The persistent installation counter survives identity changes and process restart, and resets when the installation rotates. For `409 stale_preference_version`, the SDK retries the requested map with increasing versions, bounded by a 120-second operation deadline and JavaScript's maximum exact integer; other errors are returned in state. A newer local preference call supersedes an older retry. Maps contain at most 32 arbitrary category names, replace the server's preference map, and unlisted categories stay opted in.

Receipt/open events and `reportAction(metadata)` send only `{event_id,type,occurred_at,metadata}` to the app-ID event route. `eventMetadata` selects business-agreed fields for automatic receipt/open events (default empty, at most 16 fields); it does not reduce the payload exposed to the host. No mandatory identifying field is guessed. Action metadata is supplied explicitly. Transient failures retry with bounded backoff; queued events retain their original UUID/time/metadata and cannot move between users. Queue capacity is 16 in memory, retained for up to seven days; process termination loses unsent events. These are best-effort engagement reports, not an exactly-once durable delivery guarantee.

## Flutter and React Native/Expo shared facade

Both packages use the same process-owned `ai.cekat.mobile.bridge.CekatPushAdapter.getInstance(context)`; do not also construct a second `CekatPushClient`. All commands are suspending except synchronous `attach`, `detach`, `getState` and `handleLaunchIntent`. `attach(ownerId, listener)` permits one runtime owner; same-owner replacement cancels pending provider replies. Detach does not close the native client or stop native FCM display. State and open callbacks run on the main thread. The facade consumes only native returned opens, never the parallel native open flow.

The adapters depend on `ai.cekat:cekat-mobile` from Maven Central at their own version. To build an adapter against an SDK checkout instead, include the module as `:cekat-mobile-core`; both adapters use that project whenever the host defines it. The repository's examples do this, and the Expo config plugin writes it when `corePath` is set:

```kotlin
// Host settings.gradle.kts; resolve coreRoot to the SDK checkout's absolute directory.
include(":cekat-mobile-core")
project(":cekat-mobile-core").projectDir = file("$coreRoot/android/cekat-mobile")
```

The module has namespace `ai.cekat.mobile`, group `ai.cekat`, API 24 minimum and JVM 17. It reuses the host Android/Kotlin plugins when source-included (including AGP 9 built-in Kotlin, or the host's `android.builtInKotlin=false` external-plugin choice). The standalone `android/settings.gradle.kts` supplies AGP 8.8.2/Kotlin 2.1.10 defaults; optional `cekatAndroidGradlePluginVersion` and `cekatKotlinVersion` properties change that standalone build.

Wire configuration uses `baseUrl`, `appKey`, `sdkKey`, `eventMetadataKeys` (default empty, at most 16 unique strings) and optional `android` options. The icon is a host-resolved drawable/mipmap resource **name**, for example `smallNotificationIcon: "ic_notification"`; if omitted, a valid host `com.google.firebase.messaging.default_notification_icon` metadata resource is required. The SDK never substitutes an arbitrary application or system icon. `cekat_push_notification` is an available explicitly selectable library bell drawable after resource merging. Launch Activity defaults to the host's launch component; optional `launchActivityClassName` must resolve to an enabled Activity owned by the runtime package. Default channels are `[{id:"cekat_default",name:"Notifications"}]` with default ID `cekat_default`; supplied IDs must be unique and include the default. Application ID always comes from the native package. Config is immutable for the running facade, and runtime config must match the optional native bootstrap JSON.

Expo's application lifecycle calls suspending `initializeFromResources()`, reading optional host string `cekat_push_configuration` as the same JSON map. Missing resources return null, not fake readiness. Local validation/channel creation completes before launch-intent flushing and asynchronous enrollment; no authentication state is restored from JavaScript. `handleLaunchIntent(intent)` buffers valid startup intents and native returned opens in FIFO order (32 each, drop oldest); raw startup intents are processed only after local readiness. Installation/account transitions clear stale generations before routing, including an initialize-to-identify race. There is no payload-equality dedupe; provider-ID dedupe remains the native client's behavior. Event envelopes contain `{type,data,generation}` where generation is an opaque string; token callback `data.generation` is a separate provider/reply binding.

Automatic resource bootstrap preserves a successful `unregister()` across process restarts. Explicit runtime `initialize` or `identify` resumes enrollment.

Asserted `identify` accepts `{displayName,email?,phone?}` with at least one email/phone. Verified `identifyVerified(identityIdentifier)` captures an immutable local account key and emits `identityTokenRequested`; rejected native tokens emit `identityTokenInvalidated` and await acknowledgment before the one replacement request. `resolveIdentityRequest(requestId,generation,token,error)` replies are single-use, memory-only, safe nonempty bounded strings for token requests or null acknowledgments for invalidation. Token signature/claims remain business-backend validation, not an adapter auth subsystem. Runtime detach/replacement, identity replacement and revocation cancel old continuations; timeout is at most 30 seconds (native operation deadlines may expire sooner). Never clear the host provider until awaited logout/revocation finishes: an expired native installation session may need a fresh verified token to DELETE. Android failed `unregister` retains enrollment and its provider for a later retry; `logout` always performs local rotation and clears the old provider even if remote DELETE fails.

Native operational errors remain returned state with sanitized built-in error code, operation and HTTP status; server text, tokens and credentials are never forwarded. Bridge argument/config/runtime errors throw `CekatPushAdapterException` with a safe `code`. Native preference counters above JavaScript's safe integer limit (`9007199254740991`) are rejected rather than rounded, and the facade rejects an increment at that limit. Deep links remain raw host-authorized data, never automatic navigation.

### Backup and privacy integration

Merge `<exclude domain="sharedpref" path="dev.cekat.mobile.push.xml" />` into **both** existing host cloud-backup and device-transfer rules. For a host with no existing rules, optional library resources `@xml/cekat_push_backup_rules` (`android:fullBackupContent`) and `@xml/cekat_push_data_extraction_rules` (`android:dataExtractionRules`, API 31+) provide that exclusion. The library manifest intentionally does not set or replace either application attribute; replacing a host rule would lose unrelated host exclusions. Expo's config plugin merges exclusions instead. No blanket cleartext or backup enablement is required, and no installation bearer/JWT is persisted.

## Local verification

With JDK 17, Gradle 8.10.2 and Android SDK 35, run from `android`:

```sh
./gradlew :cekat-mobile:testDebugUnitTest :cekat-mobile:assembleDebug
# Also exercise the SDK against a local/deployed Pushapp with real URLConnection HTTP.
```

Regression tests cover anonymous/identified renewal, secure persistence of the installation secret, rejected sessions/tokens, identity replacement cancellation, queue isolation, logout/unregister, arbitrary payload/tap data, channel permissions, foreground/background presentation and foreground image attachment. Adapter tests use the actual native client with controlled transport/token source: awaited invalidation, stale/duplicate/bad replies, account replacement, runtime detach/replacement, scheduled state delivery, FIFO32 startup/open buffering, generation drops, expired-session verified logout and wire error/integer boundaries. Mutable native providers are tested for account drift during token/invalidation suspension. JVM tests use a deterministic Firebase token and AES test key because the runtime does not provide a physical Keystore or Firebase installation. Build/unit/HTTP proof is not physical-device push-delivery proof; real delivery additionally needs business Firebase configuration and a deployed Pushapp.
