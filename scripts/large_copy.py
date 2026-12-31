"""Exercise one large read from a disposable ranged S3 origin on loopback."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import http.client
import json
import os
from pathlib import Path
import random
import re
import shutil
import stat
import subprocess
import tempfile
import threading
import time
from urllib.parse import parse_qs, urlsplit
from http.server import BaseHTTPRequestHandler
from loopback_server import ThreadingHTTPServer

BLOCK = 1 << 20
SEED = random.Random(81173).randbytes(BLOCK)
CUT = (32 << 20) + 123


def block(number):
    # Each MiB has a distinct label. A swapped or repeated range is observable.
    return number.to_bytes(8, "big") + SEED[8:]


class FixtureServer(ThreadingHTTPServer):
    request_queue_size = 128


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
            fault = self.server.fault
            if fault:
                self.server.probes += 1
        if fault:
            if fault == "changed":
                self.send_error(412)
                return
            self.send_response(206)
            if fault != "missing":
                self.send_header("ETag", '"fixture-2"' if fault == "wrong" else '"fixture-1"')
            total = size + int(fault == "size")
            self.send_header("Content-Range", f"bytes {first}-{last}/{total}")
            self.send_header("Content-Length", str(last + 1 - first))
            self.send_header("Connection", "close")
            self.end_headers()
            length = last + 1 - first
            if fault in ("short", "tail"):
                # Headers match. Stop after the allocation, once with a
                # tiny body and once a single byte before completion.
                length = min(17, length - 1) if fault == "short" else length - 1
            try:
                self.wfile.write(b"X" * length)
            except (BrokenPipeError, ConnectionResetError):
                pass
            return
        with self.server.lock:
            if len(self.server.trace) < 4096:
                self.server.trace.append([round(time.monotonic() - self.server.started, 5), first, last + 1])
            self.server.calls += 1
            self.server.requested += last + 1 - first
            if self.server.calls <= 3:
                print("GET", first, last, "elapsed", round(time.monotonic()-self.server.started, 4), flush=True)
            if self.server.interrupt and first != (0 if self.server.calls == 1 else CUT):
                self.send_error(412)
                return
        self.send_response(206)
        self.send_header("ETag", '"fixture-1"')
        self.send_header("Content-Range", f"bytes {first}-{last}/{size}")
        self.send_header("Content-Length", str(last + 1 - first))
        if self.protocol_version != "HTTP/1.1" or self.server.interrupt:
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


def replay_bursts(root, server, process, faults, timeout):
    """Replay four simultaneous, adjacent 2 MiB disk reads against the loopback
    bridge. The order changes on every burst. Nothing touches Finder or a user mount."""
    deadline = time.monotonic() + timeout
    receipt = root / "burst.json"
    while not receipt.is_file():
        if process.poll() is not None:
            raise RuntimeError(f"Fixture quit before the first range: {process.returncode}")
        if time.monotonic() >= deadline:
            raise RuntimeError("Missing local fixture")
        time.sleep(.05)
    jobs = json.loads(receipt.read_text())
    width = 2 * BLOCK
    total = server.length
    if len(jobs) != server.volumes:
        raise RuntimeError("Missing fixture volume")
    for job in jobs:
        if not (0 < total == job["length"] <= 2**30 and job["offset"] > 0 and 0 < job["port"] < 65536
                and re.fullmatch(r"/[\da-f-]{36}/Mountly\.dmg", job["path"])):
            raise RuntimeError("Invalid fixture receipt")
    fd = os.open(root / "sample.bin", os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)

    def read_one(item, expected=206, *, partial=False):
        volume, pos = item
        job = jobs[volume]
        length = min(total - pos, width if expected == 206 or partial else 4096)
        conn = http.client.HTTPConnection("127.0.0.1", port=job["port"], timeout=30)
        try:
            first = job["offset"] + pos
            last = first + length - 1
            conn.request("GET", job["path"], headers={"Range": f"bytes={first}-{last}"})
            reply = conn.getresponse()
            if reply.status != expected:
                raise RuntimeError(f"Range at {pos}: HTTP {reply.status}, expected {expected}")
            if expected != 206:
                if reply.read(1):
                    raise RuntimeError("Bridge exposed bytes after a version error")
                return
            if (not reply.getheader("Content-Range", "").startswith(f"bytes {first}-{last}/")
                    or int(reply.getheader("Content-Length", 0)) != length):
                raise RuntimeError(f"Invalid response extent at {pos}")
            payload = reply.read(length + 1)
            if len(payload) != length:
                raise RuntimeError(f"Incomplete transfer at {pos}")
            if volume == 0:
                if os.pwrite(fd, payload, pos) != length:
                    raise RuntimeError("Incomplete fixture write")
            else:
                view = memoryview(payload)
                for i in range(0, length, BLOCK):
                    if view[i:i+BLOCK] != block((pos+i)//BLOCK)[:length-i]:
                        raise RuntimeError(f"Volume {volume} differs at {pos+i}")
        finally:
            conn.close()

    try:
        begin = time.monotonic()
        # Finder can schedule any of these connections first.
        order = random.Random(3745)
        with ThreadPoolExecutor(max_workers=4 * len(jobs)) as pool:
            for low in range(0, total, width * 4):
                if low == width * 4 and faults:
                    try:
                        cases = ("short", "tail", "changed", "wrong", "missing", "size")
                        for case in cases:
                            with server.lock:
                                server.fault = case
                            read_one((0, low), 412 if case == "changed" else 502,
                                     partial=case in ("short", "tail"))
                    finally:
                        with server.lock:
                            server.fault = None
                    if server.probes != len(cases):
                        raise RuntimeError("Expected one conditional GET per rejected range")
                    print("PASS truncated bodies near the start and end exposed no bytes")
                    print("PASS changed, mismatched or missing tag and wrong size exposed no bytes")
                requests = [(i, pos) for i in range(len(jobs))
                            for pos in range(low, min(total, low + width * 4), width)]
                order.shuffle(requests)
                list(pool.map(read_one, requests))
        print("BURST all ranges", round(time.monotonic() - begin, 4), "seconds", flush=True)
    finally:
        os.close(fd)
        (root / "finish").touch(exist_ok=True)


def finder_done(folder, server, stop):
    """Allow Finder to finish both pasted files before detaching. Seeing
    the final logical size is insufficient when Finder preallocates space.
    Independent verification always reads both files after ejection."""
    length = server.length
    offset = max(0, length - min(length % BLOCK or BLOCK, 4096))
    tail = block(offset // BLOCK)[offset % BLOCK:offset % BLOCK + length - offset]
    targets = [folder / label / "sample.bin" for label in ("Cold", "Warm")]
    prefix = block(0)[:min(32, length)]
    appeared = set()
    starts = {}
    ends = {}
    stable = None
    source = None
    while not stop.wait(0.1):
        if source is None:
            mounted = [p for p in folder.glob("Large-*") if p.is_mount()]
            if mounted:
                source = mounted[0]
                print("FINDER source", source, "destinations", folder, "Cold, Warm", flush=True)
        ready = True
        for path in targets:
            label = path.parent.name
            try:
                info = path.lstat()
                if not stat.S_ISREG(info.st_mode) or info.st_size != length:
                    ready = False
                if label not in appeared:
                    appeared.add(label)
                    print("FINDER destination appeared", label, "elapsed",
                          round(time.monotonic() - server.started, 3), "origin", server.sent, flush=True)
                fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
                try:
                    if not stat.S_ISREG(os.fstat(fd).st_mode):
                        ready = False
                        continue
                    if label not in starts and os.pread(fd, 32, 0) == prefix:
                        starts[label] = time.monotonic()
                        print("FINDER first visible bytes", label, "origin", server.sent,
                              "elapsed", round(starts[label] - server.started, 3), flush=True)
                    if info.st_size != length or os.pread(fd, len(tail), offset) != tail:
                        ready = False
                        continue
                    if label not in ends and label in starts:
                        ends[label] = time.monotonic()
                        print("FINDER tail present", label, "origin", server.sent,
                              "seconds from first", round(ends[label] - starts[label], 3), flush=True)
                finally:
                    os.close(fd)
            except OSError:
                ready = False
        if ready and len(ends) == 2:
            if stable is None:
                stable = time.monotonic()
            elif time.monotonic() - stable > 5:
                (folder / "finish").touch(exist_ok=False)
                return
        else:
            stable = None


def verify(target, length):
    if target.is_symlink() or not target.is_file() or target.stat().st_size != length:
        raise RuntimeError("Unexpected destination file")
    start = time.monotonic()
    with target.open("rb") as local:
        for pos in range(0, length, BLOCK):
            if local.read(BLOCK) != block(pos // BLOCK)[:length-pos]:
                raise RuntimeError(f"Destination differs at block {pos // BLOCK}")
        if local.read(1):
            raise RuntimeError("Destination grew")
    print("PASS independent verification", length, "bytes", round(time.monotonic()-start, 2), "s",
          flush=True)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--bytes", type=int, default=128 << 20)
    method = parser.add_mutually_exclusive_group()
    method.add_argument("--bursts", action="store_true",
                        help="replay groups of four 2 MiB reads through the local image")
    method.add_argument("--mounted", action="store_true")
    method.add_argument("--finder", action="store_true",
                        help="wait for real Finder copies to Cold and Warm before verifying both")
    parser.add_argument("--json", help="write summary and the first 4096 request ranges to a new file")
    parser.add_argument("--release", action="store_true", help="build the optimized test executable")
    parser.add_argument("--skip-build", action="store_true")
    parser.add_argument("--ahead", type=int, choices=[0, 64, 256, 512, 1024, 2048, 4096], default=512)
    parser.add_argument("--delay-ms", type=int, default=0, choices=range(0, 501), metavar="0..500")
    parser.add_argument("--volumes", type=int, choices=range(1, 25), default=1, metavar="1..24")
    parser.add_argument("--pressure", choices=("normal", "warning", "critical"), default="normal")
    parser.add_argument("--faults", action="store_true",
                        help="reject interrupted versions during a burst replay")
    parser.add_argument("--catalog", action="store_true",
                        help="add 24 folders, truncate the first continuation, then remount")
    args = parser.parse_args()
    if args.bursts and (args.bytes > (1 << 30) or args.catalog):
        parser.error("bursts supports one file up to 1 GiB")
    if not args.bursts and (args.volumes != 1 or args.pressure != "normal"):
        parser.error("--volumes and --pressure require --bursts")
    if args.faults and (not args.bursts or args.bytes <= 8 << 20):
        parser.error("--faults requires --bursts and more than 8 MiB")
    if args.finder or args.bursts:
        args.mounted = True
    if args.catalog and not args.mounted:
        parser.error("--catalog requires --mounted")
    if not (0 if args.mounted else CUT) < args.bytes <= 50_000_000_000:
        parser.error("choose up to 50 GB, more than 33 MiB for the interruption test")
    work = tempfile.mkdtemp(prefix="mountly-copy-", dir="/private/tmp" if args.finder else None)
    root = Path(work)
    success = False
    try:
        if shutil.disk_usage(work).free < args.bytes * (2 if args.finder else 1) + (12 << 30):
            raise RuntimeError("Not enough free space for the trial and reserve")
        with FixtureServer(("127.0.0.1", 0), Origin) as server:
            server.volumes = args.volumes
            server.trace = []
            server.fault = None
            server.probes = 0
            server.length = args.bytes
            server.lock = threading.Lock()
            server.started = time.monotonic()
            monitor = None
            stop = threading.Event()
            if args.finder:
                for name in ("Cold", "Warm"):
                    (root / name).mkdir(mode=0o700)
                monitor = threading.Thread(target=finder_done, args=(root, server, stop), daemon=True)
                monitor.start()
            server.delay = args.delay_ms / 1000
            server.catalog = server.cut_listing = args.catalog
            server.lists = 0
            server.calls = server.sent = server.requested = 0
            server.interrupt = not args.mounted
            worker = threading.Thread(target=server.serve_forever, daemon=True)
            worker.start()
            try:
                env = dict(os.environ, MOUNTLY_LARGE_ROOT=work,
                           MOUNTLY_TRACE_DISK="1" if args.json else "0",
                           MOUNTLY_LARGE_FAULTS="1" if args.faults else "0",
                           MOUNTLY_LARGE_VOLUMES=str(args.volumes), MOUNTLY_LARGE_PRESSURE=args.pressure,
                           MOUNTLY_LARGE_CATALOG="1" if args.catalog else "0",
                           MOUNTLY_LARGE_PORT=str(server.server_port), MOUNTLY_LARGE_AHEAD=str(args.ahead),
                           MOUNTLY_LARGE_MODE="burst" if args.bursts else "finder" if args.finder else "disk" if args.mounted else "verified")
                command = ["swift", "test", "--filter", "largeCopyTrial"]
                if args.release:
                    command.extend(["-c", "release", "--scratch-path", ".build/native-rc",
                                    "-Xswiftc", "-DMOUNTLY_BENCH"])
                if args.skip_build:
                    command.append("--skip-build")
                if args.bursts:
                    process = subprocess.Popen(command, env=env)
                    try:
                        replay_bursts(root, server, process, args.faults, timeout=180)
                    finally:
                        (root / "finish").touch(exist_ok=True)
                        process.wait(timeout=60)
                    if process.returncode:
                        raise RuntimeError("Bridge fixture failed")
                else:
                    subprocess.run(command, env=env, check=True)
            finally:
                stop.set()
                if monitor:
                    monitor.join(timeout=3)
                server.shutdown()
                worker.join()
        if args.catalog:
            if server.cut_listing or server.lists < 51:
                raise RuntimeError("Missed interrupted listing or incomplete remount")
            print("PASS interrupted catalog recovery", server.lists, "pages")
        if args.bursts:
            expected = args.bytes * args.volumes
            if server.sent != expected or server.requested != expected or server.lists != args.volumes:
                raise RuntimeError(f"Repeated transfer or catalog: {server.sent} bytes, {server.lists} lists")
            print("PASS one listing per volume, zero repeated bytes, zero gaps")
        if server.interrupt and (server.calls != 2 or server.sent != args.bytes):
            raise RuntimeError("Unexpected resume or extra bytes")
        if any(p.is_mount() for p in root.glob("Large-*")):
            raise RuntimeError("Fixture is still mounted")
        for name in (("Cold", "Warm") if args.finder else ("",)):
            verify(root / name / "sample.bin", args.bytes)
        if args.json:
            trace = root / "ranges.json"
            disk = json.loads(trace.read_text()) if trace.exists() else None
            with open(args.json, "x") as report:
                json.dump(dict(length=args.bytes, requests=server.calls, bytes=server.sent,
                               lists=server.lists, disk=disk, trace=server.trace, delay=args.delay_ms), report)
        print("PASS origin", server.calls, "GETs", server.sent, "content bytes")
        success = True
    finally:
        entries = list(root.glob("Large-*"))
        if args.finder:
            entries.extend(p for p in root.iterdir() if p.name not in ("Cold", "Warm", "finish", "ranges.json", ".DS_Store"))
            entries.extend(p for p in root.glob("*/*") if p.name not in ("sample.bin", ".DS_Store"))
        if entries or (args.finder and not success):
            print("Preserved test directory", root)
        else:
            shutil.rmtree(root)


if __name__ == "__main__":
    main()
