"""Measure foreground reads through a mounted disk during an S3 version download."""
import argparse
from http.server import BaseHTTPRequestHandler
from loopback_server import ThreadingHTTPServer
import json
import os
from pathlib import Path
import re
import shutil
import statistics
import subprocess
import tempfile
import threading
import time


MIB = 1 << 20
LIVE = 64 << 10
LABEL = "mountly-load"
FAILURES = ("reset", "cancel", "changed", "cut")


class Link(ThreadingHTTPServer):
    """One shared delivery budget, across all TCP connections to this fixture."""
    def __init__(self, root, args, mode):
        super().__init__(("127.0.0.1", 0), Origin)
        self.root = root
        self.mode = mode
        self.gate = args.after * MIB if mode in (*FAILURES, "pause") else 0
        self.delay = args.delay_ms * .001
        self.rate = args.mib_s * MIB
        self.size = args.blocks * MIB + 317
        self.lock = threading.Lock()
        self.next_chunk = 0
        self.foreground = threading.Event()
        self.versions = []
        self.addresses = set()
        self.live = []
        self.pairs = self.active = 0
        self.heads = 0
        self.listings = 0

    def deliver(self, output, body):
        if self.rate == 0:
            output.write(body)
            return
        for i in range(0, len(body), 32768):
            chunk = memoryview(body)[i:i + 32768]
            with self.lock:
                now = time.monotonic()
                self.next_chunk = end = max(now, self.next_chunk) + len(chunk) / self.rate
            time.sleep(max(0, end - time.monotonic()))
            output.write(chunk)


