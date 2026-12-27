#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
swift build
mkdir -p .build/Preview.app/Contents/MacOS .build/views
cp dist/Mountly.app/Contents/Info.plist .build/Preview.app/Contents/
cp .build/debug/Mountly .build/Preview.app/Contents/MacOS/
codesign --force --sign - .build/Preview.app
MOUNTLY_RENDER="$PWD/.build/views" .build/Preview.app/Contents/MacOS/Mountly --smoke-test
