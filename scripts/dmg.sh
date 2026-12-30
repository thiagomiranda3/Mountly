#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
app=dist/.build.noindex/Mountly.app
codesign --verify --deep --strict "$app"
version=$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")
channel=$(plutil -extract MountlyChannel raw "$app/Contents/Info.plist" 2>/dev/null || true)
if [[ -n "$channel" ]]; then version="$version-$channel"; fi
out="dist/Mountly-$version-$(uname -m).dmg"
work=$(mktemp -d dist/.build.noindex/package.XXXXXXXX)
trap 'rm -rf "$work"' EXIT
stage="$work/Files"
mkdir "$stage"
ditto "$app" "$stage/Mountly.app"
ln -s /Applications "$stage/Applications"
diskutil image create from --volumeName Mountly --format UDZO "$stage" "$work/Mountly.dmg"
hdiutil verify "$work/Mountly.dmg"
mv -f "$work/Mountly.dmg" "$out"
# The checksum must work next to the downloaded disk image.
(cd dist && shasum -a 256 "${out#dist/}") > "$out.sha256"
echo "Built $out"
