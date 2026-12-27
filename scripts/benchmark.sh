#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
swift build -c release -Xswiftc -DMOUNTLY_BENCH --product Mountly
mkdir -p .build/Bench.app/Contents/MacOS
cp dist/Mountly.app/Contents/Info.plist .build/Bench.app/Contents/
cp .build/release/Mountly .build/Bench.app/Contents/MacOS/
codesign --force --sign - .build/Bench.app
export MOUNTLY_BENCH_SECONDS="${1:-1800}"
.build/Bench.app/Contents/MacOS/Mountly --smoke-test >.build/bench.log &
pid=$!
while kill -0 "$pid" 2>/dev/null; do
    row=$(tail -1 .build/bench.log)
    if [[ -n "$row" && "$row" != "${last:-}" ]]; then
        last=$row
        echo "$row"
        ps -p "$pid" -o etime,time,%cpu,rss || true
        vmmap -summary "$pid" 2>/dev/null | grep -i 'Physical footprint:' || true
    fi
    sleep 1
done
wait "$pid"
cat .build/bench.log
