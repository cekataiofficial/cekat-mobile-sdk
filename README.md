# Cekat Mobile SDK

Track what users do in your app and send them push notifications through Cekat. Works on **Android**, **iOS**, **Flutter** and **React Native (Expo)**.

You can use it in two ways:

| Mode | What you get | Push setup (Firebase / APNs) |
| --- | --- | --- |
| **Event tracking only** | Events, page views, install attribution, user identity | Not needed |
| **Tracking + push notifications** | Everything above, plus push notifications | Needed |

Start with tracking only and add push later if you like: when a new app version turns push on, each device keeps the same installation and its tracking history.

## Before you start

From your Cekat dashboard, get:

- **Base URL**: the Cekat API address you were given
- **App key** and **SDK key**

Set your Android **package name** and/or iOS **bundle ID** on the app in Cekat. You can do this without any push setup, for event tracking only. The SDK checks that they match the running app, and does nothing until they do, event tracking included.

For push notifications, also upload your Firebase service account (Android, and iOS when using FCM) or your APNs key (iOS) to the Cekat dashboard.

## Configuration

Every platform takes the same settings:

| Setting | Required | Description |
| --- | --- | --- |
| `baseUrl` | Yes | Cekat API address |
| `appKey` | Yes | Your app key |
| `sdkKey` | Yes | Your SDK key |
| `pushEnabled` | No (default `true`) | Set `false` for event tracking only |
| `analyticsEnabled` | No (default `true`) | Collect events and page views |
| `attributionEnabled` | No (default `true`) | Collect install attribution |
| `automaticPageTrackingEnabled` | No (default `true`) | Record screens automatically |
| `disableTrackDeviceInfo` | No (default `false`) | Don't send device ID, manufacturer or model |

Native Android also needs `applicationId`, and native iOS needs `applicationIdentifier`: the package name / bundle ID. Flutter and React Native fill these in for you.

With push on, Android also needs a **notification icon** (and, in native Android, the **Activity to open** when a notification is tapped). Tracking-only apps don't need either.

The examples below use `https://your-cekat-api.example`, `YOUR_APP_KEY` and `YOUR_SDK_KEY`. Replace them with your own values.

---

## Android (Kotlin)

### Install

Requires Android 7.0 (API 24) or newer and Java 17. In `app/build.gradle.kts`:

```kotlin
android {
    compileOptions { isCoreLibraryDesugaringEnabled = true } // needed when minSdk is below 26
}
dependencies {
    implementation("ai.cekat:cekat-mobile:0.2.0-beta.1")
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.5")
}
```

### Event tracking only

Create **one** client for the whole app, for example in your `Application` class:

```kotlin
class MyApp : Application() {
    lateinit var cekat: CekatPushClient

    override fun onCreate() {
        super.onCreate()
        cekat = CekatPushClient(this)
        MainScope().launch {
            cekat.initialize(PushClientConfiguration(
                baseUrl = "https://your-cekat-api.example",
                appKey = "YOUR_APP_KEY",
                sdkKey = "YOUR_SDK_KEY",
                applicationId = packageName,
                pushEnabled = false,
            ))
        }
    }
}
```

Then, from any coroutine:

```kotlin
cekat.trackEvent("checkout_completed", mapOf("total" to "25.00"))
cekat.trackPage("Checkout")
cekat.identify(PushIdentity(displayName = "Jane", email = "jane@example.com")) // after login
cekat.logout()                                                                // at logout
```

Screens (Activities) are recorded automatically.

If your app has its own Firebase messaging, it keeps working: with push off, Cekat switches off its own messaging service.

### With push notifications

