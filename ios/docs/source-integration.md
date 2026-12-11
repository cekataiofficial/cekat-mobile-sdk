# iOS integration

## Host setup

1. In Xcode, add the Swift package `https://github.com/cekataiofficial/cekat-mobile-sdk.git` (iOS 15+, Swift 6) and link the `CekatMobile` product, or in a `Package.swift` add `.package(url: "https://github.com/cekataiofficial/cekat-mobile-sdk.git", from: "0.2.0-beta.1")`. CocoaPods trunk no longer accepts new pods, so CocoaPods hosts add `pod 'CekatMobile', :path => '/absolute/path/to/cekat-mobile-sdk'` from a checkout of the release tag. The SDK always depends on Firebase: Swift Package Manager accepts FirebaseCore/FirebaseMessaging 11.15.0 up to (not including) 14.0.0, and CocoaPods 11.15.0 up to (not including) 13.0, because Firebase stopped publishing to CocoaPods after 12.x. The app's own Firebase dependencies choose the version within that range. The Foundation state machine and bridge coordinator also run on macOS 12+ for tests; macOS is not a push-delivery target.
   Firebase stays idle unless the backend selects FCM: for APNs delivery the SDK never calls `FirebaseApp.configure()`. If the app starts Firebase for another product, such as Crashlytics or Analytics, Firebase Messaging starts with it by default: it swizzles the app delegate and generates an FCM token. For APNs delivery, set host Info.plist `FirebaseAppDelegateProxyEnabled` and `FirebaseMessagingAutoInitEnabled` to `NO` to prevent that, unless the app uses Firebase Messaging itself.
2. Enable Push Notifications and remote-notification background mode and sign with an APNs-capable profile. Configure delivery on the backend app: `ios_delivery` is `apns` or `fcm`; when absent it defaults to `fcm` for legacy configurations. Invalid values fail configuration. If the backend selects FCM and the host lacks the Firebase configuration below, the SDK reports `providerNotConfigured` (framework wire code `provider_not_configured`).
   Deploy clients compatible with the new provider before changing backend `ios_delivery`. The backend sends only to registrations matching its selected provider, so switching first can interrupt delivery until existing clients re-register.

   - For **direct APNs**, configure the backend's Apple APNs authentication credentials and topic/bundle ID. Add host Info.plist string `CekatAPNsEnvironment` with `sandbox` for a signed `aps-environment` of `development`, or `production` for `production` (including App Store builds). The SDK cannot read the signed entitlement using a public iOS API and does not verify the value matches it; the host must ensure the values match for every signed build. Missing or invalid environment reports `providerNotConfigured` (`provider_not_configured` on the framework wire). No debug/build-configuration heuristic selects it. Direct APNs needs no `GoogleService-Info.plist` or Firebase configuration; step 1 lists the Info.plist keys that keep Firebase Messaging idle if the app starts Firebase for another product. The registration uses a lowercase hexadecimal APNs device token, `provider: "apns"`, and the configured `apns_environment`.
   - For **FCM**, supply the host's real `GoogleService-Info.plist`, and configure Firebase's APNs credentials. Set `FirebaseAppDelegateProxyEnabled` to `NO`; all delegate forwarding is explicit. Direct native clients require host `FirebaseApp.configure()`. The opt-in adapter configures the default Firebase app only when needed for FCM and the host plist exists; it never overwrites an existing app or enables swizzling.
3. Initialize with the Pushapp origin (or path ending `/v1`), public `appKey`, shipped `sdkKey`, and runtime bundle identifier. HTTPS is required except loopback HTTP in debug builds. Initialization reads `GET /v1/sdk/apps/{app_key}/config`, verifies the bundle ID, and enrolls analytics independently of APNs/FCM. Push registration attaches to the same installation when a provider token becomes available.
4. After login call `identify(PushIdentity)` for asserted identity, or `identify(tokenProvider:)` for business-issued verified identity. Both register first if no installation secret exists. Identification and identified renewal send the SDK key **and** installation secret to the app-key identity route. Do not supply a login access token or installation session as an identity token.
5. On logout call `logout()` before deleting the host's login/token-provider state. It revokes the old push and analytics installation, clears account queues, rotates the installation UUID/secret, and enrolls anonymously again. Local credentials rotate even if deletion fails; the returned typed error records the remote failure.

