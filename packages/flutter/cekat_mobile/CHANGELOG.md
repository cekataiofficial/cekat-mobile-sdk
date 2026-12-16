## 0.2.0 (2026-12-16)

- First stable release, unchanged from 0.2.0-beta.1 apart from the README, which now says where the iOS `CekatRichNotifications` extension library comes from.

## 0.2.0-beta.1 (2026-12-10)

- Add `pushEnabled` to `CekatPushConfiguration` (default `true`). Set it to `false` for event tracking only; `android` notification settings, Firebase and APNs setup are then not needed, `provider` reports `unavailable` on both platforms, and `firebase_messaging` can be used alongside.
- **Breaking:** The Android plugin package moves from `dev.cekat.flutter` to `ai.cekat.flutter`.
- Publish to pub.dev. The plugin no longer needs an SDK checkout or Podfile change: Android resolves `ai.cekat:cekat-mobile` from Maven Central, and iOS builds the bundled core sources under both Swift Package Manager and CocoaPods.
- Add typed custom events, page views, analytics and attribution controls, and one-time shared Navigator tracking with native fallback suppression.
- Document iOS attribution consent setup.
- Add `disableTrackDeviceInfo` to initialization configuration to omit device details from push registrations.
- Support backend-selected direct APNs on iOS without a Firebase project; the native SDK always includes Firebase Messaging and starts it only for FCM. Configure the APNs environment to match the signed entitlement, and deploy compatible clients before switching backend delivery providers.

## 0.1.0

- Local-source Flutter plugin with generated Pigeon channels over the shared canonical Android/iOS push facade.
- Typed configuration, identity, state/error/platform fields, permission and notification-open streams; preferences and action reporting.
- Verified identity callback registration before native identify, awaited invalidation, stale-account reply protection, single event connection and detach/reconnect support.
- Android Activity/intent and iOS APNs/lifecycle forwarding; CocoaPods and Swift Package Manager local core consumption.
- Runnable real-host example and explicit Firebase/backend configuration requirements. Registry publication and physical-device delivery acceptance remain release gates.
