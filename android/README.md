# Cekat Mobile Android SDK

`cekat-mobile` implements the current Pushapp SDK API: config discovery, anonymous installation, Keystore-encrypted installation secret, in-memory 15-minute sessions, asserted/business-signed identification, device refresh, preferences, receipt/open/action events, logout rotation and explicit unregister. Hosts configure template notification channels and own navigation. Firebase presentation and transport IDs remain separate from arbitrary flat template data.

- Minimum Android API: 24; compile/target SDK: 35.
- Published to Maven Central as `ai.cekat:cekat-mobile:0.1.0`; the Flutter and React Native adapters depend on the same artifact. AndroidX and core-library desugaring are required in API-24/25 consuming apps.
- Build: JDK 17, checksum-pinned Gradle 8.10.2 wrapper. `./gradlew :cekat-mobile:publishToMavenLocal` builds the AAR, POM, sources and javadoc jars without signing.
- Data contract: `contracts/notification-payload.schema.json`.
- `NotificationPayload`: arbitrary category, optional uninterpreted deep link, complete string data map. No schema-version/pointer/expiry or fixed category enum.
- Host authentication is not sent as a bearer. `identify(PushIdentity)` or `identify(IdentityTokenProvider)` binds the SDK-owned installation session.
- Verify the consumer regressions with `./gradlew :cekat-mobile:testDebugUnitTest :cekat-mobile:assembleDebug`; exercise real HTTP separately against Pushapp before release.
- Flutter and React Native/Expo share `CekatPushAdapter`: process-owned native client, one main-thread event consumer, FIFO32 generation-isolated startup/open buffering, sanitized state mapping and awaited single-use verified-token replies. Engine detach never closes push; no second messaging service or runtime auth/network persistence is introduced.

See [source integration](docs/source-integration.md) for setup, migration APIs, storage/identity-provider duties, event metadata selection and verification. Physical delivery still needs the business's Firebase configuration, deployed Pushapp and real devices; unit/build/loopback HTTP evidence is not device-delivery evidence.
