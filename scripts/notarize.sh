#!/bin/bash
# Invoke only with a Developer ID build and an authorized notarytool profile.
set -euo pipefail
cd "$(dirname "$0")/.."
: "${NOTARY_PROFILE:?Set NOTARY_PROFILE to your local notarytool Keychain profile}"
codesign --verify --deep --strict dist/Mountly.app
codesign -dvv dist/Mountly.app 2>&1 | grep 'Authority=Developer ID Application:'
ditto -c -k --keepParent dist/Mountly.app dist/submission.zip
xcrun notarytool submit dist/submission.zip --keychain-profile "$NOTARY_PROFILE" --wait
xcrun stapler staple dist/Mountly.app
xcrun stapler validate dist/Mountly.app
spctl --assess --type execute --verbose dist/Mountly.app
ditto -c -k --keepParent dist/Mountly.app dist/Mountly.zip
