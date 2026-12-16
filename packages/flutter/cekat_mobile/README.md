# cekat_mobile

Flutter plugin for the Cekat native push SDK. Dart calls use generated private Pigeon channels; Android and iOS share the canonical native facade with the React Native adapter. No backend, credentials, fake push implementation or chat UI is supplied.

## Installation

Add it with `flutter pub add cekat_mobile`. Requires Dart >=3.12, Flutter >=3.44, Android API24+ / Java17, and iOS15+. Do not install this adapter alongside another Cekat runtime consumer, or, with push on, a competing messaging owner (including firebase_messaging). Android uses the core's messaging service, never an additional service. iOS installs the core's retained forwarding delegate. Enable Push Notifications and remote-notification background mode in the iOS host.

The iOS background delegate recognizes the supported flat payload shape, not a unique sender marker. An unrelated notification with the same shape can also be claimed; hosts that need shared background notification routing must arrange a single native owner and forward selectively.

**Event tracking only:** pass `pushEnabled: false` in `CekatPushConfiguration`. The Firebase, notification icon, push capability and APNs/FCM steps below are then not needed, and other messaging plugins such as `firebase_messaging` can be used alongside: on Android the core disables its messaging service, and on iOS the plugin hands the notification delegate back, never claims background notifications and adds no presentation options. Until the first `initialize` on a fresh install, iOS still forwards through the plugin's delegate, passing every callback on to the app's delegate. Turning push on in a later app version enrolls the same installation.

On Android the plugin resolves the native core, `ai.cekat:cekat-mobile`, from Maven Central at the plugin's own version; the app needs only the `mavenCentral()` repository, which Flutter projects include. To build against an SDK checkout instead, include its module as `:cekat-mobile-core` in the host's `settings.gradle(.kts)`, as the example does; the plugin uses that project whenever it exists:

```kotlin
val corePath = System.getenv("CEKAT_CORE_PATH") ?: error("Set CEKAT_CORE_PATH to SDK checkout")
include(":cekat-mobile-core")
project(":cekat-mobile-core").projectDir = file("$corePath/android/cekat-mobile")
```

Apply the Google Services plugin in the app and provide its real `google-services.json`. Supply a valid monochrome drawable/mipmap NAME to `CekatAndroidConfiguration.smallNotificationIcon`; initialization fails for a missing resource. The example includes `ic_cekat_notification`. Enable app core-library desugaring when supporting API24/25. The core supplies backup exclusion resources, but the host must reference them or merge their exclusions into existing backup rules; the library does not replace host backup policy.

On iOS the published plugin carries the CekatMobile core sources, so no Podfile or Xcode change is needed. Under Swift Package Manager, Flutter's default since 3.44, they build as a `CekatMobile` target with Firebase from Swift Package Manager (11.15.0 up to 14.0.0). Under the CocoaPods fallback they compile into the plugin's own pod with the Firebase pods (11.15.0 up to 13.0). Do not also add `CekatMobile` to the app yourself.

To develop against an SDK checkout, set `CEKAT_CORE_PATH` to its absolute path before Flutter resolves Swift packages. A plugin checkout without the bundled copy (`scripts/release/bundle-ios-core.sh flutter` creates it) uses the SDK checkout around it; under CocoaPods the app's Podfile then adds `pod 'CekatMobile', :path => '<SDK checkout>'`, as the example's Podfile does.

### iOS delivery and signing

The backend app config selects `ios_delivery: "apns"` or `"fcm"`; Dart does not select the provider. Missing `ios_delivery` defaults to `fcm` for legacy backends. The iOS SDK always includes Firebase Messaging, but a backend selecting or defaulting to FCM also needs the FCM host configuration below. Unsupported values fail configuration; an unavailable or misconfigured selected provider reports `provider_not_configured` in native state.

Deploy clients compatible with the new provider before changing backend `ios_delivery`. The backend sends only to registrations matching its selected provider, so switching first can interrupt delivery until existing clients re-register.