**Event tracking only.** Set `pushEnabled: false` to use the SDK without push. No Push Notifications capability, `CekatAPNsEnvironment`, Firebase configuration or lifecycle forwarding is then needed: initialization ignores the backend's `ios_delivery`, never calls `registerForRemoteNotifications()`, ignores APNs/Firebase token callbacks, and does not handle notifications. `state.provider` is `.unavailable`. The framework adapters also leave the host's notification delegates alone, never claim background notifications and add no foreground presentation options; before the first `initialize` of a launch they go by the bundled `CekatPushConfiguration`, else the previous launch's setting. Turning `pushEnabled` on in a later app version registers the token on the same installation, keeping its activity history. Identified installations attach the token at the next `identify`.

```swift
let push = CekatPushClient(eventMetadata: { payload in
    // Select only identifying fields agreed with the business, at most 16 entries.
    payload.data["order_number"].map { ["order_number": $0] } ?? [:]
})
let state = try await push.initialize(PushClientConfiguration(
    baseURL: URL(string: "https://push.example.com")!,
    appKey: "app_business_key",
    sdkKey: "sdk_v1_business_key",
    applicationIdentifier: Bundle.main.bundleIdentifier!
))
// At asserted login:
await push.identify(PushIdentity(displayName: "Jane Doe", email: "jane@example.com"))
// At verified login: await push.identify(tokenProvider: businessIdentityProvider)
// Device-specific replacement category preferences, not a patch:
await push.setPreferences(["orders": true, "promotions": false])
// Custom host action (delegate custom actions already report actioned):
await push.reportAction(metadata: ["order_number": "ORD-42", "action": "confirm"])
// At logout: await push.logout()
```
Device metadata is enabled by default. Set `disableTrackDeviceInfo: true` in `PushClientConfiguration` to omit `device_id`, `device_manufacturer`, `device_model`, and `device_type` from registration, identification and refresh. Pushapp clears previously saved values on the next update. iOS uses the vendor identifier, Apple, the hardware model identifier, and the device interface idiom. The vendor identifier can be temporarily unavailable or change after all vendor apps are removed; it must not be used for authentication. Review privacy disclosures before enabling collection.
When using adapter bootstrap, set this flag in both the `CekatPushConfiguration` Info.plist dictionary and the framework initialization configuration before startup. Adapter configuration is immutable within the process.
The iOS native client also treats configuration as immutable within a process; restart it with the updated setting to change the option.

## Analytics and attribution

`analyticsEnabled`, `attributionEnabled`, and `automaticPageTrackingEnabled` default to true. To require consent before collection, set the first two to false in `PushClientConfiguration` and, for adapter bootstrap, the `CekatPushConfiguration` Info.plist dictionary as well as framework configuration. After consent, call `try await push.setAnalyticsEnabled(true)` and/or `try await push.setAttributionEnabled(true)` independently. Disabling clears pending in-memory work; it cannot recall requests already delivered. `disableTrackDeviceInfo` also prevents analytics from reading the vendor identifier. The host is responsible for consent, App Store privacy disclosures, applicable ATT authorization, and its own privacy manifest.
Runtime analytics and attribution choices are persisted across restarts. A configuration value of false always takes precedence; after changing a bootstrap option from false to true, explicitly enable the corresponding control after initialization. Revoke calls can fail while offline, so handle the thrown error and retry; local collection stops immediately even if server-side revocation has not yet completed.

```swift
try await push.trackEvent("checkout_started", properties: ["step": "shipping"])
try await push.trackPage("checkout")
```

Custom event names start with an ASCII letter or digit and contain letters, digits, dots, hyphens, or underscores, up to 200 bytes. Property keys are nonempty strings up to 100 UTF-8 bytes without control characters; up to 32 values are allowed, each at most 1000 UTF-8 bytes. `mobile_page_view` and `mobile_installation_linked` are reserved. Pages must be nonblank and at most 200 UTF-8 bytes. Use stable route names, never customer data or dynamic route parameters. Events are best effort, bounded in memory, dropped on account transitions, and never persisted by this SDK.
The keys `mobile.page_name` and `mobile.identity_trust` are reserved. Analytics consent updates are synchronized to the server; `setAnalyticsEnabled` throws if remote synchronization fails, even though disabling has already stopped local collection and cleared its queue.

