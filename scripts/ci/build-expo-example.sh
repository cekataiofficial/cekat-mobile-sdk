#!/usr/bin/env bash
# Builds examples/expo against one Expo SDK to prove the React Native adapter and the native core compile there.
# Uses placeholder configuration: the build is never installed or connected to a backend.
# Usage: scripts/ci/build-expo-example.sh <expo-sdk-major> <android|ios>
set -euo pipefail

sdk="${1:?Expo SDK major, e.g. 57}"
platform="${2:?android or ios}"
root="$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# The example's app.config.js refuses to load without these; expo install --fix reads it too.
cat > "$work/google-services.json" <<'JSON'
{
  "project_info": { "project_number": "000000000000", "project_id": "cekat-ci-placeholder" },
  "client": [{
    "client_info": {
      "mobilesdk_app_id": "1:000000000000:android:0000000000000000",
      "android_client_info": { "package_name": "ai.cekat.expoexample" }
    },
    "oauth_client": [],
    "api_key": [{ "current_key": "ci-placeholder" }],
    "services": { "appinvite_service": { "other_platform_oauth_client": [] } }
  }],
  "configuration_version": "1"
}
JSON
export CEKAT_BASE_URL=https://pushapp.invalid
export CEKAT_APP_KEY=ci-placeholder
export CEKAT_SDK_KEY=ci-placeholder
export CEKAT_APPLICATION_ID=ai.cekat.expoexample
export CEKAT_APS_ENVIRONMENT=development
export CEKAT_IOS_DELIVERY=apns
export CEKAT_ANDROID_GOOGLE_SERVICES_FILE="$work/google-services.json"

cd "$root/packages/react-native"
npm ci --no-audit --no-fund
npm run build

cd "$root/examples/expo"
npm ci --no-audit --no-fund
installed="$(node -p "require('expo/package.json').version.split('.')[0]")"
if [[ "$installed" != "$sdk" ]]; then
  # The example pins the newest supported SDK; move to the requested one first.
  npm install --no-audit --no-fund "expo@~$sdk.0.0"
fi
# Align every Expo package to the SDK's current patch releases, as customers get them, then verify.
npx expo install --fix
npx expo install --check
node -e "for (const p of ['expo', 'react-native', 'react']) console.log(p, require(p + '/package.json').version)"

npx expo prebuild --platform "$platform" --clean
case "$platform" in
  android)
    (cd android && ./gradlew :app:assembleDebug --no-daemon --stacktrace)
    ;;
  ios)
    workspace="$(ls -d ios/*.xcworkspace | head -n 1)"
    scheme="$(basename "$workspace" .xcworkspace)"
    xcodebuild -workspace "$workspace" -scheme "$scheme" -configuration Debug -sdk iphonesimulator \
      -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build -quiet
    ;;
  *)
    echo "Unknown platform: $platform" >&2
    exit 1
    ;;
esac
echo "Expo SDK $sdk $platform example build succeeded."
