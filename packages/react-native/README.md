# @cekatai/react-native-push

Adapter over the canonical Cekat Android/iOS SDK for Expo SDK **57** and **58** (React Native **0.86** and **0.88**). Each supported SDK is built in CI; when a new Expo SDK ships, it is added and the oldest is dropped. The stable Expo Modules DSL is used; Expo Modules 2 beta and React Native SPM integration are not supported. Requires a custom development client or production native build. **Expo Go has no implementation or mock fallback.** This private package is not published and cannot obtain native dependencies from a registry.

## Install and prebuild / EAS

```sh
npx expo install @cekatai/react-native-push expo-modules-core
```

The package carries the iOS core sources in `ios-core/`, which the config plugin adds as local `CekatMobile` pods, and its Android module resolves the core, `ai.cekat:cekat-mobile`, from Maven Central at the package's version. EAS builds need nothing beyond `node_modules`.

To build against an SDK checkout instead, set the plugin's `corePath` to it: iOS then uses the checkout's sources and Android includes `android/cekat-mobile` from source as `:cekat-mobile-core`. Inside the SDK repository the checkout is detected without `corePath`. Build the package first with `npm install && npm run build` in `packages/react-native`, and keep the checkout inside the EAS upload.

Android always requires Firebase. iOS can use direct APNs without a Firebase project; configure your backend's `ios_delivery` as `apns` and its APNs credentials. The iOS SDK always includes the Firebase Messaging pods, but starts Firebase only for FCM delivery. Do not commit Firebase credentials or host sessions. An SDK key is a shipped publishable application key, not a server signing/service-account key.

```js
// app.config.js — no runtime callbacks here
module.exports = {
  expo: {
    ios: { bundleIdentifier: 'your.business.app' },
    android: { package: 'your.business.app', googleServicesFile: './google-services.json' },
    plugins: [['@cekatai/react-native-push', {
      // corePath: '../cekat-mobile-sdk', // optional: build the native core from an SDK checkout
      iosDelivery: 'apns', // native dependency selection; backend chooses the runtime provider
      apsEnvironment: 'development', // must match the SIGNED aps-environment; use production for production signing
      androidNotificationIcon: './assets/notification.png', // monochrome white, transparent background; vector XML also supported
      configuration: {
        baseUrl: process.env.CEKAT_BASE_URL,
        appKey: process.env.CEKAT_APP_KEY,
        sdkKey: process.env.CEKAT_SDK_KEY,
        eventMetadataKeys: ['order_number'],
        analyticsEnabled: true, // default true; set false here to disable before native startup
        attributionEnabled: true, // independent, default true
        automaticPageTrackingEnabled: true, // set false when a JS navigator owns page tracking
        disableTrackDeviceInfo: true, // optional: omit device details from push registration
        android: {
          smallNotificationIcon: 'ic_cekat_notification',
          channels: [{ id: 'orders', name: 'Orders' }], defaultChannelId: 'orders',
        },
      },
    }]],
  },
};
```

**Event tracking only:** set `pushEnabled: false` in `configuration` and pass the same configuration to `CekatPush.initialize`. The plugin then needs no `googleServicesFile`, `apsEnvironment`, `androidNotificationIcon` or `configuration.android`. It adds no push entitlement, background mode or notification service extension, removes Cekat's Android messaging service, and allows `expo-notifications` or `@react-native-firebase/messaging` in the same app. If an earlier build ran with `pushEnabled: false`, run `npx expo prebuild --clean` when turning push on. Turning push on in a later app version enrolls the same installation.

For iOS FCM instead, set `iosDelivery: 'fcm'`, supply `ios.googleServicesFile: './GoogleService-Info.plist'`, and configure the backend `ios_delivery` as `fcm` (missing backend selection defaults to FCM). An FCM build also supports direct APNs when the backend selects it, provided `apsEnvironment` is set. Expo defaults `iosDelivery` to `apns`; for APNs the plugin sets `FirebaseAppDelegateProxyEnabled` and `FirebaseMessagingAutoInitEnabled` to `false` unless the app sets them, so Firebase Messaging stays idle if the app starts Firebase for another product. A build without `ios.googleServicesFile` used with an FCM backend reports provider configuration failure; rebuild with FCM configuration instead of silently falling back. Rerun prebuild after changing `iosDelivery`.

