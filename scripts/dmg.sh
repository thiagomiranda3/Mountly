#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
app=dist/Mountly.app
codesign --verify --deep --strict "$app"
version=$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")
out="dist/Mountly-$version-$(uname -m).dmg"
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
ditto "$app" "$stage/Mountly.app"
ln -s /Applications "$stage/Applications"
hdiutil create -ov -volname Mountly -srcfolder "$stage" -format UDZO "$out"
hdiutil verify "$out"
shasum -a 256 "$out" > "$out.sha256"
echo "Built $out"
