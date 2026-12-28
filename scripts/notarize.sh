#!/bin/bash
# Invoke only with a Developer ID build and an authorized notarytool profile.
set -euo pipefail
cd "$(dirname "$0")/.."
: "${NOTARY_PROFILE:?Set NOTARY_PROFILE to your local notarytool Keychain profile}"
codesign --verify --deep --strict dist/.build.noindex/Mountly.app
codesign -dvv dist/.build.noindex/Mountly.app 2>&1 | grep 'Authority=Developer ID Application:'
ditto -c -k --keepParent dist/.build.noindex/Mountly.app dist/submission.zip
xcrun notarytool submit dist/submission.zip --keychain-profile "$NOTARY_PROFILE" --wait
xcrun stapler staple dist/.build.noindex/Mountly.app
xcrun stapler validate dist/.build.noindex/Mountly.app
spctl --assess --type execute --verbose dist/.build.noindex/Mountly.app
ditto -c -k --keepParent dist/.build.noindex/Mountly.app dist/Mountly.zip
