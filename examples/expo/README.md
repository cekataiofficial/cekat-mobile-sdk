# Cekat Expo push example

Expo SDK 58 / React Native 0.88 custom development build, not Expo Go. CI also builds it against Expo SDK 57 with `scripts/ci/build-expo-example.sh`. Uses the local adapter and canonical native core; no fake backend or fake push token. Set actual business Pushapp, Android Firebase, and backend APNs configuration before any Expo command; `app.config.js` fails clearly if required settings are missing. The default iOS build uses APNs and needs no GoogleService-Info.plist; the Firebase Messaging pods are always installed but stay idle.

```sh
export CEKAT_BASE_URL=https://your-business-pushapp.example.com
export CEKAT_APP_KEY=your-app-key
export CEKAT_SDK_KEY=your-publishable-sdk-key
export CEKAT_APPLICATION_ID=your.business.app
export CEKAT_ANDROID_GOOGLE_SERVICES_FILE=/absolute/path/to/google-services.json
export CEKAT_IOS_DELIVERY=apns # backend ios_delivery must also be apns
# Optional: authenticated HOST endpoint returning {identityToken: businessSignedJwt}
export CEKAT_IDENTITY_TOKEN_URL=https://your-host.example.com/mobile/push-identity-token
export CEKAT_APS_ENVIRONMENT=development # must match your signed entitlement; production for production signing
cd ../../packages/react-native
npm install
npm run build
cd ../../examples/expo
npm install
npx expo prebuild
npx expo run:android
# or npx expo run:ios
```

Android Firebase configuration must match `CEKAT_APPLICATION_ID` (default `ai.cekat.expoexample`). For iOS FCM instead set `CEKAT_IOS_DELIVERY=fcm`, set `CEKAT_IOS_GOOGLE_SERVICES_FILE` to the matching real plist, and configure backend `ios_delivery` as `fcm` (the backend's default when absent). Re-prebuild and reinstall pods after changing provider build support. For direct APNs, `CEKAT_APS_ENVIRONMENT` must match the actual signed `aps-environment`: development maps to sandbox, production to production. The SDK cannot read this entitlement on iOS and fails closed if its explicit environment is missing or invalid; verify your signing profile. Android API24+, JVM17, iOS16.4+. Real device and valid provider credentials are needed to prove push delivery. The icon is a real white Android vector drawable, not a placeholder resource integer. The SDK's startup configuration is generated from the same config read by the UI.

The UI subscribes opens and state, initializes, requests permission from explicit UI, refreshes/reads state, logs in asserted or using an immutable account-bound verified token provider, logs out, unregisters, replaces preferences and reports allowlisted host action metadata. Opens display raw data/deep link without navigation. Operational failures appear in full state; request/config failures show the error. Verified login asks for a real stable host account/session; signing keys never belong in this app. The host endpoint validates host auth and issues business-signed JWTs; no backend is added by this example.

The activity section sends a named page and a custom string-property event, and independently enables or disables analytics and install attribution. Both default to enabled; configure either option in `app.config.js` before prebuild to disable it from native startup. This example has a single screen and does not install a router; see the package guide for React Navigation and Expo Router root tracking.

For **debug-only** HTTP loopback (`localhost`/`127.0.0.1`), the example adds a network-security config only under Android `src/debug`, allowing cleartext solely to these two loopback hosts; nonloopback and production cleartext is not enabled. For emulator access to a host loopback server, use `adb reverse tcp:PORT tcp:PORT`. iOS uses local networking ATS permission only for loopback. A real HTTPS endpoint is required for release builds.

EAS profiles are provided. Run EAS from a workspace upload containing **this example, packages/react-native, android and ios canonical sources and root CekatMobile.podspec**. Set the above environment values in your build environment and make required Firebase files available securely. An outside-core path excluded from the upload cannot work remotely. No application signing/project ID or customer credentials are committed. See the [adapter package README](../../packages/react-native/README.md) for plugin merging, release gates and manual bare RN/Expo module integration.
