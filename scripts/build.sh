#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export HOMEBREW_PREFIX="${HOMEBREW_PREFIX:-$(brew --prefix)}"
test -x "$HOMEBREW_PREFIX/opt/curl/bin/curl" || { echo "Run brew install curl"; exit 1; }
swift build -c release
BIN="$(swift build -c release --show-bin-path)"
xcrun swift scripts/icon.swift .build/Mountly.iconset
iconutil -c icns .build/Mountly.iconset -o .build/Mountly.icns
python3 scripts/package.py "$BIN"
codesign --verify --deep --strict dist/.build.noindex/Mountly.app
python3 scripts/verify_indicators.py dist/.build.noindex/Mountly.app
plutil -lint dist/.build.noindex/Mountly.app/Contents/Info.plist dist/.build.noindex/Mountly.app/Contents/Resources/*.lproj/*.strings
ditto -c -k --keepParent dist/.build.noindex/Mountly.app dist/Mountly.zip
echo "Built dist/.build.noindex/Mountly.app and dist/Mountly.zip"
