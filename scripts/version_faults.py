"""Controlled interruptions for the disposable two-process version laboratory."""
import contextlib
import http.client
import json
import re
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import sqlite3
import subprocess
import sys
import threading

EXITS = ("exit-before", "exit-after")
CUTS = ("cut-request", "lose-reply")
FAULTS = (*EXITS, *CUTS, "pause", "tiny")


def positions(rng, steps):
    if steps < len(FAULTS):
        raise ValueError("Need at least six steps to cover all faults")
    size = min(8, max(1, steps // 100)) * len(FAULTS)
    return dict(zip(rng.sample(range(steps), size), list(FAULTS) * (size // len(FAULTS))))


@contextlib.contextmanager
def tiny_volume(base):
    """An actual small volume triggers the app's preflight without filling the host."""
    image = base / "capacity.dmg"
    point = base / "tiny"
    point.mkdir()
    subprocess.run(["hdiutil", "create", "-size", "48m", "-volname", "MountlyLabCapacity",
                    "-fs", "HFS+", image], check=True)
    subprocess.run(["diskutil", "image", "attach", "--mountOptions", "nobrowse",
                    "--mountPoint", point, image], check=True)
    try:
        assert point.is_mount() and point.stat().st_dev != base.stat().st_dev
        yield point
    finally:
        subprocess.run(["diskutil", "eject", point], check=True)
        assert not point.is_mount()


class ControlledResponse(BaseHTTPRequestHandler):
    """Pass through one disposable bucket, closing the socket before or after PUT."""
    def log_message(self, *args):
        pass

    def forward(self):
        if not self.path.startswith("/mountly-version-lab/") or self.headers.get("Transfer-Encoding"):
            self.send_error(400)
            return
        length = int(self.headers.get("Content-Length", "0"))
        if not 0 <= length < 65536:
            self.send_error(400)
            return
        body = self.rfile.read(length)
        step = None
        if self.command == "PUT":
            config = (self.server.root / "cut.json").read_text()
            step = json.loads(config)
            assert self.path.split("?")[0] == "/mountly-version-lab/" + step["source"]
            assert step["mode"] in CUTS
            marker = self.server.root / f"closed-{step['index']}"
            if marker.exists():
                (self.server.root / "duplicate-put").touch()
                self.send_error(409)
                return
            if step["mode"] == "cut-request":
                marker.write_text("not forwarded")
                self.close_connection = True
                return
        backend = http.client.HTTPConnection("127.0.0.1", self.server.backend_port, timeout=10)
        try:
            headers = dict(self.headers.items())
            headers["Connection"] = "close"
            if self.server.duplicate:
                headers["Accept-Encoding"] = "identity"
            backend.request(self.command, self.path, body or None, headers)
            reply = backend.getresponse()
            data = reply.read()
            if self.server.duplicate:
                assert reply.status == 200 and b"<IsTruncated>false</IsTruncated>" in data
                data, count = re.subn(rb"(<Contents>.*?</Contents>)", rb"\1\1", data,
                                      count=1, flags=re.S)
                assert count == 1, "Expected a nonempty page"
                data, count = re.subn(
                    rb"<KeyCount>\d+</KeyCount>",
                    b"<KeyCount>%d</KeyCount>" % data.count(b"<Contents>"), data)
                assert count == 1
            if step is not None:
                assert reply.status == 200
                marker.write_text("accepted")
                self.close_connection = True
                return
            self.send_response_only(reply.status)
            for name, value in reply.getheaders():
                if name.lower() not in ("connection", "transfer-encoding", "content-length"):
                    self.send_header(name, value)
            size = reply.getheader("Content-Length") if self.command == "HEAD" else len(data)
            self.send_header("Content-Length", str(size or 0))
            self.send_header("Connection", "close")
            self.end_headers()
            if data:
                self.wfile.write(data)
        finally:
            backend.close()

    do_GET = do_HEAD = do_PUT = forward

    def parse_request(self):
        if not super().parse_request():
            return False
        if self.server.duplicate:
            self.server.requests.append(self.command)
            if (self.command != "GET" or "list-type=2" not in self.path
                    or self.headers.get("Content-Length", "0") != "0"):
                self.send_error(400)
                return False
        return True


@contextlib.contextmanager
def environments(env, *, duplicate=False):
    root = Path(env["MOUNTLY_LAB_PLAN"]).parent
    volume = contextlib.nullcontext(None) if duplicate else tiny_volume(root)
    with volume as point, ThreadingHTTPServer(("127.0.0.1", 0), ControlledResponse) as server:
        server.backend_port = int(env["MOUNTLY_TEST_PORTS"].split(",")[3])
        server.root = root
        server.duplicate = duplicate
        server.requests = []
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            settings = dict(env, MOUNTLY_LAB_PORT=str(server.server_port))
            if point is not None:
                settings.update(MOUNTLY_LAB_VOLUME=str(point), MOUNTLY_LAB_PYTHON=sys.executable,
                                MOUNTLY_LAB_WATCH=str(Path(__file__).with_name("two_macs.py").resolve()))
            yield settings
        finally:
            server.shutdown()
            thread.join(timeout=10)
        if duplicate:
            assert server.requests == ["GET"], server.requests
            print("PASS ambiguous writer made one list request, no write or retry", flush=True)


def verify(base, steps):
    assert not (base / "duplicate-put").exists(), "Uncertain write retried"
    count = 0
    for index, step in enumerate(steps):
        op, role = step["op"], step["client"]
        if op not in FAULTS:
            continue
        count += 1
        if op in CUTS:
            marker = (base / f"closed-{index}").read_text()
            assert marker == ("accepted" if op == "lose-reply" else "not forwarded")
        if op in EXITS:
            assert (base / f"step-{index}-{role}-reopened").exists()
        if op == "pause":
            assert (base / f"step-{index}-{role}-stopped").exists()
            assert (base / f"step-{index}-{1-role}-resume").exists()
        if op in (*EXITS, *CUTS):
            pending = list((base / f"fault-{index}").glob("*/*/journal.sqlite"))
            assert len(pending) == 1
            with contextlib.closing(sqlite3.connect(pending[0].as_uri() + "?mode=ro", uri=True)) as db:
                assert db.execute("PRAGMA quick_check").fetchall() == [("ok",)]
                state = "uploading" if op in EXITS else "unconfirmed"
                assert db.execute("SELECT state,path FROM upload").fetchall() == [(state, step["source"])]
            payload = (step["text"] + str(role)).encode()
            assert pending[0].with_name("upload.data").read_bytes() == payload
            assert (base / f"export-{index}").read_bytes() == payload
    print(f"PASS {count} mixed interruptions, preserved journals and exports, no duplicate PUT", flush=True)