UIKit appearance fallback is enabled by default. Set `automaticPageTrackingEnabled: false` to disable it before initialization. Customize `CekatAutomaticPageTracking.pageName` on the main actor before initialization to filter controllers or map them to stable names. The observer chains the existing `viewDidAppear` implementation; SDKs that replace this method without chaining can interfere. Framework apps should set automatic tracking false in bootstrap and use their navigation observer. For SwiftUI, retain `CekatSwiftUINavigator(client:)`, call `routeChanged(_:)` with stable route templates, and call `stop()` when no longer tracking; it suppresses the UIKit fallback while active.
UIKit fallback observes subclasses that call `super.viewDidAppear`; it excludes SwiftUI hosting controllers. For SwiftUI attach `.cekatTrackNavigation(route, navigator: navigator) { route in stableTemplate(route) }` once at the navigation root. The route value must be `Equatable`, and the mapping must not expose dynamic parameters.

Apple Ads uses AdServices, captures only when attribution is enabled, and sends its token over HTTPS without logging it. A separate app-install marker is stored in excluded-from-backup application support, survives logout and changes after reinstall. Unavailable/error results are not classified as organic. Network-unavailable token acquisition is retried on a subsequent refresh.

### Attribution consent

For consent-gated apps set `attributionEnabled: false` before *any* native or framework bootstrap, including the `CekatPushConfiguration` Info.plist dictionary if present, and match the runtime configuration. Call `setAttributionEnabled(true)` after the applicable consent. Revocation stops future capture attempts but cannot retract a capture already sent. The SDK does not call AdAttributionKit or SKAdNetwork conversion APIs; if the app runs non-Apple iOS ad campaigns, leave conversion values to the ad network SDK or attribution provider.

The host's `IdentityTokenProvider` must provide a stable local `identityIdentifier` (its account key), `identityToken()`, and `invalidateIdentityToken()`. The native client captures the identifier when binding the provider and checks it around token acquisition, invalidation, and signed HTTP responses; a mutable provider cannot renew or accept a session for a different local account. The identifier is never transmitted; it isolates local queues. Securely cache the business JWT until its `exp` (at most 24 hours), and discard it on invalidation/logout. The SDK invalidates and fetches once more after `401 identity_token_invalid`. No issuer/subject/OIDC claims are invented by the SDK.

## Switching iOS delivery providers

The backend selects the provider at runtime. Every build includes Firebase Messaging, so the app can use either provider once its host configuration supports the selected one. FCM on iOS still uses APNs for delivery.

1. **Prepare the app for the target provider.** For APNs, add `CekatAPNsEnvironment` to the host Info.plist, match it to the signed entitlement as described above, and preserve APNs callback forwarding. The host's Firebase configuration can stay. For FCM, configure the host Firebase app and plist, disable swizzling, and preserve both APNs and Firebase callback forwarding.
2. **Configure the backend and deploy compatible clients before switching.** Supply the Apple APNs credentials and bundle ID/topic for APNs, or the Firebase sender credentials and Firebase APNs credentials for FCM. Deploy the prepared app before setting backend `ios_delivery` to `apns` or `fcm`. The backend sends only to registrations matching its selected provider; devices that have not re-registered may miss notifications during the transition.
3. **Restart and verify.** Restart the app after the backend switch so initialization fetches the updated provider and registers the corresponding token. Calling `initialize` again on an already initialized client does not fetch the configuration again. Check for provider configuration errors and verify delivery on a signed physical device.

## Explicit lifecycle forwarding

The host retains AppDelegate, SceneDelegate/SwiftUI lifecycle objects and `UNUserNotificationCenter.delegate`; for FCM it also retains `Messaging.delegate`.

| Host callback | SDK method |
| --- | --- |
| APNs registration success | `applicationDidRegisterForRemoteNotifications(deviceToken:)` |
| APNs registration failure | `applicationDidFailToRegisterForRemoteNotifications(error:)` |
| Messaging token refresh (FCM only) | `messagingDidReceiveRegistrationToken(_:)` |
| Foreground notification | `handleWillPresent(_:)`, then compose presentation options |
| Notification response | `handleNotificationResponse(_:)`, then authorize/route the returned open |
| Background remote notification | `handleBackgroundRemoteNotification(_:)`, then complete the host fetch callback |
| App foreground/settings change | `notificationSettingsDidChange()` |

