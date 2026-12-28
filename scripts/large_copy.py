"""Exercise one large read from a disposable ranged S3 origin on loopback."""
import argparse
import os
from pathlib import Path
import random
import re
import shutil
import subprocess
import tempfile
import threading
import time
from urllib.parse import parse_qs, urlsplit
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

BLOCK = 1 << 20
SEED = random.Random(81173).randbytes(BLOCK)
CUT = (32 << 20) + 123


def block(number):
    # Each MiB has a distinct label. A swapped or repeated range is observable.
    return number.to_bytes(8, "big") + SEED[8:]


class Origin(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def listing(self, size):
        query = parse_qs(urlsplit(self.path).query)
        prefix = query.get("prefix", [""])[0]
        second = query.get("continuation-token", [""])[0] == "second"
        self.server.lists += 1
        if not prefix:
            items = (f'<Contents><Key>sample.bin</Key><Size>{size}</Size>'
                     '<ETag>"fixture-1"</ETag></Contents>')
            if self.server.catalog:
                items += "".join(f'<CommonPrefixes><Prefix>part-{i:02d}/</Prefix></CommonPrefixes>'
                                 for i in range(24))
        elif self.server.catalog and re.fullmatch(r"part-(?:[01][0-9]|2[0-3])/", prefix):
            start = 256 if second else 0
            items = "".join(f'<Contents><Key>{prefix}{i:03d}.txt</Key><Size>0</Size>'
                            f'<ETag>"item-{i}"</ETag></Contents>' for i in range(start, start+256))
        else:
            self.send_error(400)
            return
        more = ('<IsTruncated>true</IsTruncated><NextContinuationToken>second</NextContinuationToken>'
                if prefix and not second else '<IsTruncated>false</IsTruncated>')
        data = f'<ListBucketResult>{more}{items}</ListBucketResult>'.encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        if second and self.server.cut_listing:
            self.server.cut_listing = False
            data = data[:len(data)//2]
        self.wfile.write(data)

    def do_GET(self):
        size = self.server.length
        if self.server.delay:
            time.sleep(self.server.delay)
        if self.path.startswith("/large-copy/?"):
            return self.listing(size)
        match = re.fullmatch(r"bytes=(\d+)-(\d+)", self.headers.get("Range", ""))
        if self.path != "/large-copy/sample.bin" or not match:
            self.send_error(400)
            return
        first, last = map(int, match.groups())
        if not 0 <= first <= last < size or self.headers.get("If-Match") != '"fixture-1"':
            self.send_error(412)
            return
        with self.server.lock:
            self.server.calls += 1
            self.server.requested += last + 1 - first
            if self.server.calls <= 3:
                print("GET", first, last, flush=True)
            if self.server.interrupt and first != (0 if self.server.calls == 1 else CUT):
                self.send_error(412)
                return
        self.send_response(206)
        self.send_header("ETag", '"fixture-1"')
        self.send_header("Content-Range", f"bytes {first}-{last}/{size}")
        self.send_header("Content-Length", str(last + 1 - first))
        self.send_header("Connection", "close")
        self.end_headers()
        stop = CUT if self.server.interrupt and first == 0 else last + 1
        pos = first
        while pos < stop:
            number, offset = divmod(pos, BLOCK)
            length = min(stop - pos, BLOCK - offset)
            self.wfile.write(memoryview(block(number))[offset:offset + length])
            pos += length
        with self.server.lock:
            self.server.sent += pos - first


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--bytes", type=int, default=128 << 20)
    parser.add_argument("--mounted", action="store_true")
    parser.add_argument("--ahead", type=int, choices=[0, 64, 256, 512, 1024, 2048, 4096], default=512)
    parser.add_argument("--delay-ms", type=int, default=0, choices=range(0, 501), metavar="0..500")
    parser.add_argument("--catalog", action="store_true",
                        help="add 24 folders, truncate the first continuation, then remount")
    args = parser.parse_args()
    if args.catalog and not args.mounted:
        parser.error("--catalog requires --mounted")
    if not CUT < args.bytes <= 50_000_000_000:
        parser.error("choose more than 33 MiB and at most 50 GB")
    with tempfile.TemporaryDirectory(prefix="mountly-copy-") as work:
        if shutil.disk_usage(work).free < args.bytes + (12 << 30):
            raise RuntimeError("Not enough free space for the trial and reserve")
        with ThreadingHTTPServer(("127.0.0.1", 0), Origin) as server:
            server.lock = threading.Lock()
            server.length = args.bytes
            server.delay = args.delay_ms / 1000
            server.catalog = server.cut_listing = args.catalog
            server.lists = 0
            server.calls = server.sent = server.requested = 0
            server.interrupt = not args.mounted
            worker = threading.Thread(target=server.serve_forever, daemon=True)
            worker.start()
            try:
                env = dict(os.environ, MOUNTLY_LARGE_ROOT=work,
                           MOUNTLY_LARGE_CATALOG="1" if args.catalog else "0",
                           MOUNTLY_LARGE_PORT=str(server.server_port), MOUNTLY_LARGE_AHEAD=str(args.ahead),
                           MOUNTLY_LARGE_MODE="disk" if args.mounted else "verified")
                subprocess.run(["swift", "test", "--filter", "largeCopyTrial"], env=env, check=True)
            finally:
                server.shutdown()
                worker.join()
        if args.catalog:
            if server.cut_listing or server.lists < 51:
                raise RuntimeError("Missed interrupted listing or incomplete remount")
            print("PASS interrupted catalog recovery", server.lists, "pages")
        target = Path(work) / "sample.bin"
        if target.stat().st_size != args.bytes:
            raise RuntimeError("Unexpected destination size")
        if server.interrupt and (server.calls != 2 or server.sent != args.bytes):
            raise RuntimeError("Unexpected resume or extra bytes")
        start = time.monotonic()
        with target.open("rb") as local:
            for pos in range(0, args.bytes, BLOCK):
                if local.read(BLOCK) != block(pos // BLOCK)[:args.bytes-pos]:
                    raise RuntimeError(f"Destination differs at block {pos // BLOCK}")
        print("PASS independent verification", args.bytes, "bytes", server.calls,
              "GETs", server.sent, "content bytes", round(time.monotonic()-start, 2), "s")


if __name__ == "__main__":
    main()
