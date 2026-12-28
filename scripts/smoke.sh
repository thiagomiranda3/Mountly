#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
swift build
mkdir -p .build/Preview.app/Contents/MacOS .build/views
cp dist/.build.noindex/Mountly.app/Contents/Info.plist .build/Preview.app/Contents/
cp .build/debug/Mountly .build/Preview.app/Contents/MacOS/
mkdir -p .build/Preview.app/Contents/Resources
cp -R Resources/*.lproj .build/Preview.app/Contents/Resources/
codesign --force --sign - .build/Preview.app
lang="${1:-pt-BR}"
mkdir -p ".build/views/$lang"
set -- -AppleLanguages "($lang)"
if [[ "${MOUNTLY_LIMIT_TEST:-0}" == "1" ]]; then set -- "$@" -AppleShowScrollBars Always; fi
MOUNTLY_RENDER="$PWD/.build/views/$lang" .build/Preview.app/Contents/MacOS/Mountly --smoke-test "$@"
