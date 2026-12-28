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
        # Keep aggregate categories only, never mappings or file paths.
        vmmap -summary "$pid" 2>/dev/null | awk '
            /^Physical footprint/ || /^Writable regions:/ || /^ReadOnly portion/ ||
            /^REGION TYPE/ || /^MALLOC[ _]/ || /^VM_ALLOCATE / || /^Stack / ||
            /^TOTAL / || /^mapped file / || /^IOKit / || /^CoreAnimation / {print}
        ' || true
    fi
    sleep 1
done
wait "$pid"
cat "$log"

if [[ "${MOUNTLY_BENCH_REQUIRE_QUIET:-0}" == 1 ]]; then
    # Check after the app has ejected the test volumes. A server read in the
    # warmup or a user-requested probe outside the interval is not idle traffic.
    awk -v threshold="$MOUNTLY_BENCH_SECONDS" '
        /^START / {started++}
        /^END / {finished++}
        /^IDLE / {
            samples++
            if ($2 < threshold || $0 !~ /remote requests 0 remote bytes 0$/) bad=1
        }
        END {if (bad || !samples || started != samples || finished != samples) exit 1}
    ' "$log" || { echo "FAIL missing idle sample, short interval or remote traffic" >&2; exit 1; }
    echo "PASS quiet intervals"
fi