For direct APNs, `apsEnvironment` is required and must match the actual signing profile entitlement on each build: `development` maps to `CekatAPNsEnvironment=sandbox`, `production` to `production`. The Info.plist value is explicit because iOS does not expose a supported API to read the signed entitlement at runtime; it is not inferred from debug/release. Verify the signed entitlement and backend APNs credentials when changing profiles. Missing or invalid APNs environment fails registration.

When the backend selects APNs, the SDK registers the native device token as lowercase hexadecimal with `provider=apns` and the configured APNs environment. It does not expose that token to JavaScript. Ensure the selected environment and backend credentials match the signed app, including when distributing production builds.

**Switching Expo iOS providers:**

1. For APNs, set `apsEnvironment` to match signing. Keep `iosDelivery: 'fcm'` if the build should support both providers, or set `iosDelivery: 'apns'` for a build without Firebase configuration. For FCM, set `iosDelivery: 'fcm'` and provide `ios.googleServicesFile` as above.
2. Run prebuild after changing the plugin configuration, then build and deploy the compatible app. Configure the target provider's backend credentials before changing backend `ios_delivery`.
3. Restart the app after the backend switch so initialization fetches the new selection and re-registers the token. Devices that have not re-registered may miss notifications; verify on a signed physical device. See the [native switching guide](../../ios/docs/source-integration.md#switching-ios-delivery-providers).

Then `npx expo prebuild` and `npx expo run:android` / `npx expo run:ios`, or EAS Build. EAS must upload the **entire local core path and adapter**, not only the JS package. In a monorepo run EAS with the workspace/root sources included; an external directory above the uploaded root is unavailable remotely. The plugin validates this local source contract and writes relative native dependency paths: Android includes `:cekat-mobile-core` directly from canonical `core/android/cekat-mobile` under the host's AGP/Kotlin toolchain; iOS `apple.extraPods` adds the local `CekatMobile.podspec`. There is no empty placeholder npm core package and no publication requirement for this workflow. A registry release remains gated on a distributable/bundled/published native core.

The plugin installs the sole Android Cekat FCM service, merges both Android backup exclusion formats while preserving host includes/excludes/settings, requires a real icon, enables app core-library desugaring, preserves higher host deployment targets, adds push entitlement/background mode, and disables Firebase swizzling for iOS FCM builds. Native lifecycle listeners and the AppDelegate subscriber bootstrap configuration before JS starts. Neither notification delivery nor completion handlers waits for JS. Configuration is immutable for the process; runtime `initialize` must match bootstrap settings.

Push registration includes available device ID, manufacturer, model and phone/tablet type by default. Set `disableTrackDeviceInfo: true` to omit all four; omission or `false` enables them. The next push update replaces backend device details, so omitted fields clear previously stored details. The separate installation ID and authentication are unchanged, and collecting these details does not prompt the user.

For Expo, set the option in the plugin's `configuration` **and** pass the same value to runtime `CekatPush.initialize`. Native bootstrap can register before JS runs, so setting it only at runtime is too late for privacy and conflicts with the immutable bootstrap configuration. For manual integration, also put the matching boolean in Android's `cekat_push_configuration` JSON and the iOS `CekatPushConfiguration` Info.plist dictionary before startup (e.g. `"disableTrackDeviceInfo": true` in JSON and `<key>disableTrackDeviceInfo</key><true/>` in the plist dictionary).

During prebuild the plugin merges the Cekat pod with existing `apple.extraPods` after other Podfile-property mods. For Android it merges the exclusion into the final host-referenced backup XML files, including qualified resources; without host rules it creates Cekat-specific files. Explicitly disabled backup remains disabled.

For image notifications, iOS prebuild automatically creates and embeds `CekatNotificationService` using the canonical SDK Swift sources directly, without linking Firebase or the app SDK into the extension. Install CocoaPods (`pod` on `PATH`) before prebuild; the plugin runs the SDK installer in CocoaPods' Ruby environment. Repeat prebuild after changing host signing settings. A clean prebuild recreates the extension. Do not edit generated extension files or add a second notification service extension: the installer rejects incompatible or unmanaged targets and files instead of replacing them. Expo Go cannot run the extension.

The Expo config must provide an explicit `ios.bundleIdentifier`. EAS CNG credentials are declared automatically for `CekatNotificationService` as `<ios.bundleIdentifier>.CekatNotificationService`, without push entitlements on the extension. This identifier must match the selected Xcode host bundle identifier in every build configuration; configure app variants explicitly rather than putting unresolved Xcode variables in Expo config. Configure signing credentials for both app and extension in EAS or Xcode. The supported native layout has one host `.xcodeproj`; if it contains multiple app targets, set plugin option `iosHostTarget` to the desired target name. Other existing app extension metadata is preserved.

With push on, `expo-notifications` and `@react-native-firebase/messaging` are rejected as competing owners. A manually declared second `MESSAGING_EVENT` service is also rejected. Do not override/wrap the retained Cekat UN/Firebase proxy after startup. If a host must own a messaging service, use the manual single-owner forwarding setup below instead of automatic prebuild.

## Typed API

```ts
import { CekatPush } from '@cekatai/react-native-push';

const opens = await CekatPush.subscribeNotificationOpens(open => {
  // open.payload.data/category/deepLink, open.actionIdentifier
  // Raw payloads are untrusted. Authorize navigation/resource access in your host.
});
const states = await CekatPush.subscribeState(state => console.log(state));
await CekatPush.initialize({ ...configuration, disableTrackDeviceInfo: true }); // match plugin/native bootstrap
await CekatPush.requestNotificationPermission(); // contextual UI only, never automatic on init
await CekatPush.identify({ displayName: 'Jane', email: 'jane@example.com' });
await CekatPush.identifyVerified({
  identityIdentifier: hostAccount.id, // immutable stable LOCAL account queue key
  identityToken: () => authenticatedHostBackend.getBusinessSignedIdentityToken(),
  invalidateIdentityToken: () => hostTokenCache.invalidate(),
});
await CekatPush.setPreferences({ orders: true, promotions: false });
await CekatPush.trackEvent('checkout_started', { source: 'cart' }); // string properties only
await CekatPush.trackPage('Checkout');
await CekatPush.setAnalyticsEnabled(false); // stop activity and discard pending activity
await CekatPush.setAttributionEnabled(false); // independent of analytics and notifications
await CekatPush.reportAction({ order_number: 'ORD-123' });
await CekatPush.refresh();
const state = await CekatPush.getState();
await CekatPush.logout(); // rotate to a new anonymous installation, even if DELETE fails
await CekatPush.unregister(); // inspect state: success stops enrollment until initialize/identify
opens.remove(); states.remove();
// Only when the entire JS consumer goes away (not every screen unmount):
await CekatPush.detach(); // cancels pending providers and detaches sink; NEVER closes native SDK
```

`PushConfiguration`, `PushIdentity`, `VerifiedIdentityProvider`, `PushState`, `PushError`, `NotificationPayload`, `NotificationOpen`, `NotificationPermission`, `PushSubscription` are exported types. Permission is `granted | denied | not_required`. Operational errors are returned as `state.error` with sanitized `code`, `operation`, nullable `httpStatus` and `nativeCode`, rather than fake successful states. Argument/configuration/bridge failures reject. `preferenceVersion` rejects values beyond JS's safe integer limit. Preferences replace the complete map, max 32 arbitrary categories; unspecified categories remain opted in. Event metadata keys are an immutable max16 allowlist selected natively; no provider token is exposed.

One native event connection fans out to public subscribers. Cold opens are FIFO bounded32 until a routing subscriber appears; native installation/account generation transitions drop old opens. Register routing early, preferably before initialization/login. Callback handlers are installed **before** verified identify is invoked. The internal request/resolve protocol acknowledges async cache invalidation before one replacement token request. Detach, provider replacement, logout/unregister and native timeout cancel outstanding callbacks; late results cannot bind a different account. A provider must never return another account's token under the same identifier. Host token caching remains host-owned and memory/secure storage policy is outside this adapter.

During logout/unregister the captured account provider is available for native session renewal; preexisting in-flight token replies are cancelled. Unregister is push-only: it preserves the verified identity provider even after success, so analytics can renew the identified session. Keep the host account and token source available until logout or identity replacement. Await logout **before** destroying your host login/session or invalidating its token source. Logout rotates locally and clears the provider, including remote failure. Inspect the returned state/error for push unregister failures. Never keep a different user's token in a shared provider cache.

### Activity and navigation

Analytics and install attribution default to enabled independently, including before JS starts. Set `analyticsEnabled` or `attributionEnabled` to `false` in the Expo plugin configuration **and** use the same values for `initialize`; for bare React Native put them in both Android `cekat_push_configuration` and iOS `CekatPushConfiguration` before application startup. `setAnalyticsEnabled` and `setAttributionEnabled` change them independently at runtime. `disableTrackDeviceInfo` also applies to activity. Pages and events use native enrollment/identity and bounded best-effort delivery; don't put secrets, personal data, dynamic parameters, or URLs in names or properties. `trackEvent` accepts a string name and string-to-string properties; `trackPage` accepts a named page. Native validation applies to both.

Native bootstrap runs from the application lifecycle for both Expo prebuild and the documented bare setup. If integrating without that bootstrap, initialize and await `CekatPush.initialize` before attaching a navigator tracker; uninitialized activity calls reject instead of being buffered in JS.
Notification `unregister` controls push enrollment, not the independent analytics or attribution settings. Use their explicit controls for collection consent.

For consent-gated attribution set `attributionEnabled: false` in the plugin or native bootstrap **and** matching runtime configuration before native startup; enable it after consent. The SDK does not call Apple's AdAttributionKit or SKAdNetwork conversion APIs.

To track a React Navigation container, attach once to its ref before it becomes ready and dispose with the root container. The observer listens to `ready` and `state`, reads the active nested leaf, tracks the initial route and route transitions, and ignores repeated state for the same route key. It records registered route names, never parameters:

```tsx
import { useEffect } from 'react';
import { NavigationContainer, createNavigationContainerRef } from '@react-navigation/native';
import { trackReactNavigation } from '@cekatai/react-native-push';

const navigationRef = createNavigationContainerRef();
function App() {
  useEffect(() => {
    const tracking = trackReactNavigation(navigationRef);
    return () => tracking.remove();
  }, []);
  return <NavigationContainer ref={navigationRef}>{/* your navigators */}</NavigationContainer>;
}
```

For Expo Router, install `expo-router` in the app and call the optional separate entry point once in the **root** layout, not in each screen:

```tsx
import { Stack } from 'expo-router';
import { useExpoRouterTracking } from '@cekatai/react-native-push/expo-router';

export default function RootLayout() {
  useExpoRouterTracking();
  return <Stack />;
}
```

The hook uses selected file segments, such as `/(tabs)/profile/[id]`, not the resolved path, query, or route parameters; it follows nested navigation and reports the initial active route and subsequent route changes. Neither router is a mandatory package dependency. Avoid registering both trackers for the same navigation tree. Optional `onError` on either integration receives bridge errors; default logging does not print event data.

When framework navigation owns screens, set `automaticPageTrackingEnabled: false` in native/bootstrap and matching runtime configuration to prevent the native host container being reported before JS attaches. The observer also suppresses native automatic page tracking while mounted. With the default `true`, native host tracking may run before the framework observer attaches and resumes after it is removed; use that only if this fallback is desired. `detach` releases the JS owner and native framework suppression; it does not close the native SDK.

## Manual bare React Native integration

React Native 0.86 or 0.88 must first install Expo modules for the matching Expo SDK (57 or 58) using the [Expo bare integration guide](https://docs.expo.dev/bare/installing-expo-modules/). Your iOS AppDelegate must inherit `ExpoAppDelegate`; Android must use Expo's `ReactActivityDelegateWrapper` and `ApplicationLifecycleDispatcher`. Expo autolinking registers `CekatPushPackage`, `CekatPushModule`, and `CekatPushAppDelegateSubscriber`; **do not regex-patch AppDelegate/MainActivity or register a second module manually**.

Without prebuild apply these host changes yourself:

1. Android needs nothing for the core: the module depends on `ai.cekat:cekat-mobile` from Maven Central. (To build against an SDK checkout, `include ':cekat-mobile-core'` with `project(':cekat-mobile-core').projectDir` set to its `android/cekat-mobile`; the module uses that project when it exists.) Use JVM17, minSdk24+, app `coreLibraryDesugaringEnabled true` and `coreLibraryDesugaring 'com.android.tools:desugar_jdk_libs:2.1.5'`. Configure Google's standard services Gradle plugin and real `app/google-services.json`.
2. Add string resource `cekat_push_configuration` containing the same JSON wire configuration (Android XML/string-escape quotes correctly), a valid named drawable, and backup exclusions `<exclude domain="sharedpref" path="dev.cekat.mobile.push.xml" />` in **both** full-backup-content and cloud-backup/device-transfer data-extraction-rules. Preserve existing rules, or disable backup. Native core manifest supplies Internet, POST_NOTIFICATIONS, permission Activity and the non-exported Cekat service.
3. iOS Podfile inside the app target: `pod 'CekatMobile', :path => '../node_modules/@cekatai/react-native-push/ios-core'` (the bundled core; or an SDK checkout); keep `use_expo_modules!`. CekatMobile always depends on the Firebase Messaging pods; with static libraries, use modular headers for FirebaseCore, FirebaseCoreInternal, FirebaseMessaging and GoogleUtilities. For direct APNs no GoogleService-Info.plist is required; set Info.plist `FirebaseAppDelegateProxyEnabled` and `FirebaseMessagingAutoInitEnabled` to `false` if the app starts Firebase for another product. For FCM add a real GoogleService-Info.plist to the app target plus `FirebaseAppDelegateProxyEnabled = false`. Always add the `CekatPushConfiguration` plist dictionary, Push Notifications capability/`aps-environment`, and `remote-notification` background mode. Direct APNs also requires Info.plist `CekatAPNsEnvironment` of `sandbox` for a signed development entitlement or `production` for a signed production entitlement. This explicit value must match the actual signed profile. Backend `ios_delivery` selects the runtime provider; missing means FCM. iOS minimum16.4.
4. If the host owns FCM, remove only `ai.cekat.mobile.CekatFirebaseMessagingService` using manifest merger `tools:node="remove"`; forward `onMessageReceived`, `onNewToken`, `onDeletedMessages` to **the same** `CekatPushAdapter.getInstance(context)` from native coroutines. Keep one service owner. iOS existing notification/Firebase delegates must be installed before Cekat lifecycle forwarding so they can be composed, not replaced afterward.

**Switching bare React Native iOS providers:** For APNs, add the matching `CekatAPNsEnvironment` to the host Info.plist and preserve Expo AppDelegate forwarding. The Firebase plist can stay. For FCM, add the plist and Firebase APNs credentials, and rebuild as described above. Configure the target provider's backend credentials and deploy compatible clients before switching `ios_delivery`; restart the app afterward to fetch the new selection and re-register. Verify on a signed physical device; devices that have not re-registered may miss notifications.

For image notifications without Expo prebuild, add the following at the top level of the iOS Podfile, adjusting the SDK and project paths to your layout. It runs during each `pod install`, creates the extension and embeds it into the app:

```ruby
sdk_root = File.expand_path('../node_modules/@cekatai/react-native-push/ios-core', __dir__)
require File.join(sdk_root, 'scripts/cekat_rich_notifications')
CekatRichNotifications.install(
  project_path: File.join(__dir__, 'YourApp.xcodeproj'),
  sdk_root: sdk_root
)
```

If the project has multiple application targets, pass `host_target: 'YourApp'`. Configure signing for `<host bundle ID>.CekatNotificationService`; rerun `pod install` after changing the host's bundle ID, team, deployment target or version. The generator will not overwrite an existing notification service extension; integrate the shared handler into it manually instead. The SDK checkout must remain available at build time. iOS image pushes require an alert with `aps.mutable-content=1`, `cekat="1"`, `layout="image"` and a single HTTPS `image_url` or `fcm_options.image`. Delivery and presentation need signed-device verification.

Canonical native client session/installation storage, device observations, HTTP auth, display and renewal remain single-sourced; JS does not persist JWTs, tokens or session bearers. No mandatory background/headless JS task, Expo Push token, chat UI or automatic deep-link navigation is added. Physical delivery additionally requires valid backend APNs credentials (and Firebase credentials for FCM) and real hardware; simulator/UI/build evidence is not push delivery proof.

## Development checks

After all native and package edits land, integration owner runs `npm run build`, `npm test`, example `npm run typecheck`, clean Expo prebuild and Android/iOS native builds. Regression tests exercise callback ordering/cancellation, async invalidation acknowledgment, bounded generation-scoped opens, exact state errors/safe integers, and plugin configuration/backup/dependency merge boundaries, not copied-source assertions.
