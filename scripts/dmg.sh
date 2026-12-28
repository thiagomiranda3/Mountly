#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
app=dist/.build.noindex/Mountly.app
codesign --verify --deep --strict "$app"
version=$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")
channel=$(plutil -extract MountlyChannel raw "$app/Contents/Info.plist" 2>/dev/null || true)
if [[ -n "$channel" ]]; then version="$version-$channel"; fi
out="dist/Mountly-$version-$(uname -m).dmg"
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
ditto "$app" "$stage/Mountly.app"
ln -s /Applications "$stage/Applications"
hdiutil create -ov -volname Mountly -srcfolder "$stage" -format UDZO "$out"
hdiutil verify "$out"
shasum -a 256 "$out" > "$out.sha256"
echo "Built $out"