- **Direct APNs:** No Firebase plist or Firebase APNs credential is required on iOS. If the app starts Firebase for another product, such as Crashlytics or Analytics, Firebase Messaging starts with it by default: it swizzles the app delegate and generates an FCM token. For APNs delivery, set host Info.plist `FirebaseAppDelegateProxyEnabled` and `FirebaseMessagingAutoInitEnabled` to `NO` to prevent that, unless the app uses Firebase Messaging itself. Enable Push Notifications and sign with a matching APNs entitlement and provisioning profile; configure the backend with the matching Apple APNs authentication credentials and topic/bundle ID. Set the host Info.plist string `CekatAPNsEnvironment` to `sandbox` when the signed `aps-environment` entitlement is `development`, or `production` when it is `production` (including App Store builds). The SDK does not inspect or validate the signed entitlement against this value: the host must ensure they match for every signed build. A missing or invalid value fails closed; build type, simulator, and debug flags do not select the APNs environment. Registration sends a lowercase hexadecimal APNs device token with `provider: "apns"` and `apns_environment` matching this setting.
- **FCM:** Supply the host's real `GoogleService-Info.plist` as an app bundle resource, configure APNs credentials in Firebase, and set `FirebaseAppDelegateProxyEnabled` to `false`. The adapter configures the default Firebase app if needed for FCM and the plist is present; incompatible delegate swizzling fails explicitly. The same build can also use APNs if the backend selects it. Android still requires Firebase regardless of the iOS selection.

Flutter's plugin forwards APNs registration success/failure and matching background remote notifications through the Flutter application-delegate lifecycle and composes notification delegates. Preserve that forwarding if customizing the AppDelegate or scene lifecycle; call the appropriate Flutter superclass methods, and do not replace the retained delegate afterward. For a custom native owner that bypasses Flutter's lifecycle, explicitly forward callbacks as described in the [native guide](../../../ios/docs/source-integration.md). Notification permission is requested separately from registration.

**Switching providers:**

1. For APNs, add the matching `CekatAPNsEnvironment` value to the iOS host Info.plist and preserve Flutter's lifecycle forwarding. The Firebase plist can stay.
2. For FCM, provide the Firebase plist and APNs credentials, disable swizzling as above, and rebuild.
3. Configure the target provider's backend credentials, deploy the compatible build, then change backend `ios_delivery`. Restart the app after the switch so native initialization fetches the new configuration and re-registers. Delivery may be interrupted for devices that have not re-registered. Verify on a signed physical device. See the [native switching guide](../../../ios/docs/source-integration.md#switching-ios-delivery-providers) for rollout details.

