#!/usr/bin/env bash
# Builds the Flutter plugin's example app to prove the plugin compiles in a host.
#   android        -> debug APK, with the Android core included from this checkout
#   ios-cocoapods  -> simulator app through CocoaPods, with the iOS core bundled as pub.dev ships it
#   ios-swiftpm    -> the same through Swift Package Manager (Flutter's default since 3.44)
# Uses placeholder Firebase configuration when none is present; the build is never installed.
# Usage: scripts/ci/build-flutter-example.sh <android|ios-cocoapods|ios-swiftpm>
set -euo pipefail

root="$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)"
mode="${1:?android, ios-cocoapods or ios-swiftpm}"
example="$root/packages/flutter/cekat_mobile/example"
cleanup=()
trap 'for step in "${cleanup[@]-}"; do [[ -n "$step" ]] && eval "$step"; done' EXIT

cd "$example"
case "$mode" in
  android)
    services="$example/android/app/google-services.json"
    if [[ ! -f "$services" ]]; then
      cat > "$services" <<'JSON'
{
  "project_info": { "project_number": "000000000000", "project_id": "cekat-ci-placeholder" },
  "client": [{
    "client_info": {
      "mobilesdk_app_id": "1:000000000000:android:0000000000000000",
      "android_client_info": { "package_name": "ai.cekat.cekat_push_example" }
    },
    "oauth_client": [],
    "api_key": [{ "current_key": "ci-placeholder" }],
    "services": { "appinvite_service": { "other_platform_oauth_client": [] } }
  }],
  "configuration_version": "1"
}
JSON
      cleanup+=("rm -f '$services'")
    fi
    flutter pub get
    flutter build apk --debug
    ;;
  ios-cocoapods|ios-swiftpm)
    "$root/scripts/release/bundle-ios-core.sh" flutter
    cleanup+=("'$root/scripts/release/bundle-ios-core.sh' flutter --clean")
    if [[ "$mode" == ios-swiftpm ]]; then
      # The example opts out of SwiftPM so local development can use the checkout's CocoaPods core.
      cp pubspec.yaml "$example/.pubspec.yaml.ci"
      cleanup+=("mv '$example/.pubspec.yaml.ci' '$example/pubspec.yaml'")
      # Flutter adds its SwiftPM integration to the Xcode project; undo that too.
      cleanup+=("git -C '$example' checkout -- ios/Runner.xcodeproj/project.pbxproj")
      cleanup+=("rm -rf '$example/ios/Runner.xcodeproj/project.xcworkspace/xcshareddata/swiftpm' '$example/ios/Runner.xcworkspace/xcshareddata/swiftpm'")
      perl -pi -e 's/enable-swift-package-manager: false/enable-swift-package-manager: true/' pubspec.yaml
    fi
    flutter pub get
    flutter build ios --simulator --debug --no-codesign
    ;;
  *)
    echo "Unknown mode: $mode" >&2
    exit 1
    ;;
esac
echo "Flutter example $mode build succeeded."
