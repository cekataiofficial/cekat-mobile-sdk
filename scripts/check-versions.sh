#!/usr/bin/env bash
# Verifies that every package in this repository declares the same (lockstep) version.
# Usage: scripts/check-versions.sh [expected-version]
#   With an argument (e.g. 0.2.0 or v0.2.0, as from a release tag), every file must also equal it.
set -euo pipefail

root="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
cd "$root"

expected="${1:-}"
expected="${expected#v}"
failed=0
reference=""

# extract <label> <file> <sed -E expression printing only the version>
extract() {
  local label="$1" file="$2" expr="$3" value
  if [[ ! -f "$file" ]]; then
    printf 'MISSING  %-58s %s\n' "$label" "$file"
    failed=1
    return
  fi
  value="$(sed -nE "$expr" "$file" | head -n 1)"
  if [[ -z "$value" ]]; then
    printf 'NOTFOUND %-58s %s\n' "$label" "$file"
    failed=1
    return
  fi
  [[ -z "$reference" ]] && reference="${expected:-$value}"
  if [[ "$value" == "$reference" ]]; then
    printf 'ok       %-58s %s\n' "$label" "$value"
  else
    printf 'MISMATCH %-58s %s (expected %s)\n' "$label" "$value" "$reference"
    failed=1
  fi
}

extract 'Android core version'                 android/cekat-mobile/build.gradle.kts             's/^version = "([^"]+)".*/\1/p'
extract 'iOS reported sdk_version'             ios/Sources/CekatMobile/CekatSDKVersion.swift     's/.*static let current = "([^"]+)".*/\1/p'
extract 'CekatMobile.podspec'                  CekatMobile.podspec                               "s/^ *s\.version = '([^']+)'.*/\1/p"
extract 'CekatRichNotifications.podspec'       CekatRichNotifications.podspec                    "s/^ *s\.version = '([^']+)'.*/\1/p"
extract 'Flutter pubspec.yaml'                 packages/flutter/cekat_mobile/pubspec.yaml        's/^version: *([^ ]+).*/\1/p'
extract 'Flutter Android build.gradle'         packages/flutter/cekat_mobile/android/build.gradle "s/^version = '([^']+)'.*/\1/p"
extract 'Flutter iOS podspec version'          packages/flutter/cekat_mobile/ios/cekat_mobile.podspec "s/^ *s\.version = '([^']+)'.*/\1/p"
extract 'Flutter iOS podspec CekatMobile dep'  packages/flutter/cekat_mobile/ios/cekat_mobile.podspec "s/.*s\.dependency 'CekatMobile', '([^']+)'.*/\1/p"
extract 'React Native package.json'            packages/react-native/package.json                's/^  "version": "([^"]+)".*/\1/p'
extract 'React Native package-lock.json'       packages/react-native/package-lock.json           's/^  "version": "([^"]+)".*/\1/p'
extract 'React Native Android build.gradle'    packages/react-native/android/build.gradle        "s/^version = '([^']+)'.*/\1/p"
extract 'React Native iOS podspec CekatMobile dep' packages/react-native/ios/CekatPushExpo.podspec "s/.*s\.dependency 'CekatMobile', '([^']+)'.*/\1/p"
extract 'React Native package-lock.json root package' packages/react-native/package-lock.json '/^    "": \{/,/^    \}/s/^      "version": "([^"]+)".*/\1/p'
extract 'Root README Android snippet'         README.md                                         's/.*ai\.cekat:cekat-mobile:([0-9A-Za-z.+-]+).*/\1/p'
extract 'Root README iOS SPM snippet'          README.md                                         's/.*cekat-mobile-sdk\.git", from: "([^"]+)".*/\1/p'
extract 'Android README install snippet'       android/README.md                                 's/.*ai\.cekat:cekat-mobile:([0-9A-Za-z.+-]+).*/\1/p'
extract 'Android integration install snippet'  android/docs/source-integration.md                's/.*ai\.cekat:cekat-mobile:([0-9A-Za-z.+-]+).*/\1/p'
extract 'iOS README SPM snippet'               ios/README.md                                     's/.*cekat-mobile-sdk\.git", from: "([^"]+)".*/\1/p'
extract 'iOS integration SPM snippet'          ios/docs/source-integration.md                    's/.*cekat-mobile-sdk\.git", from: "([^"]+)".*/\1/p'
extract 'iOS extension SPM example'            ios/docs/source-integration.md                    "s/.*app's SDK \\(for example \`([^\`]+)\`.*/\\1/p"
extract 'iOS extension CocoaPods tag'          ios/docs/source-integration.md                    "s/.*CekatRichNotifications', :git => '[^']+', :tag => 'v([^']+)'.*/\\1/p"

# A tagged release must also have its changelog section (bump-version.sh writes it).
if [[ -n "$expected" ]]; then
  for changelog in CHANGELOG.md packages/flutter/cekat_mobile/CHANGELOG.md packages/react-native/CHANGELOG.md; do
    if grep -qE "^## ${expected//./\\.}( |$)" "$changelog"; then
      printf 'ok       %-58s %s\n' "changelog section in $changelog" "$expected"
    else
      printf 'MISSING  %-58s %s\n' "changelog section in $changelog" "## $expected"
      failed=1
    fi
  done
fi

if [[ "$failed" -ne 0 ]]; then
  printf '\nVersion check failed: every file above must declare %s.\n' "$reference" >&2
  exit 1
fi
printf '\nAll packages declare version %s.\n' "$reference"
