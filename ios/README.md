# Cekat Mobile iOS SDK

`CekatMobile` implements the current Pushapp SDK API: anonymous registration on initialize/provider token availability, asserted or business-JWT identify, secure installation-secret persistence, in-memory 15-minute sessions and renewal, device refresh, preferences, logout rotation plus anonymous registration, unregister, and receipt/open/action reporting. The opt-in shared `CekatPushAdapter` composes retained notification delegates for Flutter and Expo (plus Messaging for FCM); direct native clients retain explicit host forwarding. Neither performs navigation.

- iOS 15+, Swift 6; source target `CekatMobile`.
- Distributed through Swift Package Manager from this repository's tags: `.package(url: "https://github.com/cekataiofficial/cekat-mobile-sdk.git", from: "0.1.0")`. CocoaPods trunk is read-only, so `CekatMobile.podspec` serves only local `:path` pods; the Flutter and React Native packages bundle these sources. Firebase Messaging is always included (Swift Package Manager accepts FirebaseCore/FirebaseMessaging 11.15.0 up to (not including) 14.0.0, and CocoaPods 11.15.0 up to (not including) 13.0, because Firebase stopped publishing to CocoaPods after 12.x). The SDK starts Firebase only when the backend selects FCM.
- Configure `baseURL`, `appKey`, `sdkKey` and the runtime application identifier (not a Pushapp UUID/login access token).
- Backend `ios_delivery` selects `apns` or `fcm` (missing defaults to `fcm`). Direct APNs requires backend APNs credentials and a host `CekatAPNsEnvironment` Info.plist value matching the signed entitlement: `sandbox` for `development`, `production` for `production`. The SDK does not validate that match. FCM needs Firebase host/APNs configuration.
- `NotificationPayload` preserves arbitrary template categories, optional raw deep links and all business string data; APNs/Firebase presentation/transport fields are separate. No mandatory pointer/version/expiry envelope.
- The optional `CekatRichNotifications` service extension attaches one image to eligible remote alerts; carousel and timer layouts are not supported.
- Choose event metadata explicitly through `CekatPushClient(eventMetadata:)`; at most 16 agreed fields. Provider identities are local dedupe keys, never Pushapp IDs.
- Keychain stores the UUID/secret and local account preference counter. Sessions and provider tokens remain in memory; the host securely caches verified identity tokens.
- Foundation consumer regressions run on macOS 12+ with `swift test` from the repository root. Real APNs or FCM proof still requires Xcode, the corresponding backend/provider credentials, signing and a physical device.

The flat notification schema is in `contracts/notification-payload.schema.json`. See [source integration](docs/source-integration.md) for lifecycle forwarding, identity/token-provider responsibilities and exact API behavior.
