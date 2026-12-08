#!/usr/bin/env bash
# Checks that the Android and iOS notification-data schemas match.
# In a checkout that has the internal backend snapshot (docs/openapi and docs/internal, both git-ignored)
# and a sibling push-app checkout, it also checks that the snapshot matches push-app.
set -euo pipefail

root="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"

cmp "$root/android/contracts/notification-payload.schema.json" "$root/ios/contracts/notification-payload.schema.json"
printf '%s\n' 'Android/iOS template data schemas match.'

source_root="${PUSH_APP_CONTRACT_ROOT:-$root/../push-app}"
snapshot="$root/docs/openapi/push-app.openapi.yaml"
if [[ -f "$snapshot" && -d "$source_root" ]]; then
  cmp "$source_root/docs/openapi.yaml" "$snapshot"
  for fixture in "$source_root"/internal/httpapi/testdata/sdk/*.json; do
    cmp "$fixture" "$root/docs/internal/httpapi/testdata/sdk/$(basename "$fixture")"
  done
  printf '%s\n' 'Internal API snapshot and tested examples match push-app.'
fi
