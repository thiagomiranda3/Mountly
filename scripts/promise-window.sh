#!/bin/bash
# Optional interactive check. No Finder access, real connections or clipboard snapshots.
set -euo pipefail
cd "$(dirname "$0")/.."
mode="${1:-two}"
case "$mode" in one|two|cross) ;; *) echo "Usage: $0 [one|two|cross]" >&2; exit 2 ;; esac
swift build
. scripts/test-bundle.sh
mountly_test_bundle PromiseLab .build/debug/Mountly
MOUNTLY_PROMISE_WINDOW="$mode" NSUnbufferedIO=YES "$app/Contents/MacOS/Mountly" --smoke-test
