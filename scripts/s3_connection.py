#!/usr/bin/env python3
"""Measure the old editor path and a one-page probe against loopback only."""

from argparse import ArgumentParser
from collections import Counter
from http.server import BaseHTTPRequestHandler
from loopback_server import ThreadingHTTPServer
import os
import socket
import subprocess
from pathlib import Path
import tempfile
import threading
import time
from urllib.parse import parse_qs, urlsplit
from xml.sax.saxutils import escape


def main():
    parser = ArgumentParser()
    parser.add_argument("--count", type=int, default=20000)
    parser.add_argument("--delay-ms", type=int, default=12)
    parser.add_argument("--skip-build", action="store_true")
    parser.add_argument("--configuration", choices=["debug", "release"], default="debug")
    args = parser.parse_args()
    assert 2000 <= args.count <= 150000 and 0 <= args.delay_ms <= 500
    requests = []
    stats = Counter()
    errors = []
    closed = threading.Event()
    prefix = "Café & Cia/100% + teste/"

    class Server(ThreadingHTTPServer):
        def handle_error(self, request, client_address):
            super().handle_error(request, client_address)
            errors.append("server error")

    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *args):
            pass

        def reject(self):
            errors.append("unexpected request")
            self.send_error(400)

        do_HEAD = do_PUT = do_POST = do_DELETE = do_PATCH = reject

        def do_GET(self):
            url = urlsplit(self.path)
            q = parse_qs(url.query, keep_blank_values=True)
            bucket = url.path.strip("/")
            group = bucket.removeprefix("probe-")
            size = int(q.get("max-keys", ["1000"])[0])
            start = int(q.get("continuation-token", ["0"])[0])
            expected = "" if group == "empty" else prefix
            requests.append((group, start, size))
            if (
                not bucket.startswith("probe-")
                or q.get("prefix") != [expected]
                or q.get("delimiter") != ["/"]
                or q.get("list-type") != ["2"]
                or not 1 <= size <= 1000
                or self.headers.get("Range")
                or self.headers.get("Content-Length") not in (None, "0")
                or len(requests) > args.count // 1000 + 50
            ):
                return self.reject()
            if group in ("isolation", "cancel") and size == 1000:
                if start != 0:
                    return self.reject()
            elif group == "baseline":
                if size != 1000 or start % 1000 or start >= args.count:
                    return self.reject()
            elif size != 1 or start != 0:
                return self.reject()
            if group in ("baseline", "check"):
                time.sleep(args.delay_ms / 1000)
            if group == "cancel" and size == 1:
                self.server.marker.touch(exist_ok=False)
                self.connection.settimeout(5)
                try:
                    if self.connection.recv(1):
                        return self.reject()
                except ConnectionResetError:
                    pass
                self.close_connection = True
                closed.set()
                return
            if group in ("forbidden", "redirect", "missing"):
                self.send_response({"forbidden": 403, "missing": 404, "redirect": 301}[group])
                if group == "redirect":
                    self.send_header("Location", "/redirect-must-not-run")
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            if group == "wrong-name":
                bucket = "different"
            echo = escape(expected if group != "wrong-prefix" else "other/")
            end = min(args.count, start + size)
            if group not in ("baseline", "check"):
                end = (
                    0 if group in ("empty", "no-items", "wrong-name", "wrong-prefix", "huge") else 1
                )
            if group == "excess":
                end = 2
            more = end < args.count and group in ("baseline", "check", "no-cursor")
            rows = []
            for i in range(start, end):
                path = escape(expected) + f"item-{i:08}.txt"
                if group in ("isolation", "cancel") and size == 1000:
                    path = escape(expected) + "fresh.txt"
                rows.append(
                    f'<Contents><Key>{path}</Key><Size>8</Size><ETag>"v1"</ETag></Contents>'
                )
            if group == "marker":
                rows = [f"<Contents><Key>{echo}</Key><Size>0</Size></Contents>"]
            if group == "folder":
                rows = [f"<CommonPrefixes><Prefix>{echo}Child/</Prefix></CommonPrefixes>"]
            more_token = f"<NextContinuationToken>{end}</NextContinuationToken>" if more else ""
            if group == "big-token":
                more = True
                more_token = "<NextContinuationToken>" + "a" * 8193 + "</NextContinuationToken>"
            if group == "no-cursor":
                more_token = ""
            padding = " " * (96 << 10) if group == "huge" else ""
            payload = (
                f"<ListBucketResult><Name>{bucket}</Name><Prefix>{echo}</Prefix>"
                f"<IsTruncated>{str(more).lower()}</IsTruncated>"
                f"<MaxKeys>{size}</MaxKeys><KeyCount>{len(rows)}</KeyCount>"
                f"{''.join(rows)}{more_token}{padding}</ListBucketResult>"
            ).encode()
            stats[group] += len(payload)
            try:
                self.send_response(206 if group == "partial" else 200)
                self.send_header("Content-Length", str(len(payload)))
                if group in ("huge", "cut", "range", "partial"):
                    # Refusing an oversized body can reset the socket. Do
                    # not wait for another HTTP request on that connection.
                    self.send_header("Connection", "close")
                if group == "range":
                    self.send_header("Content-Range", f"bytes 0-{len(payload)-1}/{len(payload)+12}")
                self.end_headers()
                if group == "cut":
                    self.wfile.write(payload[: len(payload) // 2])
                    self.connection.shutdown(socket.SHUT_RDWR)
                    self.close_connection = True
                else:
                    self.wfile.write(payload)
            except (ConnectionResetError, BrokenPipeError):
                pass

    with tempfile.TemporaryDirectory() as folder, Server(("127.0.0.1", 0), Handler) as httpd:
        httpd.marker = Path(folder) / "started"
        worker = threading.Thread(target=httpd.serve_forever, daemon=True)
        worker.start()
        try:
            env = {
                **os.environ,
                "MOUNTLY_S3_PROBE_PORT": str(httpd.server_port),
                "MOUNTLY_S3_PROBE_COUNT": str(args.count),
                "MOUNTLY_S3_CANCEL_SIGNAL": str(httpd.marker),
            }
            cmd = ["swift", "test", "-c", args.configuration]
            if args.skip_build:
                cmd.append("--skip-build")
            result = subprocess.run(
                cmd + ["--filter", "s3EditorProbeRoundTrip"],
                env=env,
                text=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                timeout=450,
            )
            print(result.stdout, flush=True)
            result.check_returncode()
        finally:
            httpd.shutdown()
            worker.join()
    assert not errors, errors
    assert closed.wait(2), "cancelled request kept its socket open"
    expected = (
        "check",
        "empty",
        "marker",
        "no-items",
        "folder",
        "wrong-name",
        "wrong-prefix",
        "excess",
        "huge",
        "cut",
        "range",
        "partial",
        "big-token",
        "no-cursor",
        "forbidden",
        "redirect",
        "missing",
        "cancel",
        "isolation",
    )
    assert Counter(g for g, _, n in requests if n == 1) == Counter(expected)
    assert [(i, n) for g, i, n in requests if g == "baseline"] == [
        (i, 1000) for i in range(0, args.count, 1000)
    ]
    assert [(i, n) for g, i, n in requests if g == "check"] == [(0, 1)]
    for group in ("cancel", "isolation"):
        assert [(i, n) for g, i, n in requests if g == group] == [(0, 1), (0, 1000)]
    assert "PASS S3 editor" in result.stdout
    print(
        f"PASS read-only S3 editor comparison, {args.count} objects, {args.delay_ms} ms per LIST, "
        f"{(args.count+999)//1000} requests/{stats['baseline']} B vs 1 request/{stats['check']} B",
        flush=True,
    )


if __name__ == "__main__":
    main()
