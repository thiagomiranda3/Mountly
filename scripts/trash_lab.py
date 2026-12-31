"""Check Finder-facing retention against isolated WebDAV and versioned S3."""
import asyncio
from collections import Counter
import hashlib
from http.server import BaseHTTPRequestHandler
from loopback_server import ThreadingHTTPServer
import re
from threading import Thread, Lock
from urllib.parse import unquote, urlsplit
from xml.sax.saxutils import escape

from fixture_protocols import read_propfind


def tag(data):
    return '"' + hashlib.sha256(data).hexdigest() + '"'


INVALID = ("missing", "weak", "different", "changed", "repeated", "unread", "empty-missing", "lost",
           "trailer", "empty-trailer", "extra-trailer", "partial", "head-weak", "head-missing",
           "head-short", "head-repeated", "head-stale", "head-then-changed")
VALID = ("ok", "empty", "head-ok", "head-empty")


def is_raw(name):
    return name.startswith("raw-") or (name.startswith("Mountly-Trash-") and "-raw-" in name)


def property_tag(name, data):
    return tag(data).strip('"') if is_raw(name) else tag(data)


class DAV(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, code, body=b"", **headers):
        self.send_response(code)
        self.send_header("Content-Length", str(len(body)))
        for header, value in headers.items():
            self.send_header(header, value)
        self.end_headers()
        self.wfile.write(body)

    @property
    def name(self):
        return unquote(urlsplit(self.path).path).lstrip("/")

    def do_PROPFIND(self):
        point = self.headers.get("Depth") == "0"
        read_propfind(self, lock=point)
        property_xml = "<D:lockdiscovery/>" if point else ""
        with self.server.guard:
            if point:
                item = self.server.files.get(self.name)
                if item is None:
                    return self.reply(404)
                if self.headers.get("If-Match") != (None if is_raw(self.name) else tag(item)):
                    return self.reply(412)
            parts = [
                f"""<D:response><D:href>/{escape(name)}</D:href><D:propstat><D:prop>
                <D:resourcetype/><D:getcontentlength>{len(data)}</D:getcontentlength>
                <D:getetag>{property_tag(name, data)}</D:getetag>{property_xml}</D:prop>
                <D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>"""
                for name, data in self.server.files.items() if not point or name == self.name
            ]
        xml = '<D:multistatus xmlns:D="DAV:">' + "".join(parts) + "</D:multistatus>"
        self.reply(207, xml.encode(), **{"Content-Type": "application/xml"})

    def do_HEAD(self):
        with self.server.guard:
            name = self.name
            data = self.server.files.get(name)
            self.server.heads[name] += 1
        if data is None or name == "raw-unread.txt":
            return self.reply(405)
        if self.headers.get("If-Match") != tag(data) or name == "raw-head-stale.txt":
            return self.reply(412)
        self.send_response(200)
        n = len(data) - 1 if name == "raw-head-short.txt" else len(data)
        self.send_header("Content-Length", str(n))
        if name != "raw-head-missing.txt":
            self.send_header("ETag", ("W/" if name == "raw-head-weak.txt" else "") + tag(data))
        if name == "raw-head-repeated.txt":
            self.send_header("etag", tag(data))
        self.end_headers()

    def do_GET(self):
        with self.server.guard:
            data = self.server.files.get(self.name)
        if data is None:
            return self.reply(404)
        checking = self.headers.get("If-Match") is not None
        if (checking or not is_raw(self.name)) and self.headers.get("If-Match") != tag(data):
            return self.reply(412)
        if is_raw(self.name) and checking:
            self.server.probes[self.name] += 1
            if self.name == "raw-lost.txt":
                self.close_connection = True
                return
            if self.name == "raw-empty-missing.txt":
                return self.reply(200, b"")
            if self.name in ("raw-trailer.txt", "raw-empty-trailer.txt", "raw-extra-trailer.txt"):
                self.close_connection = True
                self.protocol_version = "HTTP/1.1"
                self.send_response(206 if data else 200)
                if data:
                    self.send_header("Content-Range", f"bytes 0-{len(data)-1}/{len(data)}")
                if self.name == "raw-extra-trailer.txt":
                    self.send_header("ETag", tag(data))
                self.send_header("Transfer-Encoding", "chunked")
                self.send_header("Trailer", "ETag")
                self.send_header("Connection", "close")
                self.end_headers()
                if data:
                    self.wfile.write(f"{len(data):x}\r\n".encode() + data + b"\r\n")
                self.wfile.write(f"0\r\nETag: {tag(data)}\r\n\r\n".encode())
                return
        if not checking and is_raw(self.name) and not self.headers.get("Range"):
            return self.reply(200, data, ETag=tag(data))
        if not data and not self.headers.get("Range"):
            self.server.operations[("empty", self.name)] += 1
            return self.reply(200, data, ETag=tag(data))
        m = re.fullmatch("bytes=([0-9]+)-([0-9]+)", self.headers.get("Range", ""))
        if m is None:
            return self.reply(400)
        first, last = map(int, m.groups())
        body = data[first:last + 1]
        headers = {"ETag": tag(data), "Content-Range": f"bytes {first}-{last}/{len(data)}"}
        if is_raw(self.name) and checking:
            if self.name == "raw-missing.txt":
                del headers["ETag"]
            elif self.name == "raw-weak.txt":
                headers["ETag"] = "W/" + tag(data)
            elif self.name in ("raw-different.txt", "raw-head-then-changed.txt"):
                headers["ETag"] = tag(b"different version")
            elif self.name == "raw-changed.txt":
                body = b"!" * len(body)
            elif self.name == "raw-repeated.txt":
                headers["etag"] = tag(data)
        self.reply(206, body, **headers)

    def do_DELETE(self):
        self.server.operations[("DELETE", self.name)] += 1
        self.reply(405)

    def do_MOVE(self):
        name = self.name
        target = unquote(urlsplit(self.headers["Destination"]).path).lstrip("/")
        with self.server.guard:
            self.server.operations[(self.command, name)] += 1
            data = self.server.files
            if name == "race.txt":
                data[name] = b"peer"
            if target == "collision.txt":
                data[target] = b"peer"
            if (self.headers.get("Overwrite") != "F" or name not in data or target in data
                    or self.headers.get("If-Match") != tag(data[name])):
                return self.reply(412)
            data[target] = data[name]
            if self.command == "MOVE":
                del data[name]
        if name == "lost.txt":
            # Drop the response after commit. The client cannot assume either
            # outcome and must not replay, remove or roll anything back.
            self.close_connection = True
            return
        self.reply(201)

    do_COPY = do_MOVE


