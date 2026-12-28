#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
folder="${MOUNTLY_INSTALL_DIRECTORY:-$HOME/Applications}"
app="$folder/Mountly.app"
if [[ $# -gt 1 || ( $# -eq 1 && "$1" != --replace ) ]]; then
    echo "Usage: scripts/install.sh [--replace]" >&2
    exit 2
fi
if [[ -L "$app" ]]; then echo "Refusing a symbolic link at $app." >&2; exit 1; fi
if [[ -e "$app" && "${1:-}" != --replace ]]; then
    echo "Already installed at $app. Quit Mountly and use --replace to update without a backup." >&2
    exit 1
fi
test -d dist/.build.noindex/Mountly.app || scripts/build.sh
codesign --verify --strict --deep dist/.build.noindex/Mountly.app
mkdir -p "$folder"
if [[ -e "$app" ]]; then
    xcrun swift scripts/replace.swift dist/.build.noindex/Mountly.app "$app"
else
    ditto dist/.build.noindex/Mountly.app "$app"
fi
codesign --verify --strict --deep "$app"
if [[ "${MOUNTLY_NO_OPEN:-0}" != 1 ]]; then open "$app"; fi
