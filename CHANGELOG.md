# Changelog

## 0.2.0 (2026-12-16)

The first stable release of the Cekat Mobile SDK. It brings push notifications, event tracking and install attribution to native Android, native iOS, Flutter and React Native/Expo apps, each installed from its platform's registry. The code is the same as in 0.2.0-beta.1. Only the documentation has changed since then.

### What's included

- **Push notifications** through Firebase Cloud Messaging, or direct APNs on iOS, whichever the Cekat backend selects. The SDK reports notification opens and keeps deep links.
- **Images in notifications** on Android. On iOS they need the `CekatRichNotifications` notification service extension, which Expo prebuild and the React Native CocoaPods installer add for you. Single-image notifications only, without carousel or timer layouts.
- **Tracking-only mode.** Set `pushEnabled: false` to use the SDK for events and page views without any Firebase, APNs or notification-icon setup. Another messaging library can then handle push in the same app.
- **Events and page views:** custom events with string properties, automatic page views, and navigation integrations for native, Flutter and React Native apps.
- **Install attribution** from the Play Install Referrer on Android and from Apple Ads on iOS. Analytics and attribution each have their own on/off setting, and the setting persists.
- **Identity and preferences:** identify the user after login and revoke the installation on logout. Per-category notification preferences include the `*` key, which turns every category off for an in-app "all notifications off" switch.
- **Device information:** device ID, manufacturer, model and phone/tablet type. `disableTrackDeviceInfo` turns off all four.
- **Clear setup errors.** If the app in the Cekat dashboard has no package name or bundle ID, the SDK reports `application_id_not_registered`. If the app's ID differs from the one in the dashboard, it reports `application_id_mismatch`. Both are fixed in the dashboard, without an app release.

### Requirements

- **Android:** minSdk 24.
- **iOS:** iOS 15 or later. Firebase Messaging from 11.15.0 up to, but not including, 14.0.0 with Swift Package Manager, or 13.0 with CocoaPods.
- **Flutter:** Flutter 3.44 or later.
- **React Native / Expo:** Expo SDK 57 or 58 (React Native 0.86 to 0.88).

### Upgrading

- **From 0.2.0-beta.1:** change the version number. Nothing else changed.
- **From a local checkout of the SDK** (before the registry releases):
  - Kotlin packages and the Maven group moved from `dev.cekat` to `ai.cekat`. Stored installations are kept.
  - The Flutter plugin's Android package moved from `dev.cekat.flutter` to `ai.cekat.flutter`.
  - The React Native package is now `@cekatai/react-native-push` (it was `@cekat/react-native-push`). Update `package.json`, imports and the `app.config` plugin entry.
  - Exhaustive `switch`/`when` over `PushFailure` and `PushErrorCode` need the two new application-ID cases. Exhaustive switches over the Swift `PushProviderStatus` need the new `unavailable` case.
