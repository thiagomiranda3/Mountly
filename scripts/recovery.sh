#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
swift build --build-tests
for phase in receiving uploading conflict unconfirmed confirmed; do
  export MOUNTLY_RECOVERY_PHASE=$phase
  export MOUNTLY_RECOVERY_ROOT="$tmp/$phase"
  mkdir "$MOUNTLY_RECOVERY_ROOT"
  if MOUNTLY_RECOVERY_CREATE=yes swift test --skip-build --filter recoveryProcess >"$tmp/child.log" 2>&1; then
    echo "Expected an interrupted test child"
    exit 1
  fi
  test -s "$MOUNTLY_RECOVERY_ROOT/pending" || { tail "$tmp/child.log"; exit 1; }
  swift test --skip-build --filter recoveryProcess
  echo "Recovered after abrupt exit in $phase"
done
