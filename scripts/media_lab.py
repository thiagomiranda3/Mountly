"""Measure the ranges actually consumed through a hidden macOS exFAT mount."""
import argparse
import json
from http.server import BaseHTTPRequestHandler
from loopback_server import ThreadingHTTPServer
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import threading
import time
import uuid

MODES = ("cancel", "play", "quicklook", "scan", "seek")


def covered(ranges):
    total = end = 0
    for low, high in sorted(ranges):
        assert 0 <= low < high
        total += max(0, high - max(low, end))
        end = max(end, high)
    return total


class VideoOrigin(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        prefix = "/mountly-media/"
        tag = '"clip-1"'
        length = self.server.size
        if self.path.startswith(prefix + "?"):
            entries = "".join(
                f"<Contents><Key>{name}</Key><Size>{length}</Size><ETag>{tag}</ETag></Contents>"
                for name in self.server.names)
            body = ("<ListBucketResult>" + entries +
                    "<IsTruncated>false</IsTruncated></ListBucketResult>").encode()
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        name = self.path.removeprefix(prefix)
        match = re.fullmatch(r"bytes=(\d+)-(\d+)", self.headers.get("Range", ""))
        if name not in self.server.names or not match or self.headers.get("If-Match") != tag:
            self.send_error(412)
            return
        key = self.server.names[name]
        low, high = map(int, match.groups())
        if not 0 <= low <= high < length:
            self.send_error(416)
            return
        with self.server.lock:
            first = not self.server.ranges[key]
            self.server.ranges[key].append([low, high + 1])
        if first and key.endswith("-cancel"):
            (self.server.folder / (key + ".started")).touch()
            time.sleep(0.3)
        if self.server.delay:
            time.sleep(self.server.delay)
        data = os.pread(self.server.video, high + 1 - low, low)
        self.send_response(206)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Content-Range", f"bytes {low}-{high}/{length}")
        self.send_header("ETag", tag)
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(data)


def make_video(video):
    # Fixed synthetic motion. No library, screenshots, personal video or audio.
    subprocess.run([
        "ffmpeg", "-nostdin", "-loglevel", "error", "-f", "lavfi", "-i",
        "testsrc2=size=1280x720:rate=24:duration=36", "-an", "-threads", "1",
        "-c:v", "libx264", "-preset", "veryfast", "-pix_fmt", "yuv420p", "-g", "24",
        "-b:v", "12M", "-maxrate", "12M", "-bufsize", "12M", "-movflags", "+faststart", video,
    ], check=True)


def trial(folder, args):
    video = folder / "sample.mp4"
    make_video(video)
    names = {f"{ahead}-{mode}": uuid.uuid4().hex + ".mp4"
             for ahead in args.ahead for mode in args.modes}
    (folder / "files.json").write_text(json.dumps(names))
    with video.open("rb") as file, ThreadingHTTPServer(("127.0.0.1", 0), VideoOrigin) as server:
        server.size = video.stat().st_size
        server.names = {v: k for k, v in names.items()}
        server.ranges = {key: [] for key in names}
        server.video = file.fileno()
        server.folder = folder
        server.delay = args.delay_ms / 1000
        server.lock = threading.Lock()
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            env = dict(os.environ, MOUNTLY_MEDIA_ROOT=str(folder), MOUNTLY_MEDIA_PORT=str(server.server_port))
            command = ["swift", "test", "--filter", "mediaTrial"]
            if args.release:
                command += ["-c", "release", "--scratch-path", ".build/media-rc", "-Xswiftc", "-DMOUNTLY_BENCH"]
            if args.skip_build:
                command.append("--skip-build")
            subprocess.run(command, env=env, check=True, timeout=420)
        finally:
            server.shutdown()
            thread.join()
    print("MEDIA file bytes", server.size, "GET latency ms", args.delay_ms)
    results = {}
    for key in sorted(names):
        report = json.loads((folder / (key + ".json")).read_text())
        ranges = server.ranges[key]
        requested = report.pop("ranges")
        total = sum(high - low for low, high in ranges)
        assert ranges and requested, (key, "no ranges")
        missing = covered(requested + ranges) - covered(ranges)
        assert missing == 0, (key, "unserved bytes", missing)
        assert total == report["bytes"], (key, total, report["bytes"])
        useful = covered(requested)
        extra = covered(ranges) - useful
        duplicate = total - covered(ranges)
        report.update(gets=len(ranges), useful=useful, extra=extra, repeated=duplicate,
                      seconds=round(report["seconds"], 4), fileBytes=server.size,
                      requests=len(requested), MiBps=None if key.endswith("-cancel") else round(useful / report["seconds"] / (1 << 20), 2))
        print("MEDIA", key, json.dumps(report, separators=(",", ":")))
        results[key] = dict(report, demand=requested, origin=ranges)
    if args.json:
        with open(args.json, "x") as output:
            json.dump(results, output)
    print("PASS Quick Look and AVFoundation media cases", len(names))


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--modes", nargs="+", default=MODES, choices=MODES)
    parser.add_argument("--ahead", type=int, nargs="+", choices=(0, 64, 256, 512, 4096), default=(512, 0))
    parser.add_argument("--delay-ms", type=int, choices=range(0, 101), default=10, metavar="0..100")
    parser.add_argument("--json", help="save measured ranges and aggregate metrics to a new file")
    parser.add_argument("--release", action="store_true")
    parser.add_argument("--skip-build", action="store_true")
    args = parser.parse_args()
    work = Path(tempfile.mkdtemp(prefix="mountly-media-"))
    try:
        trial(work, args)
    finally:
        if any(p.is_mount() for p in (work / "Views").glob("*")):
            print("Preserved mounted media fixture at", work)
        else:
            shutil.rmtree(work)


if __name__ == "__main__":
    main()
