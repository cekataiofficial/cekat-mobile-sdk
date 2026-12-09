# Cekat Mobile SDK reference

The detailed overview. For installation and a first working setup, start with the [README](../README.md).

Native Android/iOS push and activity SDKs with Flutter and React Native adapters for Cekat Pushapp. Android uses Firebase Cloud Messaging; iOS can use direct APNs or Firebase's APNs bridge. The native SDKs publish to Maven Central and Swift Package Manager, the adapters to pub.dev and npm, all at one shared version. This repository contains mobile clients and integration examples, not the backend service.

## Capabilities

- Event tracking without push: set `pushEnabled: false` to skip all Firebase/APNs setup. Turning push on later enrolls the same installation.
- Anonymous device enrollment before login, with a persistent installation UUID and securely stored installation secret.
- Asserted identity or business-signed identity token enrollment after login.
- SDK-managed, memory-only installation sessions with renewal and device/token/permission refresh.
- Versioned category preferences, notification receipt/open/action reporting, and account-isolated pending events.
- Logout revocation and credential rotation followed by fresh anonymous enrollment; category preferences, including a `*` switch that turns all notifications off, without affecting analytics or attribution.
- Template-defined notification data, configurable Android channels, and host-owned tap navigation.
- iOS notification service extension for a single HTTPS image; Expo prebuild automates it and CocoaPods hosts can generate it during installation. Carousel and timer presentation are not supported.
- Automatic device identifier, manufacturer, model and phone/tablet classification; set `disableTrackDeviceInfo: true` in initialization configuration to omit them.
- Token-independent activity enrollment, automatic native page views, explicit string-valued custom events, and optional navigation integrations for Compose, SwiftUI, Flutter, React Navigation and Expo Router.
- Android Play Install Referrer and iOS Apple Ads attribution, with separate collection controls. Pushapp stores attribution and forwards activity events to Cekat Track without storing activity.

## Requirements

| Platform | Minimum runtime | Development tools |
| --- | --- | --- |
| Android | Android API 24 | JDK 17, Gradle 8.10.2, Android SDK 35, AndroidX |
| iOS | iOS 15 | Swift 6 and Xcode for native iOS builds |
| Flutter adapter | Android API24, iOS15 | Flutter >=3.44, Dart >=3.12; exercised with Flutter3.47.8/Dart3.13.7 |
| React Native/Expo adapter | Android API24, iOS16.4 | Expo SDK 57 and 58 (React Native 0.86 and 0.88); custom native builds required |

Android apps supporting API 24/25 must enable core-library desugaring. The iOS Foundation client and regression suite also run on macOS; macOS is not a push-delivery target.

## Integration

Start with the platform guide for installation instructions and complete lifecycle forwarding:

- [Android integration](../android/docs/source-integration.md): add `ai.cekat:cekat-mobile` from Maven Central and configure Firebase Messaging in the host app.
- [iOS integration](../ios/docs/source-integration.md): add the `CekatMobile` Swift package, configure direct APNs or Firebase, and forward the corresponding notification lifecycle callbacks.
- [Flutter adapter](../packages/flutter/cekat_mobile/README.md): the `cekat_mobile` pub.dev plugin, private generated Pigeon channels, and a [runnable Android/iOS example](../packages/flutter/cekat_mobile/example/README.md).
- [React Native/Expo adapter](../packages/react-native/README.md): the `@cekatai/react-native-push` npm package, one Expo Module, configuration plugin, bare Expo-module integration instructions, and a [runnable Expo example](../examples/expo/README.md).

Expo Go is unsupported: Cekat requires a custom development/production binary. Default adapters own messaging; `firebase_messaging`, `@react-native-firebase/messaging`, and automatic `expo-notifications` coexistence are not supported. Installation guides specify one native client and one notification-routing consumer, native bootstrap, callback ownership, and account-scoped pending opens. Native sessions/secrets remain native; verified-token callbacks are unavailable without their attached Dart/JS runtime and must be restored after login/runtime recovery. Keep the old host token provider available until logout settles so remote revocation can renew an expired session.

The business supplies the Pushapp base URL, `appKey`, publishable `sdkKey`, notification categories, and Android channel IDs. Configure the host's exact application ID or bundle identifier. HTTPS is required except loopback HTTP in debug builds.

By default the SDK sends best-effort device information during registration, identification and refresh. Android uses `ANDROID_ID`; iOS uses `identifierForVendor`. These identifiers can change and must not be used for authentication. Set `disableTrackDeviceInfo` to `true` to omit all four optional device fields; the next device update also clears previously saved values on Pushapp. Review privacy disclosures and the impact of linking installations across logout. Deploy the updated Pushapp API and database migrations before enabling this SDK.

If using native bootstrap, set the same option in the bootstrap configuration and in the framework's `initialize` call; bootstrap can register before JavaScript or Dart starts. Adapter configuration is immutable within a process, so change it before startup.