Call `requestNotificationPermission()` only from contextual host UI. It requests alert/sound/badge and refreshes the flat push capability body; no permission lifecycle events are sent. Foreground handling recommends banner/list/sound based on settings. APNs/Firebase performs background presentation. Platform delegate methods schedule reporting without waiting for HTTP.

Consume the returned `NotificationOpen` or subscribe to `notificationOpens()` for live opens, not both. Streams close on identity replacement/logout; resubscribe afterward. Pre-enrollment taps are returned only to the host, never queued into a later account. The SDK never navigates or opens URLs.

## API and storage contract

- SDK-key calls use `/v1/sdk/apps/{app_key}`. Registration POST `/installations` sends `{installation_id,analytics_enabled}` plus `push` when the device already has a token; without a token it omits `push` and the installation is created tokenless. Identity POST `/installations/{id}/identity` adds exactly `identity` or `identity_token`, with `analytics_enabled` and optional `push`. A tokenless installation gets its token through the authenticated push PUT when one becomes available. Analytics consent changes use bearer-authenticated PUT `/installations/{id}/consent` with `{analytics_enabled}`. Logout sends one bearer-authenticated `DELETE /installations/{id}?scope=installation`, which revokes the installation and its push.
- New registration expects `201` with secret/session/900-second lifetime; anonymous renewal expects `200` without a new secret; identify expects `201` without a new secret.
- The installation UUID, secret, local identity key and increasing preference counter are atomically stored in Keychain, device-only after first unlock. A sandbox marker prevents Keychain survival across reinstall from restoring an old installation. SDK keys and installation sessions are not persisted by the SDK.
- The 15-minute installation session stays in memory and is renewed with a 30-second margin. Anonymous renewal uses registration; identified renewal uses identity. Concurrent renewal is single-flight; token/capability updates use a flat push PUT with the shared bearer, and session authorization errors renew and retry. Invalid secrets rotate to a new UUID and re-register.
- Preferences PUT sends exactly `{version,categories}` (up to 32 categories). The complete map replaces prior device preferences; omitted categories stay opted in. The persistent installation counter survives account changes and resets on installation rotation. On `409 stale_preference_version`, the SDK retries the requested map with increasing versions up to JavaScript's maximum exact integer; other errors are returned in state. A newer local preference call supersedes an older retry.
- Events POST sends exactly `{event_id,type,occurred_at,metadata}`. Supported types are `notification_received`, `notification_opened`, and `notification_actioned`; UUID/time/body survive retries and offline flush. `eventMetadata` selects business-agreed fields, default empty, at most 16 entries. `reportAction(metadata:)` is explicit. Invalid metadata is reported as `.invalidMetadata` without suppressing the host open. No transport/provider ID is uploaded as a Pushapp notification ID.
- Bounded event/dedupe state is stored in protected, excluded-from-backup sandbox files. It retains original time/metadata for retry, with a local seven-day/256-entry retention policy (not a notification expiry rule). Account changes and logout clear it. Old in-flight work cannot apply state or flush queues into a replacement account.
- A logout interrupted before it finished leaves push paused: automatic framework bootstrap does not re-enable it, and explicit `initialize` or `identify` resumes push. Analytics and attribution remain independently controlled. Automatic bootstrap retries configuration discovery when the app becomes active after an offline start.
- A background receipt arriving before enrollment is queued for the current installation and account scope; it is reported after that same scope reconnects, or discarded on account/installation replacement. Platform callbacks never wait for HTTP.

## Notifications

`contracts/notification-payload.schema.json` describes the flat string data map currently rendered by Pushapp. `NotificationPayload` exposes arbitrary string `category`, optional **raw string** `deepLink`, and **all** template `data`. There is no required schema version, notification UUID, resource pointer, content version, collapse key or expiry. Provider TTL controls expiry; the SDK does not reject template data based on a guessed timestamp or category enum. Template data can overwrite `category`/`deep_link` in the current renderer.

