#!/usr/bin/env bash
# Writes one release version into every package manifest, version constant and install snippet, and
# turns each changelog's "## Unreleased" heading into "## <version> (<date>)".
# Usage: scripts/release/bump-version.sh 0.2.0     (prereleases: 0.2.0-beta.1)
set -euo pipefail

root="$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)"
cd "$root"

new="${1:?release version, e.g. 0.2.0}"
new="${new#v}"
if [[ ! "$new" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z]+(\.[0-9A-Za-z]+)*)?$ ]]; then
  echo "Not a release version: $new (expected X.Y.Z or X.Y.Z-label.N)" >&2
  exit 1
fi
if ! scripts/check-versions.sh >/dev/null; then
  echo "The packages do not declare one version yet; fix what scripts/check-versions.sh reports first." >&2
  exit 1
fi
export NEW_VERSION="$new"

# Manifests and version constants.
perl -pi -e 's/^version = "[^"]+"/version = "$ENV{NEW_VERSION}"/' android/cekat-mobile/build.gradle.kts
perl -pi -e 's/(static let current = ")[^"]+"/${1}$ENV{NEW_VERSION}"/' ios/Sources/CekatMobile/CekatSDKVersion.swift
perl -pi -e "s/^(\\s*s\\.version = ')[^']+'/\${1}\$ENV{NEW_VERSION}'/" \
  CekatMobile.podspec CekatRichNotifications.podspec packages/flutter/cekat_mobile/ios/cekat_mobile.podspec
perl -pi -e "s/(s\\.dependency 'CekatMobile', ')[^']+'/\${1}\$ENV{NEW_VERSION}'/" \
  packages/flutter/cekat_mobile/ios/cekat_mobile.podspec packages/react-native/ios/CekatPushExpo.podspec
perl -pi -e 's/^version: \S+/version: $ENV{NEW_VERSION}/' packages/flutter/cekat_mobile/pubspec.yaml
perl -pi -e "s/^version = '[^']+'/version = '\$ENV{NEW_VERSION}'/" \
  packages/flutter/cekat_mobile/android/build.gradle packages/react-native/android/build.gradle
perl -pi -e 's/^(  "version": ")[^"]+"/${1}$ENV{NEW_VERSION}"/' packages/react-native/package.json
python3 - packages/react-native/package-lock.json <<'PY'
import json, os, sys
path = sys.argv[1]
with open(path) as f:
    lock = json.load(f)
lock["version"] = lock["packages"][""]["version"] = os.environ["NEW_VERSION"]
with open(path, "w") as f:
    f.write(json.dumps(lock, indent=2, ensure_ascii=False) + "\n")
PY

# Install snippets in the native docs.
perl -pi -e 's/(ai\.cekat:cekat-mobile:)[0-9A-Za-z.+-]+/${1}$ENV{NEW_VERSION}/g' README.md android/README.md android/docs/source-integration.md
perl -pi -e 's/(cekat-mobile-sdk\.git", from: ")[^"]+"/${1}$ENV{NEW_VERSION}"/g' README.md ios/README.md ios/docs/source-integration.md
# Rich-notification extension examples in the iOS guide (exact SPM version and CocoaPods tag).
perl -pi -e "s/(app's SDK \\(for example \`)[^\`]+\`/\${1}\$ENV{NEW_VERSION}\`/g; s/(CekatRichNotifications', :git => '[^']+', :tag => 'v)[^']+'/\${1}\$ENV{NEW_VERSION}'/g" ios/docs/source-integration.md

# Changelogs. An adapter without unreleased changes still gets an entry, since every package ships each version.
heading="## $new ($(date -u +%Y-%m-%d))"
if ! grep -q '^## Unreleased$' CHANGELOG.md; then
  echo "CHANGELOG.md has no '## Unreleased' section to release." >&2
  exit 1
fi
for changelog in CHANGELOG.md packages/flutter/cekat_mobile/CHANGELOG.md packages/react-native/CHANGELOG.md; do
  if grep -q '^## Unreleased$' "$changelog"; then
    HEADING="$heading" perl -0pi -e 's/^## Unreleased$/$ENV{HEADING}/m' "$changelog"
  else
    HEADING="$heading" perl -0pi -e 's/^(## )/$ENV{HEADING}\n\n- Released with Cekat Mobile SDK $ENV{NEW_VERSION}; no changes in this package.\n\n$1/m' "$changelog"
  fi
done

scripts/check-versions.sh "$new"
