#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
folder="${MOUNTLY_INSTALL_DIRECTORY:-$HOME/Applications}"
app="$folder/Mountly.app"
test ! -e "$app" || { echo "Already installed at $app. Quit Mountly and move the old build aside first."; exit 1; }
test -d dist/Mountly.app || scripts/build.sh
codesign --verify --strict --deep dist/Mountly.app
mkdir -p "$folder"
ditto dist/Mountly.app "$app"
codesign --verify --strict --deep "$app"
if [[ "${MOUNTLY_NO_OPEN:-0}" != 1 ]]; then open "$app"; fi