async def run(base, root, s3, env):
    bucket = "mountly-protected"
    s3.create_bucket(Bucket=bucket)
    s3.put_bucket_versioning(Bucket=bucket, VersioningConfiguration={"Status": "Enabled"})
    initial = b"protected content"
    s3.put_object(Bucket=bucket, Key="finder.txt", Body=initial)
    s3.put_object(Bucket="mountly-test", Key="no-history.txt", Body=initial)
    (root / "unsafe.txt").write_bytes(initial)
    points = base / "TrashViews"
    points.mkdir(mode=0o700)
    with ThreadingHTTPServer(("127.0.0.1", 0), DAV) as server:
        server.guard = Lock()
        server.files = {"finder.txt": initial, "restore.txt": initial,
                        "collision.txt": b"kept", "race.txt": b"mine", "lost.txt": b"uncertain",
                        "empty": b""}
        raw = {f"raw-{mode}.txt": b"" if mode.startswith("empty") or mode == "head-empty" else initial
               for mode in INVALID + VALID}
        server.heads = Counter()
        server.files.update(raw)
        server.probes = Counter()
        server.operations = Counter()
        worker = Thread(target=server.serve_forever, daemon=True)
        worker.start()
        try:
            child = await asyncio.create_subprocess_exec(
                "swift", "test", "--filter", "finderTrashLaboratory",
                env=dict(env, MOUNTLY_TRASH_DAV=str(server.server_port),
                         MOUNTLY_TRASH_POINTS=str(points)),
            )
            if await child.wait():
                return 1
        finally:
            server.shutdown()
        operations = server.operations
        files = server.files
        assert not any(key[0] == "DELETE" for key in operations), operations
        assert all(n == 1 for (method, name), n in operations.items()
                   if method != "empty" or not is_raw(name)), operations
        for name, body in raw.items():
            assert files[name] == body
            copies = [k for k in files if k.startswith("Mountly-Trash-") and k.endswith("-" + name)]
            keep = name[4:-4] in VALID
            unopened = name == "raw-unread.txt" or name.startswith("raw-head-")
            assert server.heads[name] == int(unopened), server.heads
            assert operations[("MOVE", name)] == int(keep), operations
            assert len(copies) == int(keep)
            if keep:
                assert files[copies[0]] == body and operations[("COPY", copies[0])] == 1
                assert server.probes[name] == server.probes[copies[0]] == 2
            else:
                should_probe = name == "raw-head-then-changed.txt" or (
                    not unopened and name != "raw-partial.txt")
                assert (server.probes[name] > 0) == should_probe, server.probes
        for key, value in [("lost.txt", b"uncertain"), ("collision.txt", b"kept"),
                           ("restore.txt", initial), ("finder.txt", initial), ("empty", b"")]:
            retained, = [v for k, v in files.items() if k.startswith("Mountly-Trash-") and k.endswith("-" + key)]
            assert retained == value
        assert files["collision.txt"] == files["race.txt"] == b"peer"
        assert files["restore.txt"] == initial
        assert not ({"finder.txt", "lost.txt", "empty"} & files.keys())
        assert operations[("empty", "empty")] == 1
        assert sum(n for (method, name), n in operations.items()
                   if method == "empty" and name.endswith("-empty")) == 1
        assert operations[("MOVE", "race.txt")] == operations[("MOVE", "lost.txt")] == 1
    assert (root / "unsafe.txt").read_bytes() == initial
    assert s3.get_object(Bucket="mountly-test", Key="no-history.txt")["Body"].read() == initial
    versions = s3.list_object_versions(Bucket=bucket)
    assert any(v["Key"] == "finder.txt" and v["IsLatest"] for v in versions["DeleteMarkers"])
    original, = [v for v in versions["Versions"] if v["Key"] == "finder.txt"]
    kept, = [v for v in versions["Versions"] if v["Key"].startswith("Mountly-Trash-")]
    for obj in (original, kept):
        assert s3.get_object(Bucket=bucket, Key=obj["Key"], VersionId=obj["VersionId"])["Body"].read() == initial
    print("PASS independent DAV and S3 retained data, stale peer, lost reply, no retries or fallback DELETE")
    return 0
