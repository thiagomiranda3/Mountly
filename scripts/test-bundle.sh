#!/bin/bash
# Sourced by smoke and benchmark tests. Never register the Finder service
# or use the production bundle identifier in a temporary test process.
mountly_test_bundle() {
    local flavor="$1" binary="$2" info
    case "$flavor" in Preview|Benchmark|PromiseLab) ;; *) return 2 ;; esac
    mountly_scratch=$(mktemp -d "$PWD/.build/.mountly-test-XXXXXXXX")
    trap 'rm -rf "$mountly_scratch"' EXIT
    app="$mountly_scratch/$flavor.app"
    info="$app/Contents/Info.plist"
    mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
    cp dist/.build.noindex/Mountly.app/Contents/Info.plist "$info"
    plutil -replace CFBundleIdentifier -string "io.github.thiagomiranda3.Mountly.Tests.$flavor" "$info"
    plutil -replace CFBundleName -string "$flavor" "$info"
    plutil -replace CFBundleDisplayName -string "$flavor" "$info"
    if plutil -extract NSServices xml1 -o - "$info" >/dev/null 2>&1; then
        plutil -remove NSServices "$info"
    fi
    # Preview and benchmark apps must never claim the login callback.
    if plutil -extract CFBundleURLTypes xml1 -o - "$info" >/dev/null 2>&1; then
        plutil -remove CFBundleURLTypes "$info"
    fi
    cp "$binary" "$app/Contents/MacOS/Mountly"
    cp -R Resources/*.lproj "$app/Contents/Resources/"
    codesign --force --sign - "$app"
    codesign --verify --strict "$app"
}
