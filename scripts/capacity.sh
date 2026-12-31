#!/bin/bash
# Test low capacity on a disposable, small image. Never fill the host SSD.
set -euo pipefail
cd "$(dirname "$0")/.."
# Keep SwiftPM on the same SDK as the rest of the suite. The system
# Python launcher can set SDKROOT when the parent shell did not.
if [[ -x .build-fixtures/bin/python ]]; then
    exec .build-fixtures/bin/python scripts/lab_image.py
fi
exec /usr/bin/python3 scripts/lab_image.py
