#!/usr/bin/env bash

# App Center returns a temporary read/write credential in the upload URL.
set +x
set -eu

ownerName="alt-tab-macos"
appName="alt-tab-macos"
url="https://api.appcenter.ms/v0.1/apps/$ownerName/$appName"
version="$(cat "$VERSION_FILE")"

# Upload a single .dSYM bundle to AppCenter (zip, request slot, PUT to blob, mark committed).
# Called once per dSYM produced by the Release build:
#   - AltTab.app.dSYM        host binary + everything statically linked (AppCenter, AppCenterCrashes, ShortcutRecorder)
#   - Sparkle.framework.dSYM Sparkle is the only .dynamic SPM product, so it has its own dSYM
# CrashReporter.xcframework ships without dSYMs (PLCrashReporter is binary-only); AppCenter has
# server-side symbols for it.
function upload_dsym() {
  local symbolFile="$1"
  echo "Uploading symbols for $symbolFile"
  ditto -c -k --keepParent "$symbolFile" "$symbolFile.zip"

  local response symbol_upload_id upload_url
  response="$(curl --disable --fail --silent -X POST "$url/symbol_uploads" \
    -H "X-API-Token: $APPCENTER_TOKEN" \
    -H "accept: application/json" \
    -H "Content-Type: application/json" \
    -d "{ \"symbol_type\": \"Apple\", \"version\": \"$version\" }")" || {
    echo "Could not request an upload for $symbolFile" >&2
    return 1
  }
  symbol_upload_id="$(jq -er '.symbol_upload_id' <<<"$response" 2>/dev/null)"
  upload_url="$(jq -er '.upload_url' <<<"$response" 2>/dev/null)"

  curl --disable --fail --silent --output /dev/null -X PUT "$upload_url" \
    -H "x-ms-blob-type: BlockBlob" \
    --upload-file "$symbolFile.zip" || {
    echo "Could not upload $symbolFile" >&2
    return 1
  }

  curl --disable --fail --silent --output /dev/null -X PATCH "$url/symbol_uploads/$symbol_upload_id" \
    -H "X-API-Token: $APPCENTER_TOKEN" \
    -H "accept: application/json" \
    -H "Content-Type: application/json" \
    -d '{ "status": "committed" }' || {
    echo "Could not commit the upload for $symbolFile" >&2
    return 1
  }
}

cd "$XCODE_BUILD_PATH"
upload_dsym "$APP_NAME.app.dSYM"
upload_dsym "Sparkle.framework.dSYM"
