"""Measure complete listings and budget failures using generated loopback FTP/WebDAV data."""
import argparse
from contextlib import ExitStack
from http.server import BaseHTTPRequestHandler
from loopback_server import ThreadingHTTPServer
import os
import re
from pathlib import Path
import subprocess
import tempfile
import threading
import time

from pyftpdlib.authorizers import DummyAuthorizer
from pyftpdlib.handlers import FTPHandler
from pyftpdlib.servers import FTPServer

from fixture_protocols import read_propfind


def measure(root, args):
    last = f"file-{args.count - 1:06}.txt"
    content = b"X" * 65536
    (root / last).write_bytes(content)
    text = b"".join(f"-rw-r--r-- 1 user group 65536 Dec 16 2025 file-{i:06}.txt\r\n".encode()
                    for i in range(args.count))
    xml = (b'<d:multistatus xmlns:d="DAV:">' + b"".join(
        (f'<d:response><d:href>/file-{i:06}.txt</d:href><d:propstat><d:prop>'
         '<d:getcontentlength>65536</d:getcontentlength><d:getetag>"v1"</d:getetag>'
         '<d:getlastmodified>Tue, 16 Dec 2025 00:00:00 GMT</d:getlastmodified></d:prop>'
         '<d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>').encode()
        for i in range(args.count)) + b"</d:multistatus>")

    class Directory(FTPHandler):
        def ftp_LIST(self, path):
            time.sleep(args.delay_ms / 1000)
            self.push_dtp_data(text, isproducer=False, cmd="LIST")
            return path

    class DAV(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_PROPFIND(self):
            read_propfind(self)
            time.sleep(args.delay_ms / 1000)
            self.send_response(207)
            self.send_header("Content-Length", str(len(xml)))
            self.end_headers()
            self.wfile.write(xml)

        def do_GET(self):
            if self.path != "/" + last or self.headers.get("If-Match") != '"v1"':
                print("unexpected catalog data request", self.path[:40], flush=True)
                self.send_error(412)
                return
            time.sleep(args.delay_ms / 1000)
            start, end = map(int, self.headers["Range"].split("=")[1].split("-"))
            chunk = content[start:end + 1]
            self.send_response(206)
            self.send_header("ETag", '"v1"')
            self.send_header("Content-Range", f"bytes {start}-{end}/{len(content)}")
            self.send_header("Content-Length", str(len(chunk)))
            self.end_headers()
            self.wfile.write(chunk)

    auth = DummyAuthorizer()
    auth.add_user("fixture", "test-only", str(root), perm="elr")
    Directory.authorizer = auth
    with ExitStack() as services:
        ftp = FTPServer(("127.0.0.1", 0), Directory)
        services.callback(ftp.close_all)
        dav = services.enter_context(ThreadingHTTPServer(("127.0.0.1", 0), DAV))
        stopped = threading.Event()

        def serve_ftp():
            while not stopped.is_set():
                ftp.ioloop.loop(timeout=0.05, blocking=False)

        worker = threading.Thread(target=serve_ftp, daemon=True)
        worker.start()
        services.callback(worker.join, 5)
        services.callback(stopped.set)
        threading.Thread(target=dav.serve_forever, daemon=True).start()
        services.callback(dav.shutdown)
        ports = {"FTP": ftp.socket.getsockname()[1], "WebDAV": dav.server_port}
        for kind, port in ports.items():
            if args.kind and kind != args.kind:
                continue
            env = dict(os.environ, MOUNTLY_CATALOG_KIND=kind, MOUNTLY_CATALOG_PORT=str(port),
                       MOUNTLY_CATALOG_COUNT=str(args.count), MOUNTLY_CATALOG_MOUNT=str(int(args.mount)),
                       MOUNTLY_CATALOG_SHORT=str(int(args.short)))
            for iteration in range(args.repeat):
                print(f"Catalog {kind} trial {iteration + 1}/{args.repeat}", flush=True)
                env["MOUNTLY_CATALOG_TRIAL"] = str(iteration + 1)
                command = ["swift", "test", "-c", args.configuration, "--filter", "protocolCatalog"]
                if args.skip_build:
                    command.append("--skip-build")
                result = subprocess.run(command, env=env, timeout=480, stdout=subprocess.PIPE,
                                        stderr=subprocess.STDOUT, text=True)
                print(result.stdout, flush=True)
                result.check_returncode()
                args.skip_build = True
                assert "PASS catalog" in result.stdout
                if args.mount and not args.short:
                    sessions = re.search(r"Image sessions \w+ opened=(\d+) requests=(\d+)", result.stdout)
                    assert sessions, "Missing local bridge measurements"
                    opened, requests = map(int, sessions.groups())
                    assert "failed=0 status=0" in result.stdout, "Image response failed"
                    # Stop a regression before a repeated mount can fill the local port range.
                    assert opened <= max(32, requests // 8), "Disk image connections not reused"
            print(f"PASS catalog repetitions {kind} {args.repeat}", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--configuration", choices=("debug", "release"), default="release")
    parser.add_argument("--count", type=int, default=100000)
    parser.add_argument("--delay-ms", type=int, default=0)
    parser.add_argument("--kind", choices=["FTP", "WebDAV"])
    parser.add_argument("--mount", action="store_true")
    parser.add_argument("--repeat", type=int, default=1)
    parser.add_argument("--short", action="store_true")
    parser.add_argument("--skip-build", action="store_true")
    options = parser.parse_args()
    if not 1 <= options.repeat <= 50:
        parser.error("use 1 to 50 trials")
    if not 4096 < options.count <= 100000 or not 0 <= options.delay_ms <= 2000:
        parser.error("use 4097 to 100000 entries and 0 to 2000 ms")
    with tempfile.TemporaryDirectory(prefix="mountly-list-") as base:
        measure(Path(base), options)
