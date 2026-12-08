#!/usr/bin/env bash
# Builds the iOS SDK for the simulator against one end of its Firebase range, the way an app resolves it.
#   floor   -> Firebase exactly 11.15.0, the lowest version Package.swift allows
#   newest  -> the newest Firebase the range allows
# Also builds CekatRichNotifications with app-extension-safe APIs only, as a service extension requires.
# Usage: scripts/ci/build-ios.sh <floor|newest>
set -euo pipefail

root="$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)"
case "${1:?floor or newest}" in
  floor) firebase='exact: "11.15.0"' ;;
  newest) firebase='"11.15.0"..<"14.0.0"' ;;
  *) echo "Unknown Firebase bound: $1" >&2; exit 1 ;;
esac

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
work="$tmp/FirebaseRangeCheck"
mkdir -p "$work/Sources/FirebaseRangeCheck"
cat > "$work/Package.swift" <<SWIFT
// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "FirebaseRangeCheck",
    platforms: [.iOS(.v15)],
    products: [.library(name: "FirebaseRangeCheck", targets: ["FirebaseRangeCheck"])],
    dependencies: [
        .package(name: "CekatMobile", path: "$root"),
        .package(url: "https://github.com/firebase/firebase-ios-sdk.git", $firebase),
    ],
    targets: [.target(name: "FirebaseRangeCheck", dependencies: [
        .product(name: "CekatMobile", package: "CekatMobile"),
        .product(name: "FirebaseMessaging", package: "firebase-ios-sdk"),
    ])]
)
SWIFT
printf 'import CekatMobile\nimport FirebaseMessaging\n' > "$work/Sources/FirebaseRangeCheck/Check.swift"

cd "$work"
xcodebuild -scheme FirebaseRangeCheck -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath "$work/DerivedData" CODE_SIGNING_ALLOWED=NO build -quiet
resolved="$(find "$work" -name Package.resolved -not -path '*/DerivedData/*' | head -n 1)"
[[ -n "$resolved" ]] || resolved="$(find "$work/DerivedData" -name Package.resolved | head -n 1)"
python3 - "$resolved" <<'PY'
import json, sys
pins = json.load(open(sys.argv[1]))["pins"]
print("Built against firebase-ios-sdk", next(p["state"]["version"] for p in pins if p["identity"] == "firebase-ios-sdk"))
PY

cd "$root"
xcodebuild -scheme CekatRichNotifications -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath "$work/DerivedData-extension" APPLICATION_EXTENSION_API_ONLY=YES CODE_SIGNING_ALLOWED=NO build -quiet
echo "CekatRichNotifications builds with app-extension-safe APIs only."
