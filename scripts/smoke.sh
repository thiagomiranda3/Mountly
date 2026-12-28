#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
swift build
. scripts/test-bundle.sh
mountly_test_bundle Preview .build/debug/Mountly
lang="${1:-pt-BR}"
mkdir -p ".build/views/$lang"
set -- -AppleLanguages "($lang)"
if [[ "${MOUNTLY_LIMIT_TEST:-0}" == "1" ]]; then set -- "$@" -AppleShowScrollBars Always; fi
MOUNTLY_RENDER="$PWD/.build/views/$lang" "$app/Contents/MacOS/Mountly" --smoke-test "$@"