1. Add Firebase to your app ([Firebase guide](https://firebase.google.com/docs/android/setup)): put `google-services.json` in `app/` and apply the `com.google.gms.google-services` plugin.
2. Initialize with push on (leave out `pushEnabled`) and add the notification settings:

   ```kotlin
   cekat.initialize(PushClientConfiguration(
       baseUrl = "https://your-cekat-api.example",
       appKey = "YOUR_APP_KEY",
       sdkKey = "YOUR_SDK_KEY",
       applicationId = packageName,
       smallNotificationIcon = R.drawable.ic_notification,           // white, transparent icon
       launchActivityClassName = MainActivity::class.java.name,      // opened when a notification is tapped
   ))
   ```

3. Ask for notification permission at a sensible moment, such as from a button:

   ```kotlin
   cekat.requestNotificationPermission(activity)
   ```

4. Handle notification taps in your Activity's `onCreate` and `onNewIntent`:

   ```kotlin
   cekat.handleLaunchIntent(intent)?.let { open -> /* navigate using open.payload.deepLink */ }
   ```

The SDK receives and shows notifications for you. More: [Android guide](android/docs/source-integration.md).

---

## iOS (Swift)

### Install

Requires iOS 15 or newer. In Xcode, choose **File › Add Package Dependencies…**, enter `https://github.com/cekataiofficial/cekat-mobile-sdk.git`, and add the **CekatMobile** library. In a `Package.swift`:

```swift
.package(url: "https://github.com/cekataiofficial/cekat-mobile-sdk.git", from: "0.2.0-beta.1")
```

### Event tracking only

Create **one** client for the whole app:

```swift
import CekatMobile

let cekat = CekatPushClient()

// At app launch:
Task {
    _ = try await cekat.initialize(PushClientConfiguration(
        baseURL: URL(string: "https://your-cekat-api.example")!,
        appKey: "YOUR_APP_KEY",
        sdkKey: "YOUR_SDK_KEY",
        applicationIdentifier: Bundle.main.bundleIdentifier!,
        pushEnabled: false
    ))
}
```

Then:

```swift
try await cekat.trackEvent("checkout_completed", properties: ["total": "25.00"])
try await cekat.trackPage("Checkout")
_ = await cekat.identify(PushIdentity(displayName: "Jane", email: "jane@example.com")) // after login
_ = await cekat.logout()                                                               // at logout
```

UIKit screens are recorded automatically. For SwiftUI, see the [iOS guide](ios/docs/source-integration.md#analytics-and-attribution).

### With push notifications

1. In Xcode, under **Signing & Capabilities**, add **Push Notifications** and **Background Modes › Remote notifications**.
2. Choose how Cekat delivers to iOS (set in the Cekat dashboard):
   - **APNs (direct):** add `CekatAPNsEnvironment` to `Info.plist`. Use `sandbox` for development builds and `production` for TestFlight and App Store builds.
   - **Firebase (FCM):** add `GoogleService-Info.plist`, set `FirebaseAppDelegateProxyEnabled` to `NO` in `Info.plist`, and call `FirebaseApp.configure()` at launch.
3. Initialize with push on (leave out `pushEnabled`) and pass the notification callbacks to the SDK:

   ```swift
   import CekatMobile
   import UIKit
   import UserNotifications

   let cekat = CekatPushClient()

   @main
   class AppDelegate: UIResponder, UIApplicationDelegate, @preconcurrency UNUserNotificationCenterDelegate {
       func application(_ application: UIApplication,
                        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
           UNUserNotificationCenter.current().delegate = self
           Task {
               _ = try await cekat.initialize(PushClientConfiguration(
                   baseURL: URL(string: "https://your-cekat-api.example")!,
                   appKey: "YOUR_APP_KEY",
                   sdkKey: "YOUR_SDK_KEY",
                   applicationIdentifier: Bundle.main.bundleIdentifier!
               ))
           }
           return true
       }
       func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
           Task { await cekat.applicationDidRegisterForRemoteNotifications(deviceToken: deviceToken) }
       }
       func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
           Task { await cekat.applicationDidFailToRegisterForRemoteNotifications(error: error) }
       }
       func userNotificationCenter(_ center: UNUserNotificationCenter,
                                   willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
           await cekat.handleWillPresent(notification)
       }
       func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
           if let open = await cekat.handleNotificationResponse(response) {
               // navigate using open.payload.deepLink
           }
       }
   }
   ```

   With Firebase (FCM), also forward Firebase's token callback to `cekat.messagingDidReceiveRegistrationToken(_:)`.

4. Ask for notification permission at a sensible moment, such as from a button:

   ```swift
   _ = await cekat.requestNotificationPermission()
   ```

Optional: show images in notifications with the [notification service extension](ios/docs/source-integration.md#single-image-notification-service-extension). More: [iOS guide](ios/docs/source-integration.md).

---

## Flutter

### Install

```sh
flutter pub add cekat_mobile
```

Requires Flutter 3.44 or newer, Android API 24 or newer (set `minSdk = 24` in `android/app/build.gradle.kts`, and enable core-library desugaring as in the [Android install step](#install)), and iOS 15 or newer.

### Event tracking only

```dart
import 'package:cekat_mobile/cekat_mobile.dart';

final cekat = CekatPush.instance;

await cekat.initialize(const CekatPushConfiguration(
  baseUrl: 'https://your-cekat-api.example',
  appKey: 'YOUR_APP_KEY',
  sdkKey: 'YOUR_SDK_KEY',
  pushEnabled: false,
));

await cekat.trackEvent('checkout_completed', {'total': '25.00'});
await cekat.trackPage('Checkout');
await cekat.identify(const CekatIdentity(displayName: 'Jane', email: 'jane@example.com')); // after login
await cekat.logout();                                                                  // at logout
```

To record Flutter routes automatically, see [navigation tracking](packages/flutter/cekat_mobile/README.md#activity-attribution-and-navigation). Tracking-only apps can use other notification plugins, such as `firebase_messaging`, alongside Cekat.

### With push notifications

1. **Android:** add Firebase (`google-services.json` and the `com.google.gms.google-services` plugin), plus a white, transparent notification icon in `android/app/src/main/res/drawable/`.
2. **iOS:** follow steps 1 and 2 of [iOS › With push notifications](#with-push-notifications-1). The plugin passes the notification callbacks to the SDK for you.
3. Initialize with push on (leave out `pushEnabled`):

   ```dart
   await cekat.initialize(const CekatPushConfiguration(
     baseUrl: 'https://your-cekat-api.example',
     appKey: 'YOUR_APP_KEY',
     sdkKey: 'YOUR_SDK_KEY',
     android: CekatAndroidConfiguration(smallNotificationIcon: 'ic_notification'),
   ));
   await cekat.requestNotificationPermission(); // at a sensible moment
   cekat.notificationOpens.listen((open) { /* navigate using open.payload.deepLink */ });
   ```

With push on, don't use `firebase_messaging` in the same app. More: [Flutter guide](packages/flutter/cekat_mobile/README.md).

---

## React Native (Expo)

### Install

```sh
npx expo install @cekatai/react-native-push expo-modules-core
```

Needs a development build or EAS Build (Expo Go is not supported). After changing the plugin settings, run `npx expo prebuild`.

The plugin settings and `CekatPush.initialize` must use the **same** configuration. The simplest way is to define it once in `app.config.js` and read it back with `expo-constants`.

### Event tracking only

`app.config.js`:

```js
const cekat = {
  baseUrl: 'https://your-cekat-api.example',
  appKey: 'YOUR_APP_KEY',
  sdkKey: 'YOUR_SDK_KEY',
  pushEnabled: false,
};

module.exports = {
  expo: {
    ios: { bundleIdentifier: 'com.yourcompany.app' },
    android: { package: 'com.yourcompany.app' },
    plugins: [['@cekatai/react-native-push', { configuration: cekat }]],
    extra: { cekat },
  },
};
```

In your app:

```ts
import Constants from 'expo-constants';
import { CekatPush } from '@cekatai/react-native-push';

await CekatPush.initialize(Constants.expoConfig!.extra!.cekat);

await CekatPush.trackEvent('checkout_completed', { total: '25.00' });
await CekatPush.trackPage('Checkout');
await CekatPush.identify({ displayName: 'Jane', email: 'jane@example.com' }); // after login
await CekatPush.logout();                                                    // at logout
```

To record screens from Expo Router or React Navigation, see [activity and navigation](packages/react-native/README.md#activity-and-navigation). Tracking-only apps can use other notification libraries, such as `expo-notifications`, alongside Cekat.

### With push notifications

`app.config.js`:

```js
const cekat = {
  baseUrl: 'https://your-cekat-api.example',
  appKey: 'YOUR_APP_KEY',
  sdkKey: 'YOUR_SDK_KEY',
  android: { smallNotificationIcon: 'ic_notification' },
};

module.exports = {
  expo: {
    ios: { bundleIdentifier: 'com.yourcompany.app' },
    android: { package: 'com.yourcompany.app', googleServicesFile: './google-services.json' },
    plugins: [['@cekatai/react-native-push', {
      configuration: cekat,
      androidNotificationIcon: './assets/notification-icon.png', // white, transparent PNG
      apsEnvironment: 'development',                              // 'production' for TestFlight / App Store
    }]],
    extra: { cekat },
  },
};
```

If your iOS delivery is Firebase (FCM), also set `iosDelivery: 'fcm'` in the plugin options and `ios.googleServicesFile: './GoogleService-Info.plist'`.

In your app:

```ts
await CekatPush.initialize(Constants.expoConfig!.extra!.cekat);
await CekatPush.requestNotificationPermission(); // at a sensible moment
await CekatPush.subscribeNotificationOpens(open => { /* navigate using open.payload.deepLink */ });
```

With push on, don't use `expo-notifications` or `@react-native-firebase/messaging` in the same app. More: [React Native guide](packages/react-native/README.md).

---

## Common tasks

| Task | What to call |
| --- | --- |
| Record an event | `trackEvent(name, properties)`: properties are text values only |
| Record a screen | `trackPage(name)`: use fixed names like `Checkout`, not user data |
| Link the device to a user | `identify(...)` after login |
| Sign out | `logout()` |
| Let users turn off some notifications | `setPreferences({"promotions": false})`: use your templates' category names |
| Let users turn off all notifications | `setPreferences({"*": false})`: include the other categories too, so they apply again when `"*"` is turned back on |
| Stop tracking | `setAnalyticsEnabled(false)` / `setAttributionEnabled(false)` |
| Check status and errors | `state()` (native) / `getState()` (Flutter, React Native) |

## Troubleshooting

If nothing is recorded, check the error in `state()` / `getState()`:

| Error code | Meaning | Fix |
| --- | --- | --- |
| `application_id_not_registered` | The app in Cekat has no package name (Android) or bundle ID (iOS) | Add it on the app's Setup tab in the Cekat dashboard |
| `application_id_mismatch` | The app in Cekat has a different package name or bundle ID than the running app | Correct it in the dashboard, or check you used the right app key |

Neither needs a new app release. Android retries at its next sync, and iOS at its next `initialize`, usually the next launch.

On iOS the Swift values are `PushFailure.applicationIDNotRegistered` and `.applicationIDMismatch`; on Android they are `PushErrorCode.APPLICATION_ID_NOT_REGISTERED` and `APPLICATION_ID_MISMATCH`.

## Turning on push later

1. Upload your push credentials in the Cekat dashboard.
2. Do the "With push notifications" steps for your platform, and remove `pushEnabled: false`.
3. Release the new app version. Each device that updates enrolls for push on the same installation, keeping its tracking history. Logged-in users enroll at your next `identify` call.

Users still need to allow notifications (the permission request) before they receive any.

## More information

- [SDK reference](docs/reference.md): capabilities, privacy, security and repository layout
- Platform guides: [Android](android/docs/source-integration.md) · [iOS](ios/docs/source-integration.md) · [Flutter](packages/flutter/cekat_mobile/README.md) · [React Native](packages/react-native/README.md)
- [Firebase onboarding for customers](docs/customer-firebase-onboarding.md)
- Examples: [Flutter](packages/flutter/cekat_mobile/example/README.md) · [Expo](examples/expo/README.md)