- **iOS image extension:** `CekatRichNotifications` is not on CocoaPods trunk or pub.dev. Add it from this repository with Swift Package Manager (exact version `0.2.0`) or with CocoaPods (`:tag => 'v0.2.0'`). See [the iOS guide](https://github.com/cekataiofficial/cekat-mobile-sdk/blob/v0.2.0/ios/docs/source-integration.md#single-image-notification-service-extension).

The full list of changes is under 0.2.0-beta.1 in the [changelog](https://github.com/cekataiofficial/cekat-mobile-sdk/blob/v0.2.0/CHANGELOG.md). Setup for each platform is in the [README](https://github.com/cekataiofficial/cekat-mobile-sdk/blob/v0.2.0/README.md).

## 0.2.0-beta.1 (2026-12-10)

- Add `pushEnabled` (default `true`) to initialization configuration on every platform. Set it to `false` to use the SDK for event tracking only: Android needs no Firebase setup, notification icon or launch Activity, and creates no notification channels; iOS needs no APNs or Firebase setup and ignores the backend's `ios_delivery`. Turning it on in a later app version enrolls the same installation for push, keeping its tracking history.
- With push off, Android disables the SDK's Firebase messaging service at `initialize`, so another FCM service in the app receives messages, and the Flutter and React Native iOS adapters hand the notification delegate back, never claim background notifications, and add no foreground presentation options.
- **Breaking (Swift):** `PushProviderStatus` gains `unavailable`, reported while push is off, matching Android's `UNAVAILABLE` and the `unavailable` adapter state. Exhaustive `switch` statements over it need a new case.
- Document the reserved `*` preference key: `setPreferences` with `"*": false` turns every notification category off, for an in-app "all notifications off" switch. It needs a Pushapp version that supports the key.
- Report why the SDK does nothing when the app in Cekat has no package name or bundle ID (`application_id_not_registered`) or a different one (`application_id_mismatch`), instead of a generic `invalid_response`. Both are fixed in the Cekat dashboard without an app release. **Breaking:** exhaustive `switch` over `PushFailure` (Swift) and `when` over `PushErrorCode` (Kotlin) need the new cases.
- Replace the root README with a short setup guide for each platform, in tracking-only and push modes. The previous overview is now [docs/reference.md](docs/reference.md).
- **Breaking:** Kotlin packages, Android namespaces and the Maven group move from `dev.cekat` to `ai.cekat` (for example `ai.cekat.mobile.CekatPushClient`). Stored installations are kept: the preferences file, keystore alias and backup rule path keep their original names.
- Publish the Android SDK to Maven Central as `ai.cekat:cekat-mobile`, and the iOS SDK through Swift Package Manager from this repository's release tags.
- Add `scripts/release/bump-version.sh` to set one release version everywhere, and the CI and release workflows that test every package and publish them.
- Always include Firebase Messaging on iOS and remove the `CEKAT_IOS_FIREBASE` dependency switch, which customers' Xcode builds could not set reliably. Firebase is a version range instead of an exact pin (Swift Package Manager 11.15.0 up to 14.0.0, CocoaPods 11.15.0 up to 13.0), and the SDK starts it only when the backend selects FCM.
- Report the SDK release version as `sdk_version` instead of a fixed `1.0.0`; `scripts/check-versions.sh` keeps every package's version in step.
- Declare analytics and developer-advertising purposes in the iOS privacy manifest. The SDK still declares no tracking and requires no App Tracking Transparency prompt.
- Add automatic native page views, custom string-property events, and navigation integrations for native, Flutter and React Native/Expo apps.
- Add token-independent activity, separate persistent analytics/attribution controls, Play Install Referrer and Apple Ads acquisition capture. Installations without a push token register through the same `/installations` endpoints with `push` omitted; a renewal with a known token registers push in the same request, and logout revokes the installation with a single request.
- Forward activity through Pushapp to Cekat Track without persisting activity in Pushapp; logout revokes and rotates the shared installation.

- Add an iOS notification service extension for single-image pushes; carousel and timer layouts are not supported.
- Attach the push image on Android when the SDK displays the notification itself (app in the foreground, or data-only delivery), matching the image Firebase shows in the background; text is posted first and failures keep it unchanged.
- Document native host extension embedding, signing, payload requirements, and image-delivery troubleshooting.
- Generate and embed the iOS image notification service extension during React Native CocoaPods setup and Expo prebuild, with host signing and EAS extension metadata.
- Preserve iOS notification opens and deep links when Firebase includes image options in the payload.
- Support direct APNs for iOS alongside Firebase delivery, including Flutter and React Native integrations.
- Automatically collect device ID, manufacturer, model and phone/tablet type for registration; `disableTrackDeviceInfo` opts out of all four.
- Use supported Android APIs for app-version fallback and TV detection.
- Keep preference versions across identity changes and recover stale-version conflicts within a single preference update.
- Add local-source Flutter and React Native/Expo adapters over the Android and iOS push clients, with typed state, enrollment, identity, preferences, permissions and notification-open APIs.
- Keep native client lifetimes independent of framework runtime attachments, and isolate asynchronous identity replies and pending notification opens by account generation.
- Reject signed-provider account identifier drift before token/request completion and block old-account reporting until explicit identification.
- Preserve the captured verified provider during expired-session revocation, while rejecting old asynchronous replies.
- Add native bootstrap configuration and Expo native-project configuration for explicit Firebase and notification lifecycle forwarding.
- Recover interrupted preference updates and offline iOS startup, and retain scoped early receipts.
- Preserve host Expo backup rules and CocoaPods dependencies across config-plugin ordering; guard framework identity and notification-open transitions.
- Add shared-source Swift package/CocoaPods consumption and reproducible Android local dependency setup. Registry publication is not part of this change.

Framework, native build and device-delivery verification are separate. See each adapter's integration guide for setup and unsupported messaging-library combinations.
