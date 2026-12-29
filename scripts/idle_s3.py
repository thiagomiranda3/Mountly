"""Measure S3 idle intervals with persistent HTTP connections on loopback."""
import hashlib
import os
import subprocess
import sys
import threading
import time

from idle_report import require_released
from large_copy import BLOCK, FixtureServer, Origin, block
from test_resources import watching


class PersistentOrigin(Origin):
    protocol_version = "HTTP/1.1"

    def handle(self):
        span = [time.clock_gettime_ns(time.CLOCK_MONOTONIC_RAW), None]
        with self.server.lock:
            self.server.spans.append(span)
        try:
            super().handle()
        finally:
            with self.server.lock:
                span[1] = time.clock_gettime_ns(time.CLOCK_MONOTONIC_RAW)


def main():
    env = dict(os.environ)
    env.pop("MOUNTLY_BENCH_DIGEST", None)
    env.pop("MOUNTLY_BENCH_SFTP", None)
    env.setdefault("MOUNTLY_BENCH_COUNTS", "1")
    env.setdefault("MOUNTLY_BENCH_LOCAL", "1")
    env.setdefault("MOUNTLY_BENCH_HIDDEN", "1")
    env.setdefault("MOUNTLY_BENCH_CYCLES", "1")
    env.setdefault("MOUNTLY_BENCH_WARMUP", "35")
    env.setdefault("MOUNTLY_BENCH_REQUIRE_QUIET", "1")
    env.setdefault("MOUNTLY_BENCH_REQUIRE_RELEASED", "1")
    if env.get("MOUNTLY_BENCH_EDIT") == "1":
        raise ValueError("The S3 fixture supports read-only volumes")
    mib = int(env.get("MOUNTLY_BENCH_READ_MIB", "0"))
    if not 0 <= mib <= 1024 or (mib and any(n != "1" for n in env["MOUNTLY_BENCH_COUNTS"].split(","))):
        raise ValueError("Use 1...1024 MiB with one read-only volume per cycle")
    if mib:
        digest = hashlib.sha256()
        for i in range(mib):
            digest.update(block(i))
        env["MOUNTLY_BENCH_DIGEST"] = digest.hexdigest()
    with FixtureServer(("127.0.0.1", 0), PersistentOrigin) as server:
        server.length = max(1, mib) * BLOCK
        server.fault = None
        server.catalog = server.interrupt = False
        server.trace, server.spans = [], []
        server.delay = server.lists = server.calls = server.sent = server.requested = 0
        server.lock = threading.Lock()
        server.started = time.monotonic()
        env["MOUNTLY_BENCH_S3_PORT"] = str(server.server_port)
        worker = threading.Thread(target=server.serve_forever, args=(.05,), daemon=True)
        worker.start()
        try:
            subprocess.run(["scripts/benchmark.sh", *sys.argv[1:]], env=env, check=True)
        finally:
            server.shutdown()
            worker.join()
        with server.lock:
            if env["MOUNTLY_BENCH_REQUIRE_RELEASED"] == "1":
                require_released("S3", env, server.spans)
            if not server.lists or server.sent < mib * BLOCK:
                raise RuntimeError("Missing S3 listing or file read")
            print("S3_TOTAL", "listings", server.lists, "GETs", server.calls,
                  "bytes", server.sent, "connections", len(server.spans), flush=True)


if __name__ == "__main__":
    with watching():
        main()
