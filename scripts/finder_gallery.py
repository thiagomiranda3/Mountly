"""Compare two disposable exFAT volumes during indexing and manual Finder use."""
import argparse
from collections import Counter
from http.server import BaseHTTPRequestHandler
from loopback_server import ThreadingHTTPServer
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import threading
import time
from urllib.parse import parse_qs, urlsplit

from media_lab import covered, make_video

KINDS = ("png", "pdf", "txt", "bin")
ROOT_FILES = ("Image.png", "Page.pdf", "Readme.txt", "Video.mp4")
VARIANTS = ("Hidden", "Visible")


class Origin(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def respond(self, data, first=0, size=0):
        self.send_response(206 if size else 200)
        self.send_header("Content-Length", str(len(data)))
        if size:
            self.send_header("Content-Range", f"bytes {first}-{first + len(data)-1}/{size}")
            self.send_header("ETag", '"gallery-1"')
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(data)

    def page(self, query):
        fields = parse_qs(query)
        prefix = fields.get("prefix", [""])[0]
        parts = prefix.rstrip("/").split("/")
        if parts[0] not in VARIANTS or parts[1:] not in ([], ["Catalog"]):
            return self.send_error(400)
        folder = len(parts) > 1
        rows = self.server.count if folder else len(ROOT_FILES)
        offset = int(fields.get("continuation-token", ["0"])[0])
        page = min(1000, int(fields.get("max-keys", ["1000"])[0]))
        end = min(rows, offset + page)
        lines = ["<ListBucketResult>"]
        if not folder:
            lines.append(f"<CommonPrefixes><Prefix>{prefix}Catalog/</Prefix></CommonPrefixes>")
        for i in range(offset, end):
            name = f"{i:05d}.{KINDS[i%4]}" if folder else ROOT_FILES[i]
            length = self.server.assets[name.split(".")[-1]].stat().st_size
            lines.append(f"<Contents><Key>{prefix}{name}</Key><Size>{length}</Size>"
                         '<ETag>"gallery-1"</ETag></Contents>')
        if end < rows:
            lines.append(f"<IsTruncated>true</IsTruncated><NextContinuationToken>{end}</NextContinuationToken>")
        else:
            lines.append("<IsTruncated>false</IsTruncated>")
        lines.append("</ListBucketResult>")
        with self.server.lock:
            self.server.lists[parts[0]] += 1
        self.respond("".join(lines).encode())

    def do_GET(self):
        url = urlsplit(self.path)
        if url.path == "/mountly-gallery/":
            return self.page(url.query)
        fields = url.path.split("/")
        if len(fields) not in (4, 5) or fields[1] != "mountly-gallery" or fields[2] not in VARIANTS:
            return self.send_error(404)
        variant, filename = fields[2], fields[-1]
        if len(fields) == 5:
            item = re.fullmatch(r"(\d{5})\.(png|pdf|txt|bin)", filename)
            if fields[3] != "Catalog" or not item or int(item[1]) >= self.server.count or KINDS[int(item[1]) % 4] != item[2]:
                return self.send_error(404)
        elif filename not in ROOT_FILES:
            return self.send_error(404)
        interval = re.fullmatch(r"bytes=(\d+)-(\d+)", self.headers.get("Range", ""))
        if self.headers.get("If-Match") != '"gallery-1"' or not interval:
            return self.send_error(412)
        first, last = map(int, interval.groups())
        suffix = filename.split(".")[-1]
        asset = self.server.assets[suffix]
        length = asset.stat().st_size
        if not 0 <= first <= last < length:
            return self.send_error(416)
        with asset.open("rb") as file:
            data = os.pread(file.fileno(), last - first + 1, first)
        with self.server.lock:
            counter = self.server.hits[variant]
            counter["GET"] += 1
            counter[suffix] += len(data)
            if suffix == "mp4":
                self.server.video[variant].append([first, last + 1])
        self.respond(data, first, length)


def snapshot(server):
    with server.lock:
        return {v: {"list": server.lists[v], **server.hits[v]} for v in VARIANTS}


def verify_catalog(root, server):
    """After the listing TTL, verify real clients can still read pinned S3
    keys without a second walk through all pages. Never resolve outside Views."""
    paths = json.loads((root / "ready.json").read_text())
    for variant in VARIANTS:
        mount = Path(paths[variant])
        if (mount.parent != root / "Views" or not mount.name.startswith(variant + "-")
                or not mount.is_mount() or mount.is_symlink()):
            raise RuntimeError("Gallery is not mounted")
        files = [mount / name for name in ROOT_FILES]
        files.extend(mount / "Catalog" / f"{i:05d}.{KINDS[i%4]}"
                     for i in sorted({0, server.count//2, server.count-1}))
        started = time.monotonic()
        for source in files:
            with (server.assets[source.suffix[1:]]).open("rb") as local, source.open("rb") as remote:
                expected = local.read(16384)
                if remote.read(16384) != expected:
                    raise RuntimeError("Mounted sample differs from origin")
        print("PASS mounted samples", variant, len(files),
              "files", round(time.monotonic() - started, 4), "seconds", flush=True)
        if snapshot(server)[variant]["list"] != 1 + (server.count + 999)//1000:
            raise RuntimeError("Unexpected repeated catalog listing")


def run(root, args):
    movie = root / "sample.mp4"
    make_video(movie)
    subprocess.run(["ffmpeg", "-nostdin", "-loglevel", "error", "-i", movie,
                    "-frames:v", "1", root / "image.png"], check=True)
    (root / "sample.bin").write_bytes(bytes(range(256)) * 256)
    (root / "sample.txt").write_bytes(b"Mountly test data\n" * 27)
    with ThreadingHTTPServer(("127.0.0.1", 0), Origin) as server:
        server.count = args.count
        server.lock = threading.Lock()
        server.assets = {k: root / f"sample.{k}" for k in ("bin", "txt", "mp4")}
        server.assets.update(pdf=root / "page.pdf", png=root / "image.png")
        server.lists = Counter()
        server.hits = {v: Counter() for v in VARIANTS}
        server.video = {v: [] for v in VARIANTS}
        worker = threading.Thread(target=server.serve_forever, daemon=True)
        worker.start()
        env = dict(os.environ, MOUNTLY_GALLERY_ROOT=str(root), MOUNTLY_GALLERY_COUNT=str(args.count),
                   MOUNTLY_GALLERY_SECONDS=str(args.seconds), MOUNTLY_GALLERY_PORT=str(server.server_port))
        cmd = ["swift", "test", "--filter", "finderGallery", "-c", "release",
               "--scratch-path", ".build/media-rc", "-Xswiftc", "-DMOUNTLY_BENCH"]
        if args.skip_build:
            cmd.append("--skip-build")
        process = subprocess.Popen(cmd, env=env)
        started = time.monotonic()
        points = []
        ready = None
        checked = False
        try:
            while process.poll() is None:
                now = time.monotonic()
                if ready is None and (root / "ready.json").exists():
                    ready = now
                    print("GALLERY", root, (root / "ready.json").read_text(), flush=True)
                if ready is not None:
                    if args.probe and not checked and now - ready >= 17:
                        verify_catalog(root, server)
                        checked = True
                        now = time.monotonic()
                    sample = snapshot(server)
                    if not points or points[-1][1] != sample or now - ready - points[-1][0] >= 60:
                        points.append((round(now-ready, 3), sample))
                        print("TRAFFIC", *points[-1], flush=True)
                if now - started > 300 + args.seconds:
                    raise RuntimeError("Timed out")
                time.sleep(1)
            if process.returncode:
                raise RuntimeError("Swift gallery failed")
        finally:
            (root / "finish").touch()
            try:
                process.wait(timeout=60)
            finally:
                server.shutdown()
                worker.join()
        if args.probe and not checked:
            raise RuntimeError("Catalog probe did not run")
        totals = snapshot(server)
        report = {"samples": points, "totals": totals}
        for variant in VARIANTS:
            raw = json.loads((root / (variant + ".json")).read_text())
            delivered = raw.pop("video")
            received = server.video[variant]
            unique = covered(delivered)
            if covered(received + delivered) != covered(received):
                raise RuntimeError("Delivered video outside the requested ranges")
            raw["uniqueVideo"] = unique
            raw["extraVideo"] = covered(received) - unique
            raw["repeatVideo"] = totals[variant].get("mp4", 0) - covered(received)
            if raw["bytes"] != sum(totals[variant].get(k, 0) for k in (*KINDS, "mp4")):
                raise RuntimeError("Transfer counters differ")
            if raw["memory"] > raw["limit"]:
                raise RuntimeError("Memory budget exceeded")
            print("GALLERY result", variant, raw)
            report[variant] = raw
        if args.json:
            with open(args.json, "x") as output:
                json.dump(report, output)
        print("PASS matching origin and mount counters, both volumes ejected")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--count", default=12000, type=int, choices=range(1, 36001), metavar="1..36000")
    parser.add_argument("--seconds", default=1800, type=int, choices=range(10,7201), metavar="10..7200")
    parser.add_argument("--probe", action="store_true",
                        help="read mounted files after the catalog TTL and check for repeated lists")
    parser.add_argument("--skip-build", action="store_true")
    parser.add_argument("--json")
    args = parser.parse_args()
    if args.probe and args.seconds < 75:
        parser.error("--probe requires --seconds 75 or longer")
    root = Path(tempfile.mkdtemp(prefix="mountly-gallery-", dir="/private/tmp"))
    try:
        run(root, args)
    finally:
        if any(p.is_mount() for p in (root / "Views").glob("*")):
            print("Preserving mounted fixture", root)
        else:
            shutil.rmtree(root)


if __name__ == "__main__":
    main()