FCM notification title/body and APNs `aps` (alert, action category, thread, sound, badge) are presentation, not business data. `parseRemoteNotification` separates `aps` and Firebase's reserved `fcm_options`, `gcm.*` and `google.*` metadata; all other flat string fields survive. Firebase message ID, or the iOS notification request identifier when available, is used **only locally** for dedupe. Without a provider identity the SDK does not invent one or collapse identical template deliveries. The host must validate its business data and authorize any navigation. Links such as `mailto:` are preserved without SDK URL reinterpretation.

### Single-image notification service extension

Expo prebuild configures this extension automatically. CocoaPods hosts can instead call the SDK's `scripts/cekat_rich_notifications.rb` installer from the Podfile; see the [React Native integration guide](../../packages/react-native/README.md). The generated extension still requires its own bundle identifier and signing profile. Hosts with an existing notification service extension must integrate Cekat's handler into that extension themselves.

For a native iOS app, updating or linking `CekatMobile` alone does not add image support. In Xcode, choose File > New > Target > Notification Service Extension, and make sure the app target embeds the extension under Frameworks, Libraries, and Embedded Content (or Embed App Extensions). Give the extension a bundle identifier prefixed by the app's bundle identifier, and configure its signing team and provisioning profile. Rebuild and reinstall the host app after adding the extension.

`CekatRichNotifications` is not published to CocoaPods trunk, and the `cekat_mobile` Flutter package on pub.dev does not include it, because an app extension cannot link a Flutter plugin. The `@cekatai/react-native-push` npm package bundles its sources in `ios-core/` for the installer described above. Otherwise it is released from the repository's git tag. Add it to the extension target in one of these ways:

- **Swift Package Manager (recommended):** in Xcode, File > Add Package Dependencies, enter `https://github.com/cekataiofficial/cekat-mobile-sdk.git`, choose **Exact Version** with the same version as the app's SDK (for example `0.2.0-beta.1`), and add only the `CekatRichNotifications` product to the extension target under Frameworks and Libraries. Do not add `CekatMobile` from this package to a Flutter or React Native app; the plugin already provides it.
- **CocoaPods:** in the extension's Podfile target, add `pod 'CekatRichNotifications', :git => 'https://github.com/cekataiofficial/cekat-mobile-sdk.git', :tag => 'v0.2.0-beta.1'`, using the release tag that matches the app's SDK version. With an SDK checkout, `:path => '/absolute/path/to/cekat-mobile-sdk'` works as well.
- **Source files:** copy both files under `ios/Sources/CekatRichNotifications` from the matching release tag into the extension's Compile Sources, and omit the import below.

The extension does not need the app's Cekat client or Firebase solely for image handling.

```swift
import CekatRichNotifications

final class NotificationService: CekatRichNotificationService, @unchecked Sendable {}
```

In the extension's Info.plist, set `NSExtension.NSExtensionPointIdentifier` to `com.apple.usernotifications.service` and `NSExtension.NSExtensionPrincipalClass` to `$(PRODUCT_MODULE_NAME).NotificationService`. If Xcode generated a different principal class name, replace it or adjust the plist. Do not add a second extension solely for Cekat if the app already has one; integrate its handler into the existing extension.

For Pushapp image notifications, the delivered remote alert must contain `aps.mutable-content` as the number `1`, `cekat` as the string `"1"`, `layout` as `"image"`, and a reachable HTTPS `image_url` (or `fcm_options.image` if `image_url` is absent). These fields belong alongside `aps`, not inside it. For example, the APNs payload after any FCM translation is:

```json
{
  "aps": { "alert": { "title": "Order", "body": "Your order is ready" }, "mutable-content": 1 },
  "cekat": "1",
  "layout": "image",
  "image_url": "https://example.com/order.jpg",
  "deep_link": "myapp://orders/123"
}
```

The image endpoint must be accessible by the extension without app authentication, including redirects, and return a supported image no larger than 10 MiB. Failed, unsafe, oversized, or timed-out downloads leave the original notification and its deep link intact. Carousel and timer layouts have no SDK presentation support.

Test on a signed physical device with the app backgrounded, then foregrounded, and tap the notification to verify the deep link. If only text appears, check the installed app contains the signed extension, inspect the actual delivered payload (including `mutable-content` and the string-valued Cekat fields), and verify that the image URL is reachable from the device. A successful build does not prove APNs/FCM delivery or image presentation.

