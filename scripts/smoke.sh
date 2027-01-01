#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
if [[ -z "${MOUNTLY_TEST_WATCH_ACTIVE:-}" ]]; then
    exec /usr/bin/python3 scripts/test_resources.py -- /bin/bash scripts/smoke.sh "$@"
fi
. scripts/test-bundle.sh
if [[ "${MOUNTLY_MOUNTED_WARNINGS:-}" == 1 && "${MOUNTLY_WARNING_OPTIMIZED:-}" == 1 ]]; then
    swift build --scratch-path .build/idle-benchmark -c release -Xswiftc -DMOUNTLY_BENCH --product Mountly
    mountly_test_bundle Preview .build/idle-benchmark/release/Mountly
else
    swift build
    mountly_test_bundle Preview .build/debug/Mountly
fi
lang="${1:-pt-BR}"
mkdir -p ".build/views/$lang"
set -- -AppleLanguages "($lang)"
if [[ "${MOUNTLY_LIMIT_TEST:-0}" == "1" ]]; then set -- "$@" -AppleShowScrollBars Always; fi
MOUNTLY_RENDER="$PWD/.build/views/$lang" "$app/Contents/MacOS/Mountly" --smoke-test "$@"
