#!/bin/sh
set -eu

# A host may instead add GoogleService-Info.plist to Runner's resources in Xcode.
# This environment path keeps business configuration outside the example checkout.
if [ -n "${CEKAT_IOS_GOOGLE_SERVICES_FILE:-}" ]; then
  if [ ! -f "$CEKAT_IOS_GOOGLE_SERVICES_FILE" ]; then
    echo 'error: CEKAT_IOS_GOOGLE_SERVICES_FILE does not identify a Firebase plist.' >&2
    exit 1
  fi
  mkdir -p "$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH"
  cp "$CEKAT_IOS_GOOGLE_SERVICES_FILE" "$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/GoogleService-Info.plist"
fi