class Origin(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def listing(self):
        s = self.server
        with s.lock:
            s.listings += 1
        items = [f'<Contents><Key>Live-{i:02}.bin</Key><Size>{LIVE}</Size>'
                 f'<ETag>"now-{i}"</ETag></Contents>' for i in range(16)]
        items.append(f'<Contents><Key>archive.bin</Key><Size>{s.size}</Size>'
                     '<ETag>"current"</ETag></Contents>')
        body = ("<ListBucketResult><IsTruncated>false</IsTruncated>" +
                "".join(items) + "</ListBucketResult>").encode()
        time.sleep(s.delay)
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_HEAD(self):
        self.do_GET()

    def do_GET(self):
        s = self.server
        if s.mode == "transport":
            with s.lock:
                s.addresses.add(self.client_address)
        if self.path.startswith(f"/{LABEL}/?"):
            return self.listing()
        historical = self.path == f"/{LABEL}/archive.bin?versionId=specific"
        current = re.fullmatch(fr"/{LABEL}/Live-(\d\d)\.bin", self.path)
        if not historical and not current:
            return self.send_error(404)
        index = None if historical else int(current[1])
        match = '"snapshot"' if historical else f'"now-{index}"'
        if self.headers.get("If-Match") != match:
            return self.send_error(412)
        size = s.size if historical else LIVE
        head = self.command == "HEAD"
        if head:
            with s.lock:
                s.heads += 1
            first, stop = 0, size
        else:
            span = re.fullmatch(r"bytes=(\d+)-(\d+)", self.headers.get("Range", ""))
            if not span or not 0 <= int(span[1]) <= int(span[2]) < size:
                return self.send_error(416)
            first, stop = int(span[1]), int(span[2]) + 1
            if stop - first > MIB:
                return self.send_error(416)
        with s.lock:
            if not head and historical:
                s.versions.append((first, stop))
                if first == s.gate:
                    (s.root / "first-get").touch(exist_ok=False)
                if s.active:
                    s.pairs += 1
                s.active += 1
            elif not head:
                s.live.append((index, first, stop, s.active))
                if index == 0 and s.active == 1:
                    s.foreground.set()
        try:
            gated = historical and not head and first == s.gate and s.mode in (*FAILURES, "pause")
            if historical and not head and first == 0 and s.mode == "priority":
                # A serialized foreground request could never reach this event.
                if not s.foreground.wait(timeout=8):
                    return self.send_error(503)
            if gated:
                deadline = time.monotonic() + 10
                while not (s.root / "release").exists():
                    if time.monotonic() >= deadline:
                        return self.send_error(408)
                    time.sleep(.005)
            time.sleep(s.delay)
            self.send_response(200 if head else 206)
            if not head:
                self.send_header("Content-Range", f"bytes {first}-{stop - 1}/{size}")
            if historical:
                self.send_header("x-amz-version-id", "different" if gated and s.mode == "changed" else "specific")
            self.send_header("Content-Length", str(stop - first))
            self.send_header("ETag", match)
            self.end_headers()
            if not head:
                byte = (first // MIB) & 255 if historical else 128 + index
                if gated and s.mode == "cut":
                    stop = first + 14777
                    self.close_connection = True
                s.deliver(self.wfile, bytes([byte]) * (stop - first))
        except (BrokenPipeError, ConnectionResetError):
            if not historical or head or s.mode not in ("reset", "cancel"):
                raise
            # The client closed an in-flight historical range. A second
            # member of the pair may also have been active at cancellation.
            self.close_connection = True
            print("Observed interrupted historical connection", s.mode, first, flush=True)
        finally:
            if not head and historical:
                with s.lock:
                    s.active -= 1


def trial(args, mode, build):
    root = Path(tempfile.mkdtemp(prefix="mountly-history-")).resolve()
    try:
        with Link(root, args, mode) as server:
            worker = threading.Thread(target=server.serve_forever, daemon=True)
            worker.start()
            try:
                cmd = ["swift", "test", "--filter", "historyUnderLoad"]
                if args.release:
                    cmd += ["-c", "release"]
                if not build:
                    cmd.append("--skip-build")
                env = dict(os.environ, MOUNTLY_HISTORY_LOAD_ROOT=str(root),
                           MOUNTLY_HISTORY_LOAD_PORT=str(server.server_port),
                           MOUNTLY_HISTORY_LOAD_BLOCKS=str(args.blocks), MOUNTLY_HISTORY_LOAD_MODE=mode)
                subprocess.run(cmd, env=env, check=True)
                if mode == "transport":
                    assert server.listings == 2 and server.heads == 1 and not server.live
                    assert server.versions == [
                        (i * MIB, min((i + 1) * MIB, server.size)) for i in range(args.blocks + 1)]
                    assert len(server.addresses) == 2, server.addresses
                    print("PASS two persistent connections, all historical ranges, no extra calls", flush=True)
                    return
                if mode in FAILURES:
                    expected = [(i * MIB, (i + 1) * MIB) for i in range(args.after + 1)]
                    assert sorted(server.versions) == expected and server.heads == 1
                    assert not (root / "recovered.bin").exists()
                    assert server.live and all(index == 0 for index, *_ in server.live)
                    print("PASS no repeated GET or partial destination", mode, flush=True)
                    return
                values = json.loads((root / "readings.json").read_text())
                duration, gets = values.pop()
                assert server.listings == 1
                assert len(values) == 16
                assert sorted((i, start, stop) for i, start, stop, _ in server.live) == [
                    (i, 0, LIVE) for i in range(16)]
                version_count = args.blocks + 1 if mode != "idle" else 0
                assert server.heads == int(mode != "idle")
                assert gets == len(server.versions) + len(server.live)
                assert sorted(server.versions) == [(i*MIB, min((i+1)*MIB, server.size))
                                                   for i in range(version_count)]
                if mode == "priority":
                    assert server.foreground.is_set(), "Volume blocked by a historical download"
                if mode in ("serial", "idle", "limited", "compact"):
                    assert not server.pairs and not any(active for *_, active in server.live)
                recovered = root / "recovered.bin"
                if mode == "idle":
                    assert not recovered.exists()
                else:
                    with recovered.open("rb") as f:
                        for i in range(version_count):
                            size = 317 if i == args.blocks else MIB
                            assert f.read(MIB) == bytes([i & 255]) * size
                        assert not f.read(1)
                samples = [ms for _, ms in values]
                during = [ms for start, ms in values if start < duration]
                report = dict(mode=mode, rate=args.mib_s, delay=args.delay_ms, blocks=args.blocks,
                              duration_ms=round(duration), history_gets=len(server.versions),
                              live_gets=len(server.live), total_gets=gets, overlaps=server.pairs,
                              concurrent=sum(active > 0 for *_, active in server.live),
                              reads_during=len(during), median_ms=round(statistics.median(samples), 1),
                              max_ms=round(max(samples), 1), samples=values if args.trace else [])
                print("PASS history", json.dumps(report, separators=(",", ":")), flush=True)
            finally:
                server.shutdown()
                worker.join()
    finally:
        mounts = subprocess.check_output(["/sbin/mount"], text=True)
        if f" on {root}/" in mounts:
            raise RuntimeError(f"Temporary volume still attached under {root}")
        shutil.rmtree(root)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--delay-ms", type=int, default=60)
    parser.add_argument("--mib-s", type=int, default=16, help="shared MiB per second, 0 for unlimited")
    parser.add_argument("--blocks", type=int, default=32)
    parser.add_argument("--mode", choices=["transport", "idle", "serial", "auto", "priority", "limited", "compact", "pause", *FAILURES], action="append")
    parser.add_argument("--after", type=int, choices=[0, 2], default=0,
                        help="gate the first or third range for pause and failure trials")
    parser.add_argument("--release", action="store_true")
    parser.add_argument("--skip-build", action="store_true")
    parser.add_argument("--trace", action="store_true")
    args = parser.parse_args()
    if not (0 <= args.delay_ms <= 500 and 0 <= args.mib_s <= 512 and 8 <= args.blocks <= 256):
        parser.error("Expected 0–500 ms, 0–512 MiB/s, 8–256 blocks")
    for i, mode in enumerate(args.mode or ["idle", "serial", "auto"]):
        trial(args, mode, not args.skip_build and i == 0)


if __name__ == "__main__":
    main()
