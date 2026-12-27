#!/bin/bash
# Test low capacity on a disposable, small image. Never fill the host SSD.
set -euo pipefail
cd "$(dirname "$0")/.."
base=$(mktemp -d)
image="$base/Test.dmg"
point="$base/volume"
mkdir "$point"
cleanup_capacity_test() {
    if mount | grep -Fq " on $point (" || mount | grep -Fq " on /private$point ("; then
        diskutil eject "$point" || return 1
    fi
    rmdir "$point" 2>/dev/null || true
    rm -f "$image"
    rmdir "$base" 2>/dev/null || true
}
trap cleanup_capacity_test EXIT
hdiutil create -size 48m -volname MountlySpaceTest -fs HFS+ "$image"
diskutil image attach --mountOptions nobrowse --mountPoint "$point" "$image"
MOUNTLY_TINY_VOLUME="$point" swift test --filter tinyVolume
