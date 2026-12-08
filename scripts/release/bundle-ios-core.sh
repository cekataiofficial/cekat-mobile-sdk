#!/usr/bin/env bash
# Copies the iOS core into a framework adapter so its published package builds without this repository.
#   flutter       -> packages/flutter/cekat_mobile/ios/cekat_mobile/Sources/CekatMobile
#                    (a target of the plugin's Package.swift; compiled into its pod under CocoaPods)
#   react-native  -> packages/react-native/ios-core
#                    (local CekatMobile and CekatRichNotifications pods plus the extension installer)
# Both destinations are git-ignored. Run it before publishing or packing; --clean removes the copy.
# Usage: scripts/release/bundle-ios-core.sh <flutter|react-native> [--clean]
set -euo pipefail

root="$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)"
target="${1:?flutter or react-native}"
mode="${2:-}"

case "$target" in
  flutter) dest="$root/packages/flutter/cekat_mobile/ios/cekat_mobile/Sources/CekatMobile" ;;
  react-native) dest="$root/packages/react-native/ios-core" ;;
  *) echo "Unknown target: $target" >&2; exit 1 ;;
esac

rm -rf "$dest"
[[ "$mode" == "--clean" ]] && exit 0

case "$target" in
  flutter)
    mkdir -p "$(dirname "$dest")"
    cp -R "$root/ios/Sources/CekatMobile" "$dest"
    ;;
  react-native)
    mkdir -p "$dest/ios/Sources" "$dest/scripts"
    cp "$root/LICENSE" "$root/CekatMobile.podspec" "$root/CekatRichNotifications.podspec" "$dest/"
    cp -R "$root/ios/Sources/CekatMobile" "$root/ios/Sources/CekatRichNotifications" "$dest/ios/Sources/"
    cp "$root/scripts/cekat_rich_notifications.rb" "$dest/scripts/"
    ;;
esac
echo "Bundled the iOS core into ${dest#"$root/"}"