For iOS single-image alerts, add a Notification Service Extension using `CekatRichNotifications` as described in the [native guide](../../../ios/docs/source-integration.md#single-image-notification-service-extension). This extension is native and separate from the Flutter runtime, so `CekatRichNotifications` is not included in this package: add it to the extension target with Swift Package Manager from `https://github.com/cekataiofficial/cekat-mobile-sdk.git` at the same version as `cekat_mobile` (or with CocoaPods from the matching `v` release tag). Carousel and timer layouts are not supported. Android image notifications are handled by the native core and need no extra setup.

## Public API

```dart
final push = CekatPush.instance;
final stateSubscription = push.states.listen((state) {
  // Inspect operational state.error; Future completion is not fake success.
});
final opens = push.notificationOpens.listen((open) {
  // Raw deepLink, actionIdentifier, category and data preserved.
  // Authorize the current account before deciding whether to navigate.
});
final callbackErrors = push.errors.listen((error) { /* host reporting */ });
await push.initialize(const CekatPushConfiguration(
  baseUrl: 'https://your-real-service.example',
  appKey: 'YOUR_APP_KEY', sdkKey: 'YOUR_PUBLISHABLE_SDK_KEY',
  disableTrackDeviceInfo: true, // optional: omit device details from push registration
  android: CekatAndroidConfiguration(smallNotificationIcon: 'ic_cekat_notification'),
));
await push.requestNotificationPermission();
await push.identify(CekatIdentity(displayName: authenticatedDisplayName, email: authenticatedEmail, phone: authenticatedPhone));
await push.identifyVerified(
  identityIdentifier: authenticatedAccount,
  identityToken: authenticatedBackendTokenProvider,
  invalidateIdentityToken: authenticatedBackendTokenInvalidator,
);
await push.setPreferences({'marketing': false}); // {'*': false} turns all notifications off
await push.reportAction({'action': 'opened'});
await push.refresh();
final current = await push.getState();
await push.logout();
await push.detach();
```

Subscribe before initialization to observe initial state; notification opens also retain a bounded FIFO32 runtime queue until an open subscriber attaches. Both native and runtime queues clear on canonical native generation changes and local identity/lifecycle transitions. A single native event connection is established before every command, with Dart provider handlers registered before verified identity begins. Transition epochs prevent an identity call awaiting connection from superseding a later account/logout, and detach/reconnect operations are gated. Native configuration is immutable for a running installation adapter; changed configurations fail. Verified callbacks should capture an immutable authenticated account/session; never produce tokens from mutable global account state. Invalidation is awaited before the core requests its one replacement token. Logout/provider replacement/detach cancel requests; stale replies fail closed. Runtime `errors` exposes callback/bridge failures; native operational failures retain sanitized `code`, `operation`, `httpStatus`, and `nativeCode` in typed state. PlatformException contains sanitized bridge/configuration failures. Tokens and request credentials are never persisted by the Dart adapter.

Await `logout()` before revoking/deleting the host login session: an expired native association session may need the captured identity provider to renew for remote revocation. Logout cancels old in-flight replies and clears opens immediately. Logout clears the provider when settled unless a replacement identity has taken ownership. Detach or identity replacement also ends the old provider's ownership. Native operational remote failures remain visible in returned state; Future completion alone is not proof of remote revocation.

All state dimensions and platform fields are typed: initialization/provider/association/sync, authorization/display/channel states, IDs, preference version and observedAt. Permission returns granted/denied/notRequired. Notification raw deep links are not parsed or navigated. `eventMetadataKeys` selects up to16 unique metadata keys synchronously in native handling. Native notifications do not wait for Flutter; opens buffer FIFO32 (drop oldest), scoped to the native identity/install generation. There is no payload-equality dedupe or background Dart requirement. Cancel public Stream subscriptions yourself; `detach` disconnects runtime callbacks without closing the native SDK and later API calls reconnect.

Push registration includes available device ID, manufacturer, model and phone/tablet type by default. Set `disableTrackDeviceInfo: true` to omit all four; omission or `false` enables them. The next push update replaces backend device details, so omitted fields clear previously stored details. The separate installation ID and authentication are unchanged, and collecting these details does not prompt the user.

On iOS the plugin automatically attempts native bootstrap from the `CekatPushConfiguration` Info.plist dictionary before Dart initializes. If the dictionary is present, configure the same value there and in Dart, for example `<key>disableTrackDeviceInfo</key><true/>` inside the dictionary. Otherwise native registration can send device details before Dart runs, and a differing runtime configuration conflicts with the immutable bootstrap configuration. If the Android host supplies a `cekat_push_configuration` string resource, include the same boolean in that JSON and in Dart; native initialization checks the resource for a match, including when the host performs an early bootstrap.

## Activity, attribution and navigation

Analytics and install attribution are independently enabled by default, including before push permission or token registration. Configure `analyticsEnabled: false` and/or `attributionEnabled: false` to opt out from the start. The corresponding `await push.setAnalyticsEnabled(false)` and `await push.setAttributionEnabled(false)` controls stop collection and clear pending work; set true to resume. `disableTrackDeviceInfo: true` also applies to activity device information. Activity is best effort; completion means the native SDK accepted the operation, not that the server has delivered it.

Notification preferences, including the `*` switch that turns all notifications off, do not affect analytics or attribution. Activity events are forwarded by Pushapp to Cekat Track and are not stored as activity in Pushapp; attribution is handled separately. Activity delivery requires a configured, available Track backend.

Set these same booleans in any native early-bootstrap configuration (`CekatPushConfiguration` Info.plist dictionary on iOS, `cekat_push_configuration` JSON resource on Android) and in Dart. In particular, use `automaticPageTrackingEnabled: false` there and in Dart if Flutter owns navigation and no native host-container page should be recorded before Dart starts. Without that setting a native page recorded before the observer activates cannot be recalled. On iOS example plist syntax is `<key>automaticPageTrackingEnabled</key><false/>`, with the corresponding keys for the other controls. Native bootstrap configuration must match Dart initialization.

If attribution requires consent, use `attributionEnabled: false` in both native bootstrap and Dart before startup and enable it only after consent. The SDK does not call Apple's AdAttributionKit or SKAdNetwork conversion APIs.

```dart
await push.trackEvent('purchase_started', {'source': 'cart'});
await push.trackPage('checkout'); // explicit page; avoid duplicating an observed page
await push.setAnalyticsEnabled(false);
await push.setAttributionEnabled(false);
```

Event names match `^[A-Za-z0-9][A-Za-z0-9_.-]{0,199}$`; `mobile_page_view` and `mobile_installation_linked` are reserved. Up to 32 string properties are accepted. Keys must be nonempty UTF-8 strings of at most 100 bytes, without control characters; `mobile.page_name` and `mobile.identity_trust` are reserved. Values may be empty and must be at most 1,000 UTF-8 bytes. Page names must be nonblank and at most 200 UTF-8 bytes. Invalid input is rejected by the native SDK.

For automatic page views, initialize the SDK once, then create one tracker before building your app. A mapper must explicitly allow stable, non-sensitive page names; it can map a route object or its settings even when the route has no name. Never pass dynamic IDs, URLs, query strings, personal data or arbitrary route parameters as page names. Unknown routes and dialogs should return null. Route push, pop and replacement are observed, including initial navigation; adjacent route changes in one microtask are coalesced. A distinct observer is required for each nested `Navigator`, all from the same tracker. Native container fallback is suppressed while the tracker is active and restored according to `automaticPageTrackingEnabled` when disposed. Dispose the tracker before removing the integration; `push.detach()` also disposes it and native SDK operation remains independent of the detached Dart runtime. Recreate it after reconnecting.

```dart
final tracker = push.navigationTracker(routeName: (route) => switch (route.settings.name) {
  '/' => 'home',
  '/checkout' => 'checkout',
  _ => null,
});
if (!await tracker.ready) throw StateError('Navigation tracking unavailable');
runApp(MaterialApp(navigatorObservers: [tracker.observer()], home: const Home()));
// For a nested Navigator: observers: [tracker.observer()]
// On removal: await tracker.dispose();
```

`go_router` needs no package dependency from this SDK: pass `tracker.observer()` to `GoRouter(observers: [...])`, and use another observer in each `ShellRoute`/nested navigator. Map route names or explicitly recognized route settings to stable page names; do not automatically record `uri`, `location`, paths containing IDs, or query parameters. Only navigators supplied with observers can be tracked. For a `StatefulShellRoute` whose branches stay mounted offstage, retain each branch observer, create inactive branches with `tracker.observer(active: false)`, then on every branch switch call `oldObserver.setActive(false)` followed by `newObserver.setActive(true)`. This records the new branch's current route even when that Navigator did not change its top route; do this at the same time as your `goBranch` call. Async tracking and mapper failures appear on `push.errors`; await `tracker.ready` before constructing navigators if activation failure must be handled explicitly. Initial and pending page views are best effort and may be dropped on detach or account changes.

```dart
final branchObservers = [tracker.observer(), tracker.observer(active: false)];
// Supply branchObservers[0] and [1] to the respective StatefulShellBranch observers.
void switchBranch(StatefulNavigationShell shell, int index) {
  if (index != shell.currentIndex) {
    branchObservers[shell.currentIndex].setActive(false);
    branchObservers[index].setActive(true);
  }
  shell.goBranch(index);
}
```

Keep observers synchronized when the active branch changes due to deep links, redirects or restoration as well as taps. Determine the initially active branch from the router; an inactive branch need not have been built yet, in which case it is tracked when its first top route is reported.

## Example

`example` includes native Android/iOS projects and a real-host UI for lifecycle/state, permission, asserted and verified login, preferences, activity controls, route navigation, action reporting, notification opens and logout. Set `CEKAT_CORE_PATH` and configure real provider credentials for the chosen platform as described in the [example guide](example/README.md), then:

```sh
flutter run --dart-define=CEKAT_BASE_URL=https://your-real-service.example \
  --dart-define=CEKAT_APP_KEY=YOUR_APP_KEY --dart-define=CEKAT_SDK_KEY=YOUR_PUBLISHABLE_SDK_KEY \
  --dart-define=CEKAT_IDENTITY_TOKEN_URL=https://your-authenticated-host.example/token \
  --dart-define=CEKAT_IDENTITY_INVALIDATION_URL=https://your-authenticated-host.example/invalidate
```

These addresses are illustrative configuration names, not supplied endpoints. Missing host configuration errors explicitly. The example sends a POST JSON `{identityIdentifier}` with your entered real host-session Bearer credential; token response must be `{identityToken: string}`, invalidation must return2xx. Implement these endpoints in YOUR existing authenticated host backend; no SDK-side auth transport is invented. Sessions remain in memory. Use real physical-device APNs/FCM acceptance; emulator/UI alone cannot prove delivery. No credentials are committed.

Regenerate channels with the pinned Pigeon26.1.0: `flutter pub get`, then `dart run pigeon --input pigeons/bridge.dart`. Generated DTO/channel APIs are internal, not exported as the public surface.

## Verification and release limits

The plugin is published on pub.dev; its Android core comes from Maven Central and its iOS core is bundled in the package. Business signing and provider setup (Firebase, APNs) must still be supplied by the host. Signed-device APNs/FCM delivery remains a separate release gate; simulator or UI behavior does not prove delivery.
