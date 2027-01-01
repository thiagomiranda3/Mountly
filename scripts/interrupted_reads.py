"""Ephemeral loopback WebDAV fixture for interrupted and changed objects."""

from http.server import BaseHTTPRequestHandler
from loopback_server import ThreadingHTTPServer
import re
import socket
import time
from urllib.parse import parse_qs, urlsplit

from fixture_protocols import read_propfind

PAYLOAD = bytes(range(256)) * (16 * 1024)
SPLIT = 512 * 1024 + 73
VERIFY = {
    f"group-verify-{mode}-{action}": length
    for mode, length in (("buffer", 131_079), ("stream", len(PAYLOAD)))
    for action in ("cancel", "pause", "changed")
}
VERIFY.update({f"group-verify-{case}": 131_079 for case in ("archive", "folder", "folder-pause")})
FILES = (
    *VERIFY,
    "resume",
    "no-first-tag",
    "mutating",
    "false-success",
    "bad-first-tag",
    "bad-first-range",
    "changed",
    "wrong-range",
    "missing-tag",
    "weak",
    "drop-twice",
    "pause",
    "short-switch",
    "cache-switch",
    "verification-switch",
    "export-switch",
    "incoming-switch",
    "incoming-cut",
    "incoming-stable",
    "pause-switch",
    "saved-switch",
    "reconnect",
    "share",
    "group-small", "group-bulk", "group-slow",
    "group-panel-reset", "group-panel-cancel", "group-native-cancel", "group-native-socket", "group-offline-reader",
    "group-offline-limit", "group-offline-sleep", "group-offline-busy",
    "group-offline-preload-cancel", "group-offline-preload-sleep",
    "group-copy-cancel", "group-copy-pause", "group-copy-fast",
    "group-copy-buffer-shared",
    "group-copy-buffer-cancel", "group-copy-buffer-pause", "group-copy-buffer-fast",
    "long",
    "small",
    "video",
)
SIZES = {
    **VERIFY,
    "long": 100_000_000_000,
    "small": 4096,
    "short-switch": 1024 * 1024 + 113,
    "verification-switch": len(PAYLOAD) + 113,
    "group-offline-reader": 128 * 1024 + 7,
    "group-offline-limit": 128 * 1024 + 7,
    "group-offline-sleep": 128 * 1024 + 7,
    "group-offline-busy": 128 * 1024 + 7,
    "group-offline-preload-cancel": 128 * 1024 + 7,
    "group-offline-preload-sleep": 128 * 1024 + 7,
    "group-copy-buffer-shared": 128 * 1024 + 7,
    "group-copy-buffer-cancel": 128 * 1024 + 7,
    "group-copy-buffer-pause": 128 * 1024 + 7,
    "group-copy-buffer-fast": 128 * 1024 + 7,
}


class ReadServer(ThreadingHTTPServer):
    # A burst from the held-response cases can exceed 150 loopback
    # connections in 50 ms. Leave room for the accept thread to start
    # handlers. Only the selected handlers should interrupt a transfer.
    request_queue_size = 128


