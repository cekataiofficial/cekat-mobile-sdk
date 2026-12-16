# Changelog

## 0.2.0 (2026-12-16)

- First stable release, unchanged from 0.2.0-beta.1 apart from the README, which now says where the iOS `CekatRichNotifications` extension library comes from.

## 0.2.0-beta.1 (2026-12-10)

- Add `pushEnabled` to the configuration (default `true`). With `pushEnabled: false` the config plugin needs no Firebase files, `apsEnvironment` or Android notification icon, adds no push entitlement, background mode or notification service extension, removes Cekat's Android messaging service, and allows other messaging libraries such as `expo-notifications`. `provider` reports `unavailable` on both platforms.
- **Breaking:** The package is now `@cekatai/react-native-push` on npm. Replace `@cekat/react-native-push` in `package.json`, imports and the `app.config` plugin entry.
- The package no longer needs an SDK checkout: iOS builds from the core sources bundled in `ios-core/`, and Android resolves `ai.cekat:cekat-mobile` from Maven Central. `corePath` stays available to build from a checkout.
- Support Expo SDK 57 and 58 (React Native 0.86 and 0.88); CI builds the example app against both. `expo-build-properties` is no longer a dependency.
- Add native-backed activity and independent analytics/attribution controls, bootstrap privacy settings, React Navigation ref tracking and optional Expo Router root tracking.
- Automatically configure and embed the shared iOS image notification extension during Expo prebuild; offer CocoaPods setup for bare React Native.
- Support direct APNs on iOS in Expo and bare React Native without a Firebase project, with explicit delivery and signing-environment setup; retain iOS FCM and Android Firebase requirements. The Firebase Messaging pods are always installed; for APNs the Expo plugin keeps them idle through Info.plist and removes the Podfile delivery block written by earlier versions.
- Add `disableTrackDeviceInfo` to runtime and Expo bootstrap configuration to omit device details from push registrations.

## 0.1.0

- Add private source-local Expo58/RN0.88 typed CekatPush adapter with the complete native push command/state/open surface.
- Route one sink with detach-without-close, verified async token request/invalidation acknowledgment, stale callback cancellation and bounded generation-scoped cold opens.
- Add stable Kotlin/Swift Expo modules and JS-independent application/notification lifecycle integration over the shared native facade.
- Add static local-core config plugin, standard business Firebase inputs, entitlement/swizzling settings, valid notification resource, nondestructive backup/dependency merges and single messaging-owner rejection.
- Add full real-config Expo example, manual bare Expo-module installation guidance and behavior regression tests. Package/native dependencies are not registry-published; physical push proof requires customer infrastructure/devices.
