#!/usr/bin/env python3
"""Bounded, read-only S3 catalog. Loopback only, no cloud credentials or files."""
import argparse
from http.server import BaseHTTPRequestHandler
from loopback_server import ThreadingHTTPServer
import os
import re
import socket
import subprocess
import threading
import time
from urllib.parse import parse_qs, unquote, urlsplit


def length(n):
    return 131257 if n % 257 == 1 else 0 if n % 257 == 2 else n % 500 + 1


def trial(args, mode):
    requests = []
    reads = []
    confirmations = []
    conflict = mode in ("changed", "wrong-etag", "wrong-size")
    count = args.count if mode in ("normal", "edit-search") else 16385 if mode == "tree" else 3057
    if mode == "boundaries-exfat":
        count = 384
    elif mode in ("empty", "boundaries"):
        count = 0 if mode == "empty" else 1024
    subtree = []

    class Service(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *args):
            pass

        def do_HEAD(self):
            if self.path != "/packed-catalog/k-0000001.bin" or self.headers.get("If-Match") != '"v1"':
                self.send_error(412)
                return
            confirmations.append(1)
            changed = bool(reads) and conflict
            if changed and mode == "changed":
                self.send_error(412)
                return
            self.send_response(200)
            self.send_header("ETag", '"new"' if changed and mode == "wrong-etag" else '"v1"')
            self.send_header("Content-Length", str(length(1) + int(changed and mode == "wrong-size")))
            self.end_headers()

        def do_GET(self):
            url = urlsplit(self.path)
            if mode == "tree" and unquote(url.path) == "/packed-catalog/Café/folha & 1.bin":
                if self.headers.get("If-Match") != '"leaf"' or self.headers.get("Range") != "bytes=0-3":
                    self.send_error(412)
                    return
                reads.append(("leaf", 0, 3))
                self.send_response(206)
                self.send_header("Content-Length", "4")
                self.send_header("Content-Range", "bytes 0-3/4")
                self.send_header("ETag", '"leaf"')
                self.end_headers()
                self.wfile.write(b"test")
                return
            query = parse_qs(url.query, keep_blank_values=True)
            if url.path == "/packed-catalog/" and query.get("list-type") == ["2"]:
                return self.listing(query)
            match = re.fullmatch(r"/packed-catalog/k-(\d{7})\.bin", url.path)
            bounds = re.fullmatch(r"bytes=(\d+)-(\d+)", self.headers.get("Range", ""))
            if not match or not bounds:
                self.send_error(400)
                return
            n = int(match[1])
            first, last = map(int, bounds.groups())
            if n >= count or not 0 <= first <= last < length(n):
                self.send_error(416)
                return
            if self.headers.get("If-Match") != f'"v{n}"':
                self.send_error(412)
                return
            reads.append((n, first, last))
            self.send_response(206)
            self.send_header("Content-Length", str(last - first + 1))
            self.send_header("Content-Range", f"bytes {first}-{last}/{length(n)}")
            self.send_header("ETag", f'"v{n}"')
            self.end_headers()
            self.wfile.write(bytes([n % 251]) * (last - first + 1))

        def listing(self, query):
            offset = int(query.get("continuation-token", ["0"])[0])
            size = int(query.get("max-keys", ["1000"])[0])
            prefix = query.get("prefix", [""])[0]
            if mode == "tree" and prefix:
                subtree.append((prefix, size))
                if prefix not in ("Café/", "Café/Vazia/") or offset != 0:
                    self.send_error(400)
                    return
                rows = [f"<Contents><Key>{prefix}</Key><Size>0</Size></Contents>"]
                if prefix == "Café/":
                    rows.extend(['<Contents><Key>Café/folha &amp; 1.bin</Key><Size>4</Size>'
                                 '<ETag>"leaf"</ETag></Contents>',
                                 '<CommonPrefixes><Prefix>Café/Vazia/</Prefix></CommonPrefixes>'])
                rows = rows[:size]
                payload = (f"<ListBucketResult><IsTruncated>false</IsTruncated>"
                           f"<KeyCount>{len(rows)}</KeyCount>{''.join(rows)}</ListBucketResult>").encode()
                self.send_response(200)
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)
                return
            if query.get("delimiter") != ["/"] or not 1 <= size <= 1000 or offset >= max(1, count) or prefix:
                self.send_error(400)
                return
            end = min(count, offset + size)
            requests.append((offset, end))
            if len(requests) > count // 1000 + 3:
                self.send_error(409)
                return
            delay = 100 if mode in ("session", "cancel") else args.delay_ms
            if delay:
                time.sleep(delay / 1000)
            when = "<LastModified>2026-01-11T14:10:00.000Z</LastModified>" if args.dates else ""
            rows = []
            for n in range(offset, end):
                if args.distinct_dates:
                    when = (f"<LastModified>2026-01-{n // 86400 + 1:02}T{n // 3600 % 24:02}:"
                            f"{n // 60 % 60:02}:{n % 60:02}.000Z</LastModified>")
                name = f"k-{n:07}.bin"
                etag = f'<ETag>"v{n}"</ETag>'
                if n == count - 1:
                    if mode == "collision":
                        name = "K-0000000.bin"
                    elif mode == "duplicate":
                        name = "k-0000000.bin"
                    elif mode == "unversioned":
                        etag = ""
                rows.append(f"<Contents><Key>{name}</Key>{when}<Size>{length(n)}</Size>{etag}</Contents>")
            if mode == "tree" and end == count:
                rows.append("<CommonPrefixes><Prefix>Café/</Prefix></CommonPrefixes>")
            cursor = 1000 if mode == "cycle" and offset >= 1000 else end
            more = end < count
            token = f"<NextContinuationToken>{cursor}</NextContinuationToken>" if more else ""
            declared = len(rows) + int(mode == "wrong-count" and offset == 1000)
            payload = (f"<ListBucketResult><IsTruncated>{str(more).lower()}</IsTruncated>"
                       f"<KeyCount>{declared}</KeyCount>{''.join(rows)}{token}</ListBucketResult>").encode()
            self.send_response(200)
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            if mode == "cut" and offset == 1000:
                self.wfile.write(payload[:len(payload)//2])
                self.connection.shutdown(socket.SHUT_RDWR)
                self.close_connection = True
                return
            self.wfile.write(payload)
            if mode == "edit-search" and not more:
                # No service remains available for the local search.
                self.close_connection = True
                self.server.shutdown()
                self.server.server_close()

    with ThreadingHTTPServer(("127.0.0.1", 0), Service) as service:
        worker = threading.Thread(target=service.serve_forever, args=(0.05,), daemon=True)
        worker.start()
        env = dict(os.environ, MOUNTLY_PACKED_PORT=str(service.server_port),
                   MOUNTLY_PACKED_COUNT=str(count), MOUNTLY_PACKED_MODE=mode,
                   MOUNTLY_PACKED_MOUNT=str(int(args.mount and mode == "normal")),
                   MOUNTLY_PACKED_FLAT=str(int(args.flat)),
                   MOUNTLY_PACKED_SSD=str(int(args.ssd)), MOUNTLY_PACKED_IDLE=str(args.idle))
        cmd = ["swift", "test", "-c", args.configuration, "--filter", "mountedLargeCatalog",
               "--jobs", "4"]
        if args.skip_build:
            cmd.append("--skip-build")
        try:
            result = subprocess.run(cmd, env=env, text=True, stdout=subprocess.PIPE,
                                    stderr=subprocess.STDOUT, timeout=900)
        finally:
            service.shutdown()
            worker.join()
        print(result.stdout, flush=True)
        result.check_returncode()
        args.skip_build = True
        if mode == "edit-search":
            assert f"PASS offline edit search {count}" in result.stdout
            assert f"EDIT_REVIEW count {count} " in result.stdout
            if args.configuration == "debug":
                assert "PASS search and single review while a disk review is paused" in result.stdout
                assert "PASS late draft invalidates metadata" in result.stdout
                if count >= 128:
                    assert "PASS same size and date, late edit retained" in result.stdout
            assert not reads and not confirmations
            assert requests == [(n, min(count, n + 1000)) for n in range(0, count, 1000)]
        elif mode == "empty":
            assert "PASS empty catalog" in result.stdout and not reads and requests == [(0, 0)]
        elif mode in ("boundaries", "boundaries-exfat"):
            assert "PASS mixed image ranges" in result.stdout and len(requests) == (count+999)//1000 and reads
            assert {n for n, *_ in reads} == {0, 1, 3, 4, 254, 255, 256, 257, 258, 260, 261}
        elif mode == "tree":
            assert "PASS mixed catalog" in result.stdout and len(requests) == 17
            assert ("Café/", 1) in subtree and reads == [("leaf", 0, 3)] and confirmations
        elif conflict:
            assert f"PASS protected verified copy {mode}" in result.stdout and reads and len(confirmations) >= 2
            assert len(requests) == 4
        elif mode == "normal":
            assert len(confirmations) >= 2 and reads
            assert f"PASS large catalog {count}" in result.stdout
            assert requests == [(n, min(count, n + 1000)) for n in range(0, count, 1000)], requests[:8]
            if args.mount:
                assert reads and "MOUNT attach=" in result.stdout
        else:
            assert f"PASS catalog refusal {mode}" in result.stdout and not reads
            if mode in ("cut", "cycle", "wrong-count"):
                assert len(requests) == 2, requests
            if mode == "limit":
                assert requests[-1] == (3000, 3057)
            if mode in ("cancel", "session"):
                assert 1 <= len(requests) < 4
        print(f"PASS S3 catalog mode={mode} delay={args.delay_ms} pages={len(requests)} reads={len(reads)}",
              flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--configuration", choices=("debug", "release"), default="release")
    parser.add_argument("--count", type=int, default=100000)
    parser.add_argument("--delay-ms", type=int, default=0)
    parser.add_argument("--dates", action="store_true")
    parser.add_argument("--distinct-dates", action="store_true")
    parser.add_argument("--mount", action="store_true")
    parser.add_argument("--ssd", action="store_true")
    parser.add_argument("--flat", action="store_true", help="keep a single directory instead of virtual groups")
    parser.add_argument("--idle", type=int, default=0, help="mounted idle interval in seconds")
    parser.add_argument("--skip-build", action="store_true")
    parser.add_argument("--faults", action="store_true")
    parser.add_argument("--tree", action="store_true", help="exercise empty, mixed and grouped trees and image ranges")
    parser.add_argument("--edit-search", action="store_true", help="search edited names after closing the S3 fixture")
    parser.add_argument("--repeat", type=int, default=1)
    options = parser.parse_args()
    if not 1024 <= options.count <= 1_000_000 or not 0 <= options.delay_ms <= 500:
        parser.error("use 1024 to 1000000 entries and 0 to 500 ms")
    if not 0 <= options.idle <= 300 or (options.idle and not options.mount):
        parser.error("use --mount with an idle interval up to 300 seconds")
    if not 1 <= options.repeat <= 30:
        parser.error("use 1 to 30 trials")
    if options.edit_search:
        if not options.mount or options.count > 200_000 or options.tree or options.faults:
            parser.error("use --edit-search with --mount and up to 200000 entries")
        for _ in range(options.repeat):
            trial(options, "edit-search")
    elif options.tree:
        for mode in ("empty", "boundaries-exfat", "boundaries", "tree"):
            trial(options, mode)
    elif options.faults:
        for fault in ["cut", "cycle", "collision", "duplicate", "wrong-count",
                      "limit", "unversioned", "session", "cancel", "changed", "wrong-etag", "wrong-size"]:
            trial(options, fault)
    else:
        for _ in range(options.repeat):
            trial(options, "normal")