## Shared Flutter and Expo facade

`@MainActor CekatPushAdapter.shared` owns one native client for the application lifetime. Flutter engine/JavaScript runtime detach cancels pending identity callbacks, not the native client, APNs registration, installation storage, or ordinary background reporting. Use either direct `CekatPushClient` ownership or the facade; do not create two clients or forward one notification through both.

`installLifecycleForwarding()` is explicit and throwing. Install it once **after** existing `UNUserNotificationCenter` and, for FCM, `Messaging` delegates; it strongly retains and composes those owners. Foreground options are unioned, response completions are released exactly once, and HTTP never gates SDK UN/background completion. Repeated installation is idempotent while those proxies remain installed; a subsequently replaced/wrapped proxy throws `lifecycle_delegate_replaced`, rather than recursively composing a delegate chain back into itself. Existing host delegate completions still belong to that host; the SDK does not invent their behavior. AppDelegate APNs/background methods are not swizzled and must be forwarded by the framework plugin or host:

```swift
let adapter = CekatPushAdapter.shared
try adapter.installLifecycleForwarding()
adapter.didRegisterForRemoteNotifications(deviceToken)
adapter.didFailToRegisterForRemoteNotifications(error)
adapter.didReceiveRemoteNotification(userInfo, completion: completionHandler)
// A custom lifecycle owner may forward adapter.didBecomeActive().
// Installed UIApplication/UIScene activation observers already refresh settings.
```

For native startup before a framework runtime exists, add an Info.plist `CekatPushConfiguration` **dictionary** with `baseUrl`, `appKey`, `sdkKey`, and optional `eventMetadataKeys` (up to 16 unique string keys, default empty), then call `try await adapter.initializeFromBundle()`. An absent dictionary returns nil; malformed/provider bootstrap failures throw sanitized errors and remain visible through state. Runtime `initialize` must match this build-time configuration, including metadata selection. Runtime application identity always comes from `Bundle.main.bundleIdentifier`. SDK keys are shipped publishable SDK credentials, not business login/access tokens. APNs success/failure and, for FCM, Messaging token callbacks can run before native configuration or runtime attachment: they are buffered and forwarded in arrival order once configured. A runtime-only configuration cannot enroll/report in a new process before runtime initialization; use native bootstrap when that is required. Host verified identity is never persisted or reconstructed headlessly, and no missing-runtime account re-enrollment is invented.

The async throwing command surface is `initialize(_:)`, `identify(_:)` (`displayName`, nullable `email`/`phone`), `identifyVerified(identityIdentifier:)`, `logout()`, `refresh()`, `setPreferences(_:)`, `reportAction(metadata:)`, `requestNotificationPermission()`, and `getState()`. State-returning commands preserve operational native errors as state; invalid arguments/configuration/bridge ownership throw `CekatPushAdapterError` with a sanitized `code`. State contains the native status distinctions, nullable identifiers, safe-integer preference counter, nullable observation time and sanitized `{code,operation,httpStatus,nativeCode}`; iOS channel states are empty. Preference versions stop at JavaScript's maximum exact integer rather than wrapping or truncating.

`attach(ownerId:listener:)` admits exactly one active routing/runtime consumer; another distinct owner is rejected, and same-owner replacement cancels pending token requests. `detach(ownerId:)` affects only the matching owner. The main-actor connection establishes its sink and flushes bounded FIFO-32 opens atomically, dropping oldest overflow. Only native **returned** `NotificationOpen` values are routed, never a simultaneous native open stream subscription. Raw startup responses and returned opens are generation-tagged; account changes, logout, and installation rotation clear old pending opens before a new state/open is emitted. Response processing is serialized, checks the generation before core event reservation and again before delivery, and never automatically navigates or validates raw deep links on the host's behalf. Event envelopes are `{type,data,generation}`, where type is `state`, `notificationOpen`, `identityTokenRequested`, or `identityTokenInvalidated`.

