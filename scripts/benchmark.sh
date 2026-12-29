#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
# An invalid delay would select the unrelated GUI smoke suite instead.
seconds=${1-1800}
if (( $# > 1 )) || ! [[ "$seconds" =~ ^[0-9]{1,18}$ ]] || (( 10#$seconds < 5 )); then
    echo "Usage: scripts/benchmark.sh [seconds >= 5]" >&2
    exit 2
fi
if [[ -z "${MOUNTLY_TEST_WATCH_ACTIVE:-}" ]]; then
    exec /usr/bin/python3 scripts/test_resources.py -- /bin/bash scripts/benchmark.sh "$@"
fi
tag="${MOUNTLY_BENCH_TAG:-}"
[[ "$tag" =~ ^[a-zA-Z0-9_-]*$ ]] || exit 2
log=".build/bench$tag.log"
swift build --scratch-path .build/idle-benchmark -c release -Xswiftc -DMOUNTLY_BENCH --product Mountly
. scripts/test-bundle.sh
mountly_test_bundle Benchmark .build/idle-benchmark/release/Mountly
export MOUNTLY_BENCH_SECONDS="$seconds"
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
            /^REGION TYPE/ || /^MALLOC[ _]/ || /^Malloc .*\(empty\)/ || /^VM_ALLOCATE / || /^Stack / ||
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
        /^START / {
            started++
            planned=threshold
            for (i=1;i<NF;i++) if ($i == "duration") planned=$(i+1)
        }
        /^END / {finished++}
        /^IDLE / {
            samples++
            if ($2 < threshold || $2 < planned || $0 !~ /remote requests 0 remote bytes 0$/) bad=1
        }
        END {if (bad || !samples || started != samples || finished != samples) exit 1}
    ' "$log" || { echo "FAIL missing idle sample, short interval or remote traffic" >&2; exit 1; }
    echo "PASS quiet intervals"
fi
