# Customer Firebase onboarding

This guide covers Firebase delivery. For iOS direct APNs, Firebase is not required: configure Pushapp with the Apple APNs authentication key, key ID, team ID and bundle ID, and follow the [iOS source integration](../ios/docs/source-integration.md) guide. Android still uses Firebase.

## Firebase preparation

Use separate Firebase projects and Pushapp configuration for each environment. Register the exact Android application ID and iOS bundle ID. Add `google-services.json` or `GoogleService-Info.plist` to the host app, not the SDK repository. Enable iOS Push Notifications, upload the APNs authentication key to Firebase, and configure Firebase's APNs bridge.

Keep Firebase sender service-account credentials and APNs private keys out of mobile apps, source control, logs, and support tickets.

## Pushapp setup

Your Cekat contact can provide the full dashboard API reference. Dashboard requests use a verified `Access_token`, never the mobile SDK key.

1. Create the app with `POST /v1/dashboard/apps`, supplying its name and platform application identifiers. Retain the returned app ID and `app_key`.
2. Create a publishable SDK key with `POST /v1/dashboard/apps/{app_id}/sdk-keys`. The key is returned once; give the mobile developer the base URL, `app_key`, and SDK key.
3. Upload the Firebase service-account JSON as the `credential` object to `POST /v1/dashboard/apps/{app_id}/providers/fcm`. Do not base64-encode it or submit a GSM reference.
4. Create templates with `POST /v1/dashboard/apps/{app_id}/templates`. Agree category names, template data identifiers, optional deep links, and Android channel IDs with the mobile team. Title/body are provider presentation fields, not required custom data.
5. For sensitive notifications, upload business identity public keys and enable required identity verification after the token-enabled app release is available. Keep the signing private key on the business server; issue tokens only for the authenticated user's verified email/phone.
6. Optionally set `/v1/dashboard/apps/{app_id}/delivery-rate` to bound send throughput.

The current backend README says FCM provider validation is not implemented yet, while its business guide describes a validation endpoint. Do not treat that guide as proof of provider validation or device display. Verify support in the deployed backend before relying on it; provider upload alone is not delivery evidence.

## Mobile integration and acceptance

Initialize the SDK with publishable app configuration; it registers anonymously before login. After login, identify using asserted details or a business-signed identity token according to the app's enforcement setting. The SDK obtains installation sessions; do not supply a dashboard or host OIDC access token as a Pushapp session.

Create Android channels matching template configuration before delivery. Request notification permission from contextual host UI. Route notification callbacks using optional `deep_link` and template data; the host owns navigation and resource authorization.

Required physical-device proof: Firebase acceptance, visible foreground/background notifications as configured, iOS APNs-to-FCM mapping, tap callback, and accepted receipt/open events with business identifying metadata. Query backend delivery results through `GET /v1/dashboard/messages/{message_id}/recipients`. A queued message, provider acceptance, SDK receipt, and user open are distinct facts.

## Rotation

Ship a replacement SDK key before revoking an old one. Replace compromised Firebase sender credentials at Google and through Pushapp. Rotate identity signing keys by uploading the replacement public key, switching the business server, then revoking the predecessor. Record redacted identifiers and timestamps only.
