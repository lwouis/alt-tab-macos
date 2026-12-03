#!/usr/bin/env bash

set +x
set -euo pipefail

certificateDir=$(mktemp -d)
certificateFile="$certificateDir/codesign"
trap 'rm -f "$certificateFile.p12"; rmdir "$certificateDir"' EXIT

# Recreate the certificate from the secure environment variable
printf '%s' "$APPLE_P12_CERTIFICATE" | base64 --decode > "$certificateFile.p12"

scripts/codesign/import_certificate_into_new_keychain.sh "$certificateFile" ""