1. Configure Firebase for Android. For iOS, enable Push Notifications and configure Pushapp for direct APNs or for Firebase with APNs credentials; follow the iOS guide for the matching SDK build and host setup.
2. Create one process-owned SDK client and call `initialize` with the business configuration. Analytics and attribution enroll independently of the push provider token; initialization does not prompt for notification permission.
3. After login, call `identify(PushIdentity)` or identify with an `IdentityTokenProvider`, according to the business's identity enforcement setting.
4. Request notification permission from contextual host UI and forward token/settings changes.
5. Consume notification opens through one callback/stream path. The host validates data, authorizes access, and performs navigation.
6. Call `logout()` at sign-out. For an in-app "all notifications off" switch, call `setPreferences` with `"*": false`; analytics and attribution have separate controls.

Do not pass host OIDC access tokens or dashboard credentials as installation sessions. Verified identity tokens must be signed by the business server; the provider owns secure token caching, supplies a stable local account identifier, and refreshes rejected or expired tokens. For sensitive notifications, use backend-enforced verified identity rather than trusting client-asserted email/phone.

## Activity and attribution

`trackEvent` sends a custom event with string properties; `trackPage` reports a page explicitly. Native Activity/UIKit fallbacks observe eligible screens automatically. Framework and declarative navigation require the one-time integrations in the platform guides; native lifecycle alone cannot observe every logical route. Use stable page names rather than personal information or dynamic URL parameters.

`analyticsEnabled` and `attributionEnabled` default to true and can be disabled separately before native bootstrap. Runtime opt-outs persist until explicitly re-enabled. Hosts must obtain any required consent and make accurate privacy disclosures before collection; `disableTrackDeviceInfo` also omits the activity device ID. Activity is bounded, in-memory and best effort. Pushapp resolves the installation's contact and forwards activity to Cekat Track; it does not store activity events. Deploy the Pushapp and Track changes and follow the data-platform shadow-table cutover before expecting mobile events in existing reports.

## Notification contract

`NotificationPayload` exposes the complete flat template string-data map, an arbitrary string category, and an optional raw `deep_link`. A minimal example is:

```json
{
  "category": "orders",
  "order_number": "ORD-42",
  "deep_link": "store://orders/ORD-42"
}
```

There is no required payload schema version, Pushapp message ID, resource pointer, content version, collapse key, or expiry field. Firebase title/body and APNs presentation fields are separate from business data. Provider message IDs are used only for local deduplication, not uploaded as Pushapp message IDs. Provider TTL controls expiry.

Choose identifying event metadata explicitly using `eventMetadata`; automatic events default to empty metadata. The backend accepts at most 16 string entries. Preferences accept up to 32 arbitrary template categories; each map replaces prior preferences, and unlisted categories remain opted in.

This contract is a breaking cutover from the earlier `NotificationPayloadV1` and host-access-token/session APIs. Use the current platform guides.

## Repository layout

| Path | Contents |
| --- | --- |
| `android/cekat-mobile/` | Android library and consumer regression tests |
| `ios/` | Swift package, iOS adapters, and Foundation regression tests |
| `Package.swift`, `CekatMobile.podspec` | The Swift package customers install, and a podspec for local CocoaPods consumption of the same sources |
| `packages/flutter/cekat_mobile/` | Flutter plugin, typed public API, generated channels and native example |
| `packages/react-native/` | TypeScript API, Expo Module and static native configuration plugin |
| `examples/expo/` | Real-host-configured Expo development-build example |
| `android/contracts/`, `ios/contracts/` | Matching flat notification-data schemas |
| `scripts/verify-contracts.sh` | Checks that the Android and iOS notification-data schemas match |
| `scripts/release/` | `bump-version.sh` (one version everywhere) and `bundle-ios-core.sh` (copies the iOS core into the adapters before publishing) |
| `scripts/ci/`, `.github/workflows/` | CI builds of the examples and the iOS Firebase range; `ci.yml` checks pull requests, `release.yml` publishes a `v*` tag |

## Verification

From `android`, with JDK 17 and Android SDK 35 configured:

```sh
./gradlew :cekat-mobile:testDebugUnitTest :cekat-mobile:assembleDebug
```

The native wrapper pins Gradle8.10.2 and verifies its distribution checksum. The repository's Flutter and Expo examples include `android/cekat-mobile` from source as `:cekat-mobile-core`, so they build against unreleased changes.

From the repository root:

```sh
swift test
```

Standalone Apple Command Line Tools may require additional Swift Testing framework flags; see the [iOS verification instructions](../ios/docs/source-integration.md#local-verification).

From the repository root:

```sh
bash scripts/verify-contracts.sh
```

Current adapter verification: 64 Android native/bridge tests and native assembly, 61 Swift Foundation/bridge tests, 14 Flutter tests plus analysis, and 37 React Native/runtime/plugin tests plus TypeScript build passed. Flutter and Expo Android samples and CocoaPods iOS simulator apps compiled. Android emulator smoke exercised native state through both framework surfaces. An isolated iOS real-HTTP smoke exercised enrollment and preference update. These checks do not prove physical FCM/APNs delivery.

## Security and operations

Never commit or log installation secrets, installation sessions, identity JWTs, FCM tokens, Firebase sender credentials, APNs private keys, or signing credentials. SDK keys are publishable app-scoped configuration, not user authentication. Host Firebase configuration and machine-local settings are excluded by `.gitignore`; provide them through the host application and local development setup.

Logout errors mean remote revocation could not be confirmed, even though local credentials rotate. Engagement events are best effort; queue durability differs by platform. See [customer Firebase onboarding](customer-firebase-onboarding.md).