Register the framework verified-token handler before `identifyVerified`. Requests contain opaque `requestId`, string `generation`, and the immutable `identityIdentifier`. `resolveIdentityRequest(requestId:generation:token:error:)` is an internal framework reply hook: token replies require a nonempty control-character-free string no larger than 8192 UTF-8 bytes; invalidation acknowledgments require nil token. Invalidation is awaited before the SDK requests its single replacement token. Requests expire after 30 seconds; detach, callback replacement, identity transitions, and cancellation fail closed. Stale, duplicate, malformed, or wrong-generation replies cannot bind a replacement account, and request/token values are never persisted. Backend signature/claim validation remains the business backend's responsibility.

Logout clears pending opens and cancels outstanding token requests before suspension. Logout retains the verified provider only while renewing the old session for DELETE, then invalidates its identity scope without affecting a concurrently selected replacement account; keep host login/provider caching available until logout settles. With no runtime handler, renewal fails closed and state records the remote failure. Native identifier drift clears the cached session and account event/dedupe queues, blocks reporting even with a previously valid bearer, and requires an explicit new `identify` binding.

## Privacy manifest audit

`PrivacyInfo.xcprivacy` is bundled by both canonical SPM and CocoaPods targets. It declares app functionality, analytics, and developer advertising purposes for the applicable data, including linked device identifiers, product interactions, and Apple Ads attribution. Optional asserted name/email/phone, notification interactions, host-selected event properties, and business JWT claims can introduce additional linked data categories. If Firebase is included, include its privacy resources in the final app privacy report.

The SDK declares **no tracking** (`NSPrivacyTracking` is false, no data type is marked as used for tracking, and `NSPrivacyTrackingDomains` is empty), so it adds no "Data Used to Track You" entries to the app's privacy label and creates no App Tracking Transparency (ATT) requirement. This reflects how Cekat uses the data: the device identifier is `identifierForVendor`, never the advertising identifier; activity and attribution go only to the business's own Cekat data platform and are not sent to ad networks or audience platforms; and Cekat does not link one business's data with another's. Apple Ads attribution through AdServices does not require ATT.

This declaration covers the SDK and Cekat, not what a business later does with its own data. If the business uses data collected through Cekat for tracking, for example by uploading its Cekat contacts to a Meta or Google ad audience, or by linking it with data from other companies for advertising, the business is tracking. It must then declare tracking in its own app's privacy manifest and App Store privacy label and obtain ATT permission before that use. An app's manifest can add tracking declarations but cannot remove an SDK's. The host remains responsible for obtaining any other consent its collection requires.

Required-reason API audit: canonical Cekat sources do not read UserDefaults, file timestamps/attributes, system boot time/uptime, disk free-space/capacity, or active keyboard APIs. Storage uses Keychain, file existence, protected reads/writes and backup-exclusion resource setters; none is a reason to falsely declare a file-timestamp/UserDefaults exemption. Therefore `NSPrivacyAccessedAPITypes` is intentionally empty. Consult Apple's [required-reason API list](https://developer.apple.com/documentation/bundleresources/describing-use-of-required-reason-api) and [privacy manifest documentation](https://developer.apple.com/documentation/bundleresources/privacy-manifest-files) when changing those calls. A future actual required-reason API use needs a supported reason for the actual implementation, not a blanket declaration.


## Local verification

From the repository root, run the Foundation consumer regression tests with Swift 6:

```sh
swift test
```

With standalone Command Line Tools whose Swift Testing framework is outside the default search path:

```sh
swift test \
  -Xswiftc -F -Xswiftc /Library/Developer/CommandLineTools/Library/Developer/Frameworks \
  -Xlinker -rpath -Xlinker /Library/Developer/CommandLineTools/Library/Developer/Frameworks \
  -Xlinker -rpath -Xlinker /Library/Developer/CommandLineTools/Library/Developer/usr/lib
```

The regressions exercise configuration/anonymous registration, secret restart/renewal, asserted/signed identity and immutable signed-provider renewal, refresh authorization routing, preferences, payload preservation, event retry, account isolation, logout and cancellation. Foundation bridge tests cover single-consumer ownership, bounded atomic open order/generation drops, stale/account/detach/replaced callback rejection, separately awaited invalidation, malformed replies, sanitized wire errors and safe-integer boundaries. A signed iOS device with Xcode is still required to verify APNs or Firebase delivery, foreground/background presentation and taps; Foundation tests and a local HTTP smoke are not delivery proof.
