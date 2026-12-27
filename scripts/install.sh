#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
app="$HOME/Applications/Mountly.app"
test ! -e "$app" || { echo "Already installed at $app. Quit Mountly and move the old build aside first."; exit 1; }
test -d dist/Mountly.app || scripts/build.sh
codesign --verify --strict --deep dist/Mountly.app
mkdir -p "$HOME/Applications"
ditto dist/Mountly.app "$app"
codesign --verify --strict --deep "$app"
open "$app"