class InterruptedReads(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def hold_response(self, name):
        # Hold the response at the exact request chosen by the Swift client.
        folder = self.server.read_barrier
        (folder / (name + ".started")).touch()
        deadline = time.monotonic() + 15
        while not (folder / name).exists():
            if time.monotonic() >= deadline:
                raise TimeoutError(name)
            time.sleep(0.01)

    def comparison(self):
        case, side = self.path.lstrip("/").split("/")[:2]
        unstable = case in ("compare-weak", "compare-batch-weak")
        strong = not unstable and case != "compare-stream"
        names = [f"f-{i:04d}" for i in range(101)] if case == "compare-page" else []
        sample = PAYLOAD if case == "compare-stream" else b"first"
        etag = '"revision"' if strong else 'W/"same"'
        if self.command == "PROPFIND":
            if case == "compare-final-failure" and side == "right" and getattr(self.server, "checked", False):
                self.send_error(500)
                return
            parent = case == "compare-folder" and side == "left" and self.path == f"/{case}/{side}/"
            alias = "cafe%CC%81/" if getattr(self.server, "comparison_renamed", False) else "caf%C3%A9/"
            name = alias if parent else "same"
            kind = "<D:resourcetype><D:collection/></D:resourcetype>" if parent else "<D:resourcetype/>"
            size = 0 if parent else len(sample)
            entries = "".join(f"""
             <D:response><D:href>{self.path}{child}</D:href><D:propstat><D:prop>
               {kind}<D:getcontentlength>{size}</D:getcontentlength>
               <D:getlastmodified>Wed, 01 Jan 2020 12:00:00 GMT</D:getlastmodified>
               <D:getetag>{etag}</D:getetag>
             </D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>"""
                              for child in names or [name])
            body = f'<D:multistatus xmlns:D="DAV:">{entries}</D:multistatus>'.encode()
            self.send_response(207)
            self.send_header("Content-Type", "application/xml")
        else:
            child = self.path.rsplit("/", 1)[-1]
            if child not in (names or ["same"]) or self.headers.get("Range") != f"bytes=0-{len(sample) - 1}":
                self.send_error(416)
                return
            if strong and self.headers.get("If-Match") != etag:
                self.send_error(412)
                return
            if case == "compare-final-failure" and side == "right":
                self.server.checked = True
            if case == "compare-second-failure" and side == "right":
                self.send_error(412)
                return
            if case == "compare-folder" and side == "right":
                self.server.comparison_renamed = True
            if unstable and side == "right":
                setattr(self.server, "altered_" + case, True)
            changed = (unstable and side == "left"
                       and getattr(self.server, "altered_" + case, False))
            if case == "compare-page" and side == "right" and child == "f-0100":
                changed = True
            body = b"other" if changed else sample
            self.send_response(206)
            self.send_header("Content-Range", f"bytes 0-{len(sample) - 1}/{len(sample)}")
            self.send_header("ETag", etag)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        try:
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            if case != "compare-stream":
                raise  # Only the held stream test deliberately cancels its GET.

    def differences(self):
        # Per-test roots make the number of directory passes and GETs
        # observable without changing other clients' directory contents.
        case, _, name = self.path.lstrip("/").partition("/")
        root = self.server.read_barrier
        marker = root / case
        calls = root / (case + ".calls")
        history = calls.read_text().splitlines() if calls.exists() else []
        sibling = name.rstrip("/") == "Neighbors"
        tree = case.startswith("differences-tree-")
        inside = tree and name.rstrip("/") == "Docs"
        action = "NEIGHBORS" if sibling else ("CHILD" if inside else (name or "LIST"))
        with calls.open("a") as log:
            print(action, file=log)
        if self.command == "PROPFIND":
            managed = case.startswith(("differences-one-", "differences-file-", "differences-folder-"))
            scenario = case.rsplit("-", 1)[-1] if managed else None
            held = (
                ((case == "differences-silent" or scenario == "first") and not history)
                or (case.startswith("differences-versions-") and not history)
                or (inside and "CHILD" not in history)
                or (scenario in ("final", "pause", "resume", "quick", "reuse", "blink")
                    and "first.txt" in history and history.count("LIST") == 1)
            )
            if held:
                self.hold_response(case)
            entries = []
            children = ["Neighbors/sibling.txt"] if sibling else ["first.txt", "last.txt", "unselected.txt"]
            if tree:
                # The first child's answer is stale even though its parent
                # still exists. Only a new traversal can see first.txt.
                children = (["Docs/old.txt"] if held else ["Docs/first.txt"]) if inside else []
            if (case.startswith("differences-one-") and not sibling) or (tree and not inside):
                renamed = case == "differences-tree-renamed" and "CHILD" in history
                folder = ("docs" if renamed else "Docs") if tree else "Neighbors"
                entries.append(
                    f"<D:response><D:href>/{case}/{folder}/</D:href><D:propstat><D:prop>"
                    "<D:resourcetype><D:collection/></D:resourcetype></D:prop>"
                    "<D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>"
                )
            for child in children:
                changed = (
                    (case == "differences-late" and child == "last.txt" and "first.txt" in history)
                    or (case == "differences-one-late" and child == "first.txt" and "first.txt" in history)
                    or (child == "first.txt" and scenario in ("resume", "quick")
                        and history.count("LIST") >= 2 and (marker.exists() or scenario == "quick"))
                )
                if case == "differences-one-alias" and child == "first.txt":
                    child = "First.txt"
                stale = not history and (
                    case in ("differences-stale", "differences-one-stale")
                    or case.startswith("differences-versions-")
                )
                token = "old" if stale else ("new" if changed else "v1")
                entries.append(
                    f"<D:response><D:href>/{case}/{child}</D:href><D:propstat><D:prop>"
                    "<D:resourcetype/><D:getcontentlength>17</D:getcontentlength>"
                    f'<D:getetag>"{token}"</D:getetag></D:prop>'
                    "<D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>"
                )
            body = ('<D:multistatus xmlns:D="DAV:">' + "".join(entries) + "</D:multistatus>").encode()
            self.send_response(207)
            self.send_header("Content-Type", "application/xml")
        else:
            if tree:
                name = name.removeprefix("Docs/")
            if name not in ("first.txt", "last.txt") or self.headers.get("If-Match") != '"v1"':
                self.send_error(412)
                return
            if self.headers.get("Range") not in (None, "bytes=0-16"):
                self.send_error(416)
                return
            # Change the data without changing the reported ETag or length.
            replaced = name == "first.txt" and (
                (case.startswith("differences-pair-") and marker.exists())
                or (case.endswith("-reuse") and marker.exists())
                or (case.endswith("-blink") and name in history)
                or case == "differences-reviewed"
                or (case in ("differences-between", "differences-one-splice") and name in history)
                or (case in ("differences-paused", "differences-resume") and marker.exists())
            )
            body = (b"X" if replaced else name[:1].encode()) * 17
            self.send_response(206)
            self.send_header("ETag", '"v1"')
            self.send_header("Content-Range", "bytes 0-16/17")
        self.send_header("Content-Length", str(len(body)))
        try:
            self.end_headers()
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            if self.command != "PROPFIND" or not held:
                raise

    def do_PROPFIND(self):
        check_lock = self.path == "/false-success" and self.headers.get("Depth") == "0"
        read_propfind(self, lock=check_lock)
        if self.path.startswith("/differences-"):
            return self.differences()
        if check_lock:
            self.server.false_preflight = True
            body = (
                '<D:multistatus xmlns:D="DAV:"><D:response><D:href>/false-success</D:href>'
                '<D:propstat><D:prop><D:resourcetype/><D:lockdiscovery/>'
                f'<D:getcontentlength>{len(PAYLOAD)}</D:getcontentlength>'
                '<D:getetag>"v1"</D:getetag></D:prop><D:status>HTTP/1.1 200 OK</D:status>'
                '</D:propstat></D:response></D:multistatus>'
            ).encode()
            self.send_response(207)
            self.send_header("Content-Type", "application/xml")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        if self.path in ("/probe-root/", "/probe-icons/"):
            names = ["example.txt"]
            if self.path == "/probe-root/" and (self.server.read_barrier / "root-sidecar").exists():
                names.append("._.")
            if self.path == "/probe-icons/" and (self.server.read_barrier / "volume-icon").exists():
                names.append(".VolumeIcon.icns")
            responses = "".join(
                f"<D:response><D:href>{self.path}{name}</D:href><D:propstat><D:prop>"
                "<D:resourcetype/><D:getcontentlength>8</D:getcontentlength>"
                '<D:getetag>"v1"</D:getetag></D:prop>'
                "<D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>"
                for name in names
            )
            body = f'<D:multistatus xmlns:D="DAV:">{responses}</D:multistatus>'.encode()
            self.send_response(207)
            self.send_header("Content-Type", "application/xml")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        if self.path.startswith("/compare-"):
            return self.comparison()
        if self.path == "/listing-error/":
            self.send_error(500)
            return
        parts = []
        archive = self.path == "/verify-archive/"
        prefix = "/verify-archive/" if archive else "/"
        for name in (("group-verify-archive",) if archive else FILES):
            tag = 'W/"v1"' if name in ("weak", "mutating") or name in VERIFY else '"v1"'
            parts.append(f"""<D:response><D:href>{prefix}{name}</D:href><D:propstat><D:prop>
              <D:resourcetype/><D:getcontentlength>{SIZES.get(name, len(PAYLOAD))}</D:getcontentlength>
              <D:getetag>{tag}</D:getetag></D:prop>
              <D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>""")
        if self.path == "/incomplete/":
            parts = [parts[0].replace("/resume", "/incomplete/resume"),
                     '<D:response><D:href>/incomplete/hidden</D:href>'
                     '<D:status>HTTP/1.1 403 Forbidden</D:status></D:response>']
        body = (
            '<D:multistatus xmlns:D="DAV:">' + "".join(parts) + "</D:multistatus>"
        ).encode()
        self.send_response(207)
        self.send_header("Content-Type", "application/xml")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def delayed_version(self):
        size = (12 << 20) + 17
        first, last = 0, size - 1
        if self.headers.get("If-Match") != '"snapshot"' or "versionId=v1" not in self.path:
            self.send_error(412)
            return
        name = urlsplit(self.path).path.rsplit("/", 1)[-1]
        retire = name.startswith("retire-")
        if retire:
            with (self.server.read_barrier / (name + ".wire")).open("a", encoding="ascii") as log:
                log.write(self.command + " " + self.headers.get("Range", "-") + "\n")
            if name.startswith("retire-pair-"):
                start = self.headers["Range"].removeprefix("bytes=").split("-")[0]
                self.hold_response(name + "-" + start)
            elif (name == "retire-head") == (self.command == "HEAD"):
                self.hold_response(name)
        if self.command == "GET":
            match = re.fullmatch(r"bytes=(\d+)-(\d+)", self.headers.get("Range", ""))
            if not match:
                self.send_error(416)
                return
            first, last = map(int, match.groups())
            if first > last or last >= size or last - first >= 1 << 20:
                self.send_error(416)
                return
            # The second range in a pair comes back before the first.
            time.sleep(0.060 if first == 0 or (first >> 20) % 2 else 0.035)
            self.send_response(206)
            self.send_header("Content-Range", f"bytes {first}-{last}/{size}")
        else:
            self.send_response(200)
        self.send_header("Content-Length", str(last - first + 1))
        self.send_header("ETag", '"snapshot"')
        changed = self.path.startswith("/mountly-delay/changed") and first == 2 << 20
        self.send_header("x-amz-version-id", "v2" if changed else "v1")
        self.end_headers()
        if self.command == "GET":
            try:
                self.wfile.write(bytes([first >> 20]) * (last - first + 1))
            except (BrokenPipeError, ConnectionResetError):
                if not retire:
                    raise

    def do_HEAD(self):
        if self.path.startswith("/mountly-delay/"):
            return self.delayed_version()
        if not self.path.startswith("/mountly-test/"):
            self.send_error(405)
            return
        if self.path.startswith("/mountly-test/marker-"):
            self.send_response(200)
            self.send_header("ETag", '"marker"')
            self.send_header("x-amz-version-id", "marker-version")
            self.send_header("Content-Length", "7" if "nonempty" in self.path else "0")
            if "locked" in self.path:
                self.send_header("x-amz-object-lock-legal-hold", "ON")
            self.end_headers()
            return
        name = urlsplit(self.path).path.split("/")[-1]
        self.send_response(200)
        self.send_header("Content-Type", "text/plain")
        self.send_header("ETag", f'"{name}"')
        self.send_header("Content-Length", "8")
        if name.startswith("cold-"):
            self.send_header("x-amz-storage-class", "DEEP_ARCHIVE" if name == "cold-bulk" else "GLACIER")
            if name != "cold-null":
                key = "version/1+=="
                if name == "cold-change":
                    if getattr(self.server, "inspected", False):
                        key = "version/2"
                    self.server.inspected = True
                self.send_header("x-amz-version-id", key)
            if name == "cold-check":
                count = getattr(self.server, "archive_checks", 0) + 1
                self.server.archive_checks = count
                if count == 2:
                    self.hold_response(name)
            if name == "cold-ready":
                self.send_header("x-amz-restore", 'ongoing-request="false", expiry-date="Thu, 31 Dec 2026 00:00:00 GMT"')
            if name == "cold-unknown":
                self.send_header("x-amz-restore", "unexpected")
            if getattr(self.server, "restores", {}).get(name):
                self.send_header("x-amz-restore", 'ongoing-request="true"')
        if name == "source":
            self.send_header("x-amz-meta-field", "keep")
            self.send_header("x-amz-version-id", "source-version")
        self.end_headers()

    def do_DELETE(self):
        if self.path.startswith(("/mountly-test/review-", "/mountly-test/ambiguous-init?")):
            self.server.unsafe_attempt = True
            self.send_error(405)
            return
        if self.path.startswith("/mountly-test/marker-"):
            if self.headers.get("If-Match") != '"marker"' or self.path not in (
                "/mountly-test/marker-empty/", "/mountly-test/marker-stale/"
            ):
                self.send_error(400)
                return
            self.send_response(412 if "stale" in self.path else 204)
            if "stale" not in self.path:
                self.server.removed_marker = True
                self.send_header("x-amz-version-id", "new-marker")
                self.send_header("x-amz-delete-marker", "true")
            self.end_headers()
            return
        if self.path == "/mountly-test/source":
            self.server.removed = True
            self.send_response(204)
            self.end_headers()
            return
        self.send_error(405)

    def xml(self, text):
        body = text.encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def early_acknowledgment(self):
        key = self.path.split("/")[-1]
        assert self.headers.get("If-None-Match") == "*"
        size = int(self.headers["Content-Length"])
        if key == "reply-empty":
            assert size == 0
            self.server.early_uploads.append((self.path, size))
            self.send_response(201)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        assert size == ((5 << 20) if key == "reply-part" else (8 << 20) + 17)
        if self.headers.get("Expect", "").lower() == "100-continue":
            self.send_response_only(100)
            self.end_headers()
        assert self.rfile.read(1) == b"Q"
        self.close_connection = True
        self.send_response(412 if key == "reply-conflict" else 200)
        self.send_header("Content-Length", "0")
        self.send_header("Connection", "close")
        self.send_header("ETag", '"premature"')
        self.end_headers()
        self.connection.shutdown(socket.SHUT_WR)
        self.connection.settimeout(5)
        received = 1 + len(self.rfile.read(size - 1))
        assert received < size
        self.server.early_uploads.append((self.path, received))

    def do_POST(self):
        if self.path == "/mountly-test/write-proof/reply-manifest":
            return self.early_acknowledgment()
        name, _, query = self.path.split("/")[-1].partition("?")
        body = self.rfile.read(int(self.headers["Content-Length"]))
        if name.startswith("cold-"):
            from xml.etree import ElementTree
            received = getattr(self.server, "restores", {})
            received[name] = received.get(name, 0) + 1
            self.server.restores = received
            root = ElementTree.fromstring(body)
            if (query != "restore=&versionId=version%2F1%2B%3D%3D" or
                    root.findtext("{*}Days") != "3" or
                    root.findtext("{*}GlacierJobParameters/{*}Tier") != ("Bulk" if name == "cold-bulk" else "Standard")):
                self.send_error(400)
                return
            if name == "cold-late":
                self.hold_response(name)
            if name == "cold-lost":
                self.close_connection = True
                return
            self.send_response(202)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        if name == "ambiguous-init" and query == "uploads=":
            self.server.ambiguous_starts += 1
            self.xml("<InitiateMultipartUploadResult><Bucket>mountly-test</Bucket>"
                     "<Key>ambiguous-init</Key><UploadId>1</UploadId>"
                     "<UploadId>foreign</UploadId></InitiateMultipartUploadResult>")
            return
        if query == "uploads=":
            self.xml("<InitiateMultipartUploadResult><Bucket>mountly-test</Bucket>"
                     f"<Key>{name}</Key><UploadId>1</UploadId></InitiateMultipartUploadResult>")
            return
        if query != "uploadId=1" or self.headers.get("If-None-Match") != "*":
            self.send_error(400)
            return
        if name == "copy":
            self.server.copied = True
        elif name == "no-attributes":
            self.server.stripped = True
        self.xml('<CompleteMultipartUploadResult><Bucket>mountly-test</Bucket>'
                 f'<Key>{name}</Key><ETag>"{name}"</ETag></CompleteMultipartUploadResult>')

    def do_PUT(self):
        if self.path.startswith(("/mountly-test/write-proof/reply-", "/write-proof/reply-")):
            return self.early_acknowledgment()
        if self.path.startswith("/mountly-test/ambiguous-init?"):
            self.server.unsafe_attempt = True
            self.send_error(405)
            return
        if self.path.endswith("?partNumber=1&uploadId=1"):
            if self.headers.get("x-amz-copy-source-if-match") != '"source"':
                self.send_error(412)
                return
            self.xml('<CopyPartResult><ETag>"part"</ETag></CopyPartResult>')
            return
        if self.path != "/false-success" and not self.path.startswith(
            "/Mountly-upload-"
        ):
            self.send_error(405)
            return
        # A success status with discarded data must not authorize publication.
        assert self.path.startswith("/Mountly-upload-")
        assert self.headers.get("If-None-Match") == "*"
        assert self.rfile.read(int(self.headers["Content-Length"])) == bytes([31]) * len(PAYLOAD)
        self.server.false_acknowledgments = getattr(self.server, "false_acknowledgments", 0) + 1
        self.send_response(204)
        self.end_headers()

    def write_proof(self):
        # Refuse a request for anything other than one pinned, complete
        # response. A short read must not be completed by a later request.
        name = self.path.split("/")[-1]
        blocks = 32 if name == "memory" else 2
        size = blocks * len(PAYLOAD) + 131
        if (self.headers.get_all("If-Match") != ['"pinned"']
                or self.headers.get_all("Range") != [f"bytes=0-{size - 1}"]):
            self.send_error(400)
            return
        if name == "changed":
            self.send_error(412)
            return
        self.send_response(200 if name == "whole" else 206)
        if name != "whole":
            offset = int(name == "wrong-range")
            self.send_header("Content-Range", f"bytes {offset}-{size - 1}/{size}")
        if name != "missing-etag":
            self.send_header("ETag", '"other"' if name == "wrong-etag" else '"pinned"')
        if name == "duplicate-etag":
            self.send_header("ETag", '"pinned"')
        delta = int(name == "long") - int(name == "short")
        self.send_header("Content-Length", str(size + delta))
        self.end_headers()
        try:
            self.wfile.write(PAYLOAD)
            if name == "drop":
                self.close_connection = True
                return
            if name in ("retired", "cancelled"):
                (self.server.read_barrier / name).touch()
                # Keep the body open until the client's progress callback
                # breaks the transfer. Bound the test even on a regression.
                for _ in range(250):
                    self.wfile.write(b"x" * 1024)
                    time.sleep(0.01)
                return
            for _ in range(blocks - 1):
                self.wfile.write(PAYLOAD)
            self.wfile.write(PAYLOAD[:131 + delta])
        except (BrokenPipeError, ConnectionResetError):
            pass

    def multipart_review(self):
        target = urlsplit(self.path)
        name = target.path.split("/")[-1]
        query = parse_qs(target.query)
        if query != {"uploadId": ["known"], "max-parts": ["1000"]}:
            self.send_error(400)
            return
        counts = self.server.reviews
        counts[name] = counts.get(name, 0) + 1
        reply = counts[name]
        tag = '"é"'
        extra = ""
        token = "<UploadId>known</UploadId>"
        if reply == 2:
            if name == "review-tag":
                tag = '"e&#769;"'
            elif name == "review-token":
                token += "<UploadId>foreign</UploadId>"
            elif name == "review-extra":
                extra = '<ETag>"foreign"</ETag>'
        self.xml("<ListPartsResult><Bucket>mountly-test</Bucket>"
                 f"<Key>{name}</Key>{token}<IsTruncated>false</IsTruncated>"
                 f"<Part><PartNumber>1</PartNumber><Size>5</Size><ETag>{tag}</ETag>{extra}</Part>"
                 "</ListPartsResult>")

    def do_GET(self):
        if self.path.startswith("/mountly-test/review-"):
            return self.multipart_review()
        if self.path.startswith("/differences-"):
            return self.differences()
        if ((self.path == "/probe-root/._." and (self.server.read_barrier / "root-sidecar").exists())
                or (self.path == "/probe-icons/.VolumeIcon.icns"
                    and (self.server.read_barrier / "volume-icon").exists())):
            if self.headers.get("If-Match") != '"v1"':
                self.send_error(412)
                return
            self.send_response(206)
            self.send_header("Content-Length", "8")
            self.send_header("Content-Range", "bytes 0-7/8")
            self.send_header("ETag", '"v1"')
            self.end_headers()
            self.wfile.write(b"existing")
            return
        if self.path.startswith("/write-proof/"):
            return self.write_proof()
        if self.path.startswith("/compare-"):
            return self.comparison()
        if self.path.startswith("/mountly-delay/"):
            return self.delayed_version()
        if self.path.startswith("/mountly-million/"):
            query = parse_qs(urlsplit(self.path).query)
            offset = int(query.get("continuation-token", ["0"])[0])
            count = int(query.get("max-keys", ["1000"])[0])
            if not (0 <= offset < 1_000_000 and 0 < count <= 1000):
                self.send_error(400)
                return
            end = min(offset + count, 1_000_000)
            rows = "".join(
                f'<Contents><Key>item-{n:07}.bin</Key><Size>1</Size><ETag>"{n}"</ETag></Contents>'
                for n in range(offset, end)
            )
            more = "false" if end == 1_000_000 else "true"
            token = f"<NextContinuationToken>{end}</NextContinuationToken>" if more == "true" else ""
            body = f"<ListBucketResult><IsTruncated>{more}</IsTruncated>{rows}{token}</ListBucketResult>".encode()
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        if self.path.startswith("/mountly-test/"):
            objects = (
                {}
                if getattr(self.server, "removed", False)
                else {"source": b"original", "denied": b"original"}
            )
            if getattr(self.server, "stripped", False):
                objects["no-attributes"] = b"original"
            if getattr(self.server, "copied", False):
                objects["copy"] = b"WRONG!!!"
            name = self.path.split("/")[-1]
            if name.endswith("?tagging=&versionId=source-version"):
                name = name.partition("&")[0]
            query = parse_qs(urlsplit(self.path).query, keep_blank_values=True)
            if "versioning" in query:
                body = b"<VersioningConfiguration><Status>Enabled</Status></VersioningConfiguration>"
                self.send_response(200)
            elif "versions" in query:
                key = query["prefix"][0]
                if key not in ("source", "marker-empty/", "marker-stale/"):
                    self.send_error(400)
                    return
                tag, size = ("source", 8) if key == "source" else ("marker", 0)
                removed = key == "marker-empty/" and getattr(self.server, "removed_marker", False)
                common = f"<Key>{key}</Key><LastModified>2025-01-01T00:00:00Z</LastModified>"
                mark = (f"<DeleteMarker>{common}<VersionId>new-marker</VersionId>"
                        "<IsLatest>true</IsLatest></DeleteMarker>") if removed else ""
                body = (f"<ListVersionsResult><IsTruncated>false</IsTruncated>{mark}"
                        f"<Version>{common}<VersionId>{tag}-version</VersionId>"
                        f'<ETag>"{tag}"</ETag><Size>{size}</Size>'
                        f"<IsLatest>{str(not removed).lower()}</IsLatest></Version></ListVersionsResult>").encode()
                self.send_response(200)
            elif name == "denied?tagging=":
                self.send_error(403)
                return
            elif name.endswith("?tagging="):
                body = b"<Tagging><TagSet/></Tagging>"
                self.send_response(200)
            elif "list-type=2" in name:
                items = "".join(
                    f'<Contents><Key>{k}</Key><Size>8</Size><ETag>"{k}"</ETag></Contents>'
                    for k in objects
                )
                body = f"<ListBucketResult><IsTruncated>false</IsTruncated>{items}</ListBucketResult>".encode()
                self.send_response(200)
            elif name in objects:
                body = objects[name]
                self.send_response(206)
                self.send_header("Content-Range", "bytes 0-7/8")
                self.send_header("ETag", f'"{name}"')
            else:
                self.send_error(404)
                return
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        name = self.path.removeprefix("/verify-archive/").lstrip("/")
        match = re.fullmatch(r"bytes=(\d+)-(\d+)", self.headers.get("Range", ""))
        if name not in FILES or not match:
            self.send_error(400)
            return
        first, last = map(int, match.groups())
        if name in ("group-panel-reset", "group-panel-cancel", "group-small", "group-bulk",
                    "group-slow") or name.startswith(("group-native-", "group-offline-", "group-copy-")):
            with (self.server.read_barrier / (name + ".ranges")).open("a", encoding="ascii") as log:
                log.write(f"{first}-{last}\n")
            if first == 0:
                (self.server.read_barrier / (name + ".started")).touch()
        if name.startswith("incoming-"):
            if first != 0 or last != len(PAYLOAD) - 1 or self.headers.get("If-Match") != '"v1"':
                self.send_error(412)
                return
        holding = name.startswith("group-") and first == 0
        if name in VERIFY:
            # Only the independent check blocks. The initial response
            # reaches the local temporary file without any delay.
            if first != 0 or last != VERIFY[name] - 1:
                self.send_error(416)
                return
            log = self.server.read_barrier / (name + ".ranges")
            with log.open("a", encoding="ascii") as record:
                record.write(f"{first}-{last}\n")
            holding = len(log.read_text().splitlines()) == 2
            if holding:
                (self.server.read_barrier / (name + ".started")).touch()
        if holding:
            # A slow CI host must never complete the response *before*
            # the Swift test has attached and cancelled the chosen reader.
            deadline = time.monotonic() + 12
            while not (self.server.read_barrier / name).exists():
                if time.monotonic() >= deadline:
                    self.send_error(504)
                    return
                time.sleep(0.005)
        paced = False
        if name == "share" and first == 0:
            # Arm only the intentionally stalled pair. Later independent
            # reads use the original fixture timing.
            marker = self.server.read_barrier / "pair-paced"
            if marker.exists():
                marker.rename(marker.with_suffix(".started"))
                paced = True
            time.sleep(0.2)
        if name == "reconnect":
            if first != 0:
                self.send_error(412)
                return
            attempt = getattr(self.server, "reconnect_attempt", -1)
            self.server.reconnect_attempt = attempt + 1
            if attempt == 0:
                self.close_connection = True
                return
            if attempt == 1:
                self.send_error(403)
                return
        retry = False
        if name in ("resume", "changed", "wrong-range", "missing-tag", "drop-twice"):
            # After an interrupted DAV stream, check the prefix in the same
            # response as the suffix. Even a quoted strong ETag can be reused.
            if first != 0 or last != len(PAYLOAD) - 1 or self.headers.get("If-Match") != '"v1"':
                self.send_error(412)
                return
            seen = vars(self.server).setdefault("interrupted", set())
            retry = name in seen
            seen.add(name)
        if first and (
            self.headers.get("If-Match") != '"v1"'
            or (not name.startswith("group-") and not name.endswith("-switch") and name not in ("pause", "reconnect", "share", "video") and first != SPLIT)
        ):
            self.send_error(412)
            return
        self.send_response(206)
        if name != "no-first-tag" and (not retry or name != "missing-tag"):
            self.send_header(
                "ETag",
                (
                    '"v2"'
                    if (retry and name == "changed") or name == "bad-first-tag"
                    else '"v1"'
                ),
            )
        advertised = (
            first + 1
            if (retry and name == "wrong-range") or name == "bad-first-range"
            else first
        )
        total = SIZES.get(name, len(PAYLOAD))
        self.send_header("Content-Range", f"bytes {advertised}-{last}/{total}")
        self.send_header("Content-Length", str(last - first + 1))
        self.send_header("Connection", "close")
        self.end_headers()
        self.close_connection = True
        truncated = (not retry or name == "drop-twice") and name != "pause"
        try:
            if name == "long":
                # Exercise a 100 GB request but cap the synthetic traffic even if
                # the test fails to cancel its consumer.
                for _ in range(512):
                    self.wfile.write(PAYLOAD[:128 * 1024])
                    time.sleep(0.004)
                return
            if name in ("small", "video"):
                self.wfile.write(PAYLOAD[first : last + 1])
                return
            if name in ("no-first-tag", "false-success", "mutating"):
                source = PAYLOAD
                if name == "mutating":
                    if getattr(self.server, "sent_original", False):
                        source = bytes([85]) * len(PAYLOAD)
                    self.server.sent_original = True
                self.wfile.write(source[first : last + 1])
                return
            if name in ("short-switch", "cache-switch", "verification-switch"):
                # A different generation is now on the server. The opaque
                # validator and reported length did not change.
                self.wfile.write((b"F" if first else b"5") * (last - first + 1))
                return
            if name.startswith("incoming-"):
                marker = self.server.read_barrier / name
                second = marker.exists()
                marker.touch()
                size = last - first + 1
                if second and name == "incoming-cut":
                    size //= 2
                self.wfile.write((b"F" if second and name == "incoming-switch" else b"5") * size)
                return
            if name == "export-switch":
                # The metadata-only export needs two independent bodies.
                mark = self.server.read_barrier / name
                value = b"F" if mark.exists() else b"5"
                mark.touch()
                self.wfile.write(value * (last - first + 1))
                return
            if name in ("pause-switch", "saved-switch"):
                # Keep "v1", size and modified date unchanged. One response
                # always contains either the entire old or entire new value.
                changed = name == "saved-switch" or (self.server.read_barrier / name).exists()
                value = b"F" if changed else b"5"
                for position in range(first, last + 1, 128 * 1024):
                    self.wfile.write(value * min(128 * 1024, last - position + 1))
                    if not changed:
                        time.sleep(0.021)
                return
            if name in VERIFY and name.endswith("-changed") and not holding and (self.server.read_barrier / name).exists():
                for position in range(0, last + 1, 128 * 1024):
                    self.wfile.write(b"Q" * min(128 * 1024, last - position + 1))
                return
            if name in ("pause", "reconnect", "share") or name.startswith("group-"):
                for position in range(first, last + 1, 128 * 1024):
                    self.wfile.write(
                        PAYLOAD[position : min(position + 128 * 1024, last + 1)]
                    )
                    if paced and position % (512 * 1024) == 0:
                        time.sleep(1.45)
                    time.sleep(0.024)
                return
            self.wfile.write(PAYLOAD[first : first + SPLIT if truncated else last + 1])
        except (BrokenPipeError, ConnectionResetError):
            pass
