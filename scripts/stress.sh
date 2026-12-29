#!/bin/bash
# Each round gets new loopback servers, temporary storage and independent clients.
set -euo pipefail
cd "$(dirname "$0")/.."
rounds="${1:-5}"
[[ "$rounds" =~ ^[1-9][0-9]*$ ]] || { echo "Expected a positive round count"; exit 2; }
if [[ -z "${MOUNTLY_TEST_WATCH_ACTIVE:-}" ]]; then
    exec .build-fixtures/bin/python scripts/test_resources.py -- /bin/bash scripts/stress.sh "$@"
fi
unset MOUNTLY_MANAGER_TEST MOUNTLY_WRITE_DISK_TEST MOUNTLY_SYNC_ONLY
export MOUNTLY_INTEGRITY_ONLY=1
for ((i=1; i<=rounds; i++)); do
    echo "Integrity round $i/$rounds"
    .build-fixtures/bin/python scripts/fixtures.py
    .build-fixtures/bin/python scripts/test_resources.py
done
echo "PASS $rounds integrity rounds"
