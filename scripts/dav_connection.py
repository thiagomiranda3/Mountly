"""Compare a WebDAV collection probe with an ordinary directory read over loopback."""

from argparse import ArgumentParser
from collections import Counter
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import threading
import time
from urllib.parse import quote, urlsplit
from xml.etree import ElementTree


def main():
    parser = ArgumentParser()
    parser.add_argument("--count", type=int, default=20000)
    parser.add_argument("--delay-ms", type=int, default=12)
    parser.add_argument("--skip-build", action="store_true")
    parser.add_argument("--configuration", choices=["debug", "release"], default="debug")
    parser.add_argument("--sanitize", choices=["thread"])
    args = parser.parse_args()
    assert 1 <= args.count <= 100000 and 0 <= args.delay_ms <= 500
    requests = Counter()
    sizes = {}
    refused = []
    closed = threading.Event()
    subpath = "Café & Cia/100% + teste"
    collection = b"<d:resourcetype><d:collection/></d:resourcetype>"
    header = b'<d:multistatus xmlns:d="DAV:">'
    footer = b"</d:multistatus>"
    bad = [
        "file",
        "unknown",
        "other",
        "extra",
        "duplicate",
        "ambiguous",
        "failed",
        "partial",
        "range",
        "redirect",
        "huge",
        "cut",
        "broken",
        "denied",
        "missing",
        "outside",
    ]

    def row(href, properties=collection, code=b"200 OK"):
        return (
            b"<d:response><d:href>"
            + href
            + b"</d:href><d:propstat><d:prop>"
            + properties
            + b"</d:prop><d:status>HTTP/1.1 "
            + code
            + b"</d:status></d:propstat></d:response>"
        )

    def target(group):
        return "/" + group + "/" + quote(subpath) + "/"

    def file(name):
        return row(name, b"<d:resourcetype/><d:getcontentlength>24</d:getcontentlength>")

    # Build the large reply before the timed operations. Use absolute-path
    # hrefs including the same UTF-8 and percent escapes as the request.
    prefix = target("full").encode()
    listing = (
        header
        + row(prefix)
        + b"".join(file(prefix + f"note-{i:06}.txt".encode()) for i in range(args.count))
        + footer
    )
    assert len(listing) < 32 << 20

    class Server(ThreadingHTTPServer):
        def handle_error(self, request, client_address):
            refused.append("unhandled request error")
            super().handle_error(request, client_address)

    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *args):
            pass

        def reject(self):
            refused.append(self.command)
            self.send_error(400)

        def send_error(self, code, *args, **kwargs):
            if code == 501:
                refused.append(self.command)
            super().send_error(code, *args, **kwargs)

        def do_PROPFIND(self):
            url = urlsplit(self.path)
            group = url.path.split("/")[1]
            depth = self.headers.get("Depth")
            if (
                url.query
                or url.fragment
                or self.path != target(group)
                or self.headers.get_all("Depth") != [depth]
                or self.headers.get("Range")
                or depth not in ("0", "1")
                or self.headers.get("Transfer-Encoding")
            ):
                return self.reject()
            length = int(self.headers.get("Content-Length", "0"))
            if not 0 <= length <= 256:
                return self.reject()
            data = self.rfile.read(length)
            if depth == "0":
                if not data or self.headers.get_content_type() != "application/xml":
                    return self.reject()
                request = ElementTree.fromstring(data)
                if [el.tag for el in request.iter()] != [
                    "{DAV:}propfind",
                    "{DAV:}prop",
                    "{DAV:}resourcetype",
                ]:
                    return self.reject()
            elif data or group not in ("full", "isolate", "cancel", "catalog"):
                return self.reject()
            requests[group, depth] += 1
            href = url.path.encode()
            extras = {}
            code = 207
            if group in ("small", "full"):
                time.sleep(args.delay_ms / 1000)
            if group == "cancel" and depth == "0":
                self.server.marker.touch(exist_ok=False)
                self.connection.settimeout(6)
                try:
                    if self.connection.recv(1):
                        return self.reject()
                except ConnectionResetError:
                    pass
                except socket.timeout:
                    return self.reject()
                self.close_connection = True
                closed.set()
                return
            items = row(href)
            if group == "catalog" and requests[group, depth] == 2:
                # Sixteen provisional index pages, then the bad parent at EOF.
                items = b"".join(
                    file(href + f"new-{n:05}.txt".encode()) for n in range(4096)
                ) + file(href)
            elif depth == "1":
                items += file(href + b"fresh.txt")
            elif group == "file":
                items = file(href)
            elif group == "other":
                items = row(href.replace(b"Caf%C3%A9", b"Cafe%CC%81"))
            elif group == "unknown":
                items = row(href, b"<d:displayname>empty</d:displayname>")
            elif group == "outside":
                items = row(b"http://elsewhere.invalid" + href)
            elif group == "extra":
                items += file(href + b"other.txt")
            elif group == "duplicate":
                items += items
            elif group == "ambiguous":
                items = row(href, collection + b"<d:resourcetype/>")
            elif group == "failed":
                items = row(href, collection, b"403 Denied")
            elif group == "partial":
                code = 206
            elif group == "range":
                extras["Content-Range"] = "bytes 0-10/25"
            elif group == "redirect":
                code = 301
                extras["Location"] = target("forbidden")
            elif group == "denied":
                code = 403
            elif group == "missing":
                code = 404
            elif group == "huge":
                items += b" " * (64 << 10)
            payload = listing if group == "full" else header + items + footer
            if group == "broken":
                payload = payload[:-9]
            sizes[group] = len(payload)
            self.send_response(code)
            for k, v in extras.items():
                self.send_header(k, v)
            self.send_header("Content-Type", "application/xml")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            try:
                if group == "cut":
                    self.wfile.write(payload[: len(payload) // 2])
                    self.connection.shutdown(socket.SHUT_RDWR)
                    self.close_connection = True
                else:
                    self.wfile.write(payload)
            except (ConnectionResetError, BrokenPipeError):
                pass

    with tempfile.TemporaryDirectory() as root, Server(("127.0.0.1", 0), Handler) as httpd:
        httpd.marker = Path(root) / "waiting"
        thread = threading.Thread(target=httpd.serve_forever, daemon=True)
        thread.start()
        try:
            env = dict(
                os.environ,
                MOUNTLY_DAV_PROBE_PORT=str(httpd.server_port),
                MOUNTLY_DAV_PROBE_COUNT=str(args.count),
                MOUNTLY_DAV_PROBE_SIGNAL=str(httpd.marker),
            )
            command = ["swift", "test", "-c", args.configuration]
            if args.skip_build:
                command += ["--skip-build"]
            if args.sanitize:
                command += ["--sanitize", args.sanitize, "--scratch-path", ".build/tsan-rc"]
            result = subprocess.run(
                command + ["--filter", "davEditorProbeRoundTrip"],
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
            thread.join()
    assert not refused, refused
    assert closed.wait(2), "connection not closed after cancellation"
    expected = Counter((group, "0") for group in ["small", "isolate", "cancel"] + bad)
    expected.update((group, "1") for group in ["full", "isolate", "cancel"])
    expected["catalog", "1"] = 2
    assert requests == expected, requests
    assert "PASS WebDAV folder probe" in result.stdout
    print(
        f"PASS WebDAV editor {args.count} entries, {args.delay_ms} ms delay, "
        f"{sizes['full']} B full vs {sizes['small']} B probe, no child queries, redirects or writes"
    )


if __name__ == "__main__":
    main()
