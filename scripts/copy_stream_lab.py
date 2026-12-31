#!/usr/bin/env python3
"""Compare verified copies in one isolated Swift process per configuration."""

import argparse
import base64
from hashlib import sha256
from http.server import BaseHTTPRequestHandler
from loopback_server import ThreadingHTTPServer
import os
from pathlib import Path
import re
import struct
import subprocess
import threading
import time
from urllib.parse import urlsplit

from fixture_protocols import read_propfind


BLOCK = 64 << 10
TAG = '"sample-v1"'
RECOVERY = ("busy", "changed", "cut", "refused", "paused", "stopped", "reused")
CUT_BYTES = (512 << 10) + 17
MODES = ("solo", "pair", "startup", "late", "stalled", "cancel", "split")


def chunk(index):
    # A different counter for every block. Offsets and the final SHA-256
    # are checked independently by the server and the Swift client.
    return struct.pack("<Q", index) * (BLOCK // 8)


def digest(size):
    h = sha256()
    for n in range(size // BLOCK):
        h.update(chunk(n))
    return base64.b64encode(h.digest()).decode()


class Server(ThreadingHTTPServer):
    daemon_threads = True
    request_queue_size = 32


class Source(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def listing(self, bucket):
        items = []
        size = self.server.size
        for name in self.server.cases:
            if bucket:
                items.append(f"<Contents><Key>{name}.bin</Key><Size>{size}</Size>"
                             f"<ETag>{TAG}</ETag></Contents>")
            else:
                items.append(f"<D:response><D:href>/{name}.bin</D:href><D:propstat><D:prop>"
                             f"<D:resourcetype/><D:getcontentlength>{size}</D:getcontentlength>"
                             f"<D:getetag>{TAG}</D:getetag></D:prop>"
                             "<D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>")
        if bucket:
            body = ("<ListBucketResult><IsTruncated>false</IsTruncated>"
                    + "".join(items) + "</ListBucketResult>").encode()
        else:
            body = ('<D:multistatus xmlns:D="DAV:">' + "".join(items) + "</D:multistatus>").encode()
        self.send_response(200 if bucket else 207)
        self.send_header("Content-Type", "application/xml")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_PROPFIND(self):
        read_propfind(self)
        self.listing(False)

    def do_GET(self):
        if "list-type=2" in self.path:
            self.listing(True)
            return
        name = urlsplit(self.path).path.rsplit("/", 1)[-1].removesuffix(".bin")
        match = re.fullmatch(r"bytes=(\d+)-(\d+)", self.headers.get("Range", ""))
        if (name not in self.server.requests or self.headers.get("If-Match") != TAG or not match):
            self.send_error(412)
            return
        start, end = map(int, match.groups())
        size = self.server.size
        if not 0 <= start <= end < size:
            self.send_error(416)
            return
        self.server.requests[name].append((start, end))
        mode = name.split("-")[0]
        attempt = len(self.server.requests[name])
        if self.server.dav and mode == "busy" and attempt > 1:
            # DAV has to wait for the first transfer before it can
            # reread the prefix in the same response as the suffix.
            if not self.server.barriers[name][1].wait(timeout=1):
                self.server.errors.append(name)
        if start and mode == "busy" and attempt == 2:
            # Force one bounded range while the bulk reader still owns
            # the connection. Let it drain before completing this range.
            ready, drained = self.server.barriers[name]
            ready.set()
            if not drained.wait(timeout=8):
                self.server.errors.append(name)
            time.sleep(0.15)
        if attempt > 1 and mode == "refused":
            self.send_error(412)
            return
        self.send_response(206)
        self.send_header("Content-Length", str(end - start + 1))
        self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
        self.send_header("ETag", '"sample-v2"' if attempt > 1 and mode == "changed" else TAG)
        self.end_headers()
        if mode == "cut" and attempt == 2:
            # Interrupt only the first continuation. S3 can resume at
            # this byte, DAV must compare the previous prefix again.
            self.close_connection = True
            end = min(end, start + CUT_BYTES - 1)
        pos = start
        try:
            while pos <= end:
                data = chunk(pos // BLOCK)[pos % BLOCK:][:end - pos + 1]
                if attempt > 1 and mode == "reused" and pos == 0:
                    data = bytes([data[0] ^ 1]) + data[1:]
                self.wfile.write(data)
                pos += len(data)
                if mode == "busy" and attempt == 1 and pos == 2 << 20:
                    if self.server.dav:
                        time.sleep(1.5)
                    elif not self.server.barriers[name][0].wait(timeout=8):
                        self.server.errors.append(name)
                if self.server.delay:
                    time.sleep(self.server.delay)
            if mode == "busy" and attempt == 1:
                self.server.barriers[name][1].set()
        except ConnectionError:
            self.close_connection = True


def run(argv, args, kind, kib):
    cases = [f"{mode}-{r}" for r in range(args.rounds) for mode in args.modes]
    size = args.mib << 20
    env = dict(os.environ, MOUNTLY_COPY_SCENARIOS=",".join(cases), MOUNTLY_COPY_KIND=kind,
               MOUNTLY_COPY_HASH=digest(size), MOUNTLY_COPY_KIB=str(kib))
    with Server(("127.0.0.1", 0), Source) as peer:
        peer.cases = cases
        peer.dav = kind == "dav"
        peer.size = size
        peer.delay = args.delay_ms / 1000
        peer.requests = {name: [] for name in cases}
        peer.errors = []
        peer.barriers = {name: (threading.Event(), threading.Event()) for name in cases}
        env["MOUNTLY_COPY_SERVER"] = str(peer.server_port)
        thread = threading.Thread(target=peer.serve_forever, args=(0.02,), daemon=True)
        thread.start()
        try:
            result = subprocess.run(argv, env=env, stdout=subprocess.PIPE,
                                    stderr=subprocess.STDOUT, text=True, timeout=300)
        finally:
            peer.shutdown()
            thread.join()
    if result.returncode:
        print(result.stdout[-2600:])
        result.check_returncode()
    assert not peer.errors, peer.errors
    rows = [line for line in result.stdout.splitlines() if line.startswith("COPY_LOAD ")]
    assert len(rows) == len(cases), result.stdout[-900:]
    for name, row in zip(cases, rows):
        ranges = peer.requests[name]
        sample = dict(token.split("=") for token in row.split()[1:])
        mode = name.split("-")[0]
        assert sample["name"] == name
        assert ranges and ranges[0] == (0, size - 1), (name, ranges)
        assert int(sample["gets"]) == len(ranges), (row, ranges)
        if kind == "dav":
            assert all(item == (0, size - 1) for item in ranges), (name, ranges)
        elif len(ranges) > 1:
            assert ranges[1][0] > 0 and ranges[-1][1] == size - 1, (name, ranges)
            if mode != "cut":
                assert all(i[1] + 1 == j[0] for i, j in zip(ranges[1:], ranges[2:])), ranges
        extra = sum(end - start + 1 for start, end in ranges[1:])
        print(f"{row} protocol={kind} kib={kib} extra={extra} first_range={ranges[1:2]}", flush=True)
        if mode in ("solo", "pair", "startup", "split", "late", "pressure", "worker", "interface"):
            assert len(ranges) == 1, (name, ranges)
        if mode == "stopped":
            assert len(ranges) == 1, (name, ranges)
        if mode in ("stalled",) + RECOVERY and not args.delay_ms:
            assert int(sample["other_us"]) < int(sample["us"]), row
            offset = int(sample["retry"])
            assert offset > 0, row
            if mode == "stopped":
                continue
            if kind == "dav":
                expected = [(0, size - 1)] * (2 if mode == "cut" else 1)
                assert ranges[1:] == expected, (name, ranges[:4], expected)
                continue
            expected = [(offset, size - 1)]
            if mode == "busy":
                end = offset + (1 << 20)
                expected = [(offset, end - 1), (end, size - 1)]
            if mode == "cut":
                expected.append((offset + CUT_BYTES, size - 1))
            assert ranges[1:] == expected, (name, ranges[:4], expected)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--mib", type=int, default=4)
    ap.add_argument("--rounds", type=int, default=1)
    ap.add_argument("--delay-ms", type=float, default=0)
    ap.add_argument("--protocols", nargs="+", choices=["s3", "dav"], default=["s3", "dav"])
    ap.add_argument("--kib", nargs="+", type=int, choices=[0, 64, 128, 256, 512], default=[0])
    ap.add_argument("--modes", nargs="+", choices=MODES + RECOVERY + ("pressure", "worker", "interface"), default=MODES)
    ap.add_argument("--debug", action="store_true")
    ap.add_argument("--skip-build", action="store_true")
    args = ap.parse_args()
    assert 4 <= args.mib <= 512 and 1 <= args.rounds <= 50 and 0 <= args.delay_ms <= 250
    if set(args.modes) & {"busy", "worker", "interface"}:
        assert args.mib >= 8 and not args.delay_ms
    if "reused" in args.modes and args.protocols != ["dav"]:
        ap.error("reused requires --protocols dav")
    if "pressure" in args.modes:
        assert args.mib >= 8 and args.kib == [0]
    os.chdir(Path(__file__).resolve().parent.parent)
    argv = ["swift", "test", "-j", "4", "--filter", "streamCopyLaboratory"]
    if not args.debug:
        argv += ["-c", "release", "--scratch-path", ".build/stream-load", "-Xswiftc", "-DMOUNTLY_BENCH"]
    else:
        assert args.kib == [0]
    if not args.skip_build:
        subprocess.run(argv, check=True)
    for kind in args.protocols:
        for kib in args.kib:
            run(argv + ["--skip-build"], args, kind, kib)
    print("PASS stream copy ranges, contents and cancellation")


if __name__ == "__main__":
    main()
