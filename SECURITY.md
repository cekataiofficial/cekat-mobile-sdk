# Security Policy

## Reporting a vulnerability

Please do not report security vulnerabilities through public GitHub issues, pull requests or discussions.

Email **support@cekat.ai** with the subject line `Security: cekat-mobile-sdk` and include:

- the affected package (Android core, iOS core, Flutter, React Native / Expo) and version;
- a description of the issue and its impact;
- steps or a minimal project to reproduce it;
- any suggested fix, if you have one.

Do not include real installation secrets, installation sessions, identity tokens, FCM or APNs tokens, or other credentials in your report. Use redacted or test values.

We will acknowledge your report, investigate, and keep you informed until it is resolved. Please give us a reasonable chance to release a fix before disclosing the issue publicly.

## Supported versions

Security fixes are released for the latest published version of each package:

| Package | Registry |
| --- | --- |
| `ai.cekat:cekat-mobile` | Maven Central |
| `CekatMobile` / `CekatRichNotifications` | Swift Package Manager (tags of this repository) |
| `cekat_mobile` | pub.dev |
| `@cekatai/react-native-push` | npm |

## Scope

This policy covers the SDK code in this repository. If you find a vulnerability in the Cekat backend or another Cekat service, report it to the same address.
