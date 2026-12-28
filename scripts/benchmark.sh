#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
tag="${MOUNTLY_BENCH_TAG:-}"
[[ "$tag" =~ ^[a-zA-Z0-9_-]*$ ]] || exit 2
app=".build/Bench$tag.app"
log=".build/bench$tag.log"
swift build --scratch-path .build/idle-benchmark -c release -Xswiftc -DMOUNTLY_BENCH --product Mountly
mkdir -p "$app"/Contents/MacOS
cp dist/.build.noindex/Mountly.app/Contents/Info.plist "$app"/Contents/
mkdir -p "$app/Contents/Resources"
cp -R Resources/*.lproj "$app/Contents/Resources/"
cp .build/idle-benchmark/release/Mountly "$app"/Contents/MacOS/
codesign --force --sign - "$app"
export MOUNTLY_BENCH_SECONDS="${1:-1800}"
"$app"/Contents/MacOS/Mountly --smoke-test >"$log" &
pid=$!
while kill -0 "$pid" 2>/dev/null; do
    row=$(tail -1 "$log")
    if [[ -n "$row" && "$row" != "${last:-}" ]]; then
        last=$row
        echo "$row"
        ps -p "$pid" -o etime,time,%cpu,rss || true
        vmmap -summary "$pid" 2>/dev/null | grep -i 'Physical footprint:' || true
    fi
    sleep 1
done
wait "$pid"
cat "$log"
