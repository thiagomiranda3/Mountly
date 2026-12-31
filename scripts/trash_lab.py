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
                if self.headers.get("If-Match") != tag(item):
                    return self.reply(412)
            parts = [
                f"""<D:response><D:href>/{escape(name)}</D:href><D:propstat><D:prop>
                <D:resourcetype/><D:getcontentlength>{len(data)}</D:getcontentlength>
                <D:getetag>{tag(data)}</D:getetag>{property_xml}</D:prop>
                <D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>"""
                for name, data in self.server.files.items() if not point or name == self.name
            ]
        xml = '<D:multistatus xmlns:D="DAV:">' + "".join(parts) + "</D:multistatus>"
        self.reply(207, xml.encode(), **{"Content-Type": "application/xml"})

    def do_GET(self):
        with self.server.guard:
            data = self.server.files.get(self.name)
        if data is None:
            return self.reply(404)
        if self.headers.get("If-Match") != tag(data):
            return self.reply(412)
        if not data and not self.headers.get("Range"):
            self.server.operations[("empty", self.name)] += 1
            return self.reply(200, data, ETag=tag(data))
        m = re.fullmatch("bytes=([0-9]+)-([0-9]+)", self.headers.get("Range", ""))
        if m is None:
            return self.reply(400)
        first, last = map(int, m.groups())
        self.reply(206, data[first:last + 1], ETag=tag(data),
                   **{"Content-Range": f"bytes {first}-{last}/{len(data)}"})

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
        assert all(n == 1 for n in operations.values()), operations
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
