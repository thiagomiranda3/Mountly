"""Measure complete listings and budget failures using generated loopback FTP, SFTP and WebDAV data."""
import argparse
import asyncio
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


async def sftp_catalog(services, root, args, start):
    import asyncssh
    from fixtures import SSH

    class Files(asyncssh.SFTPServer):
        # Synthetic owners. Repeating a system account lookup per file
        # would measure the Mac's directory service instead of the client.
        def format_user(self, uid):
            return "user"

        def format_group(self, gid):
            return "group"

        async def scandir(self, path):
            began = time.monotonic()
            await asyncio.sleep(args.delay_ms / 1000)
            for i in range(args.count):
                stamp = start + 60 * i if args.vary_dates else start
                yield asyncssh.SFTPName(
                    filename=f"file-{i:06}.txt".encode(),
                    attrs=asyncssh.SFTPAttrs(size=65536, uid=100, gid=100,
                                             permissions=0o100644, atime=stamp, mtime=stamp))
            print(f"SFTP directory stream {time.monotonic() - began:.3f}s", flush=True)

    key = asyncssh.generate_private_key("ssh-ed25519")
    SSH.expired = root.parent / "expired"
    SSH.testKey = None
    server = await asyncssh.create_server(SSH, "127.0.0.1", 0, server_host_keys=[key],
                                          sftp_factory=lambda c: Files(c, chroot=str(root)))
    services.callback(server.close)
    known = root.parent / "known"
    known.write_text(f"[127.0.0.1]:{server.get_port()} " + key.export_public_key().decode())
    return server.get_port(), known


async def measure(root, args):
    last = f"file-{args.count - 1:06}.txt"
    content = b"X" * 65536
    (root / last).write_bytes(content)
    start = (int(time.time()) // 60 - args.count) * 60 if args.vary_dates else 1765843200
    end = start + 60 * (args.count - 1) if args.vary_dates else start
    os.utime(root / last, (end, end))

    def unix_row(i):
        stamp = time.strftime("%b %e %H:%M", time.gmtime(start + 60 * i)) if args.vary_dates else "Dec 16 2025"
        return f"-rw-r--r-- 1 user group 65536 {stamp} file-{i:06}.txt\r\n".encode()

    text = b"".join(map(unix_row, range(args.count))) if args.kind in (None, "FTP") else b""
    xml = (b'<d:multistatus xmlns:d="DAV:">' + b"".join(
        (f'<d:response><d:href>/file-{i:06}.txt</d:href><d:propstat><d:prop>'
         '<d:getcontentlength>65536</d:getcontentlength><d:getetag>"v1"</d:getetag>'
         '<d:getlastmodified>Tue, 16 Dec 2025 00:00:00 GMT</d:getlastmodified></d:prop>'
         '<d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>').encode()
        for i in range(args.count)) + b"</d:multistatus>") if args.kind in (None, "WebDAV") else b""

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
        if args.kind == "SFTP":
            ports["SFTP"], known = await sftp_catalog(services, root, args, start)
        for kind, port in ports.items():
            if args.kind and kind != args.kind:
                continue
            env = dict(os.environ, MOUNTLY_CATALOG_KIND=kind, MOUNTLY_CATALOG_PORT=str(port),
                       MOUNTLY_CATALOG_COUNT=str(args.count), MOUNTLY_CATALOG_MOUNT=str(int(args.mount)),
                       MOUNTLY_CATALOG_SHORT=str(int(args.short)))
            if kind == "SFTP":
                env["MOUNTLY_TEST_HOSTS"] = str(known)
            env.pop("MOUNTLY_CATALOG_FIRST", None)
            if args.vary_dates:
                env["MOUNTLY_CATALOG_FIRST"] = str(start)
            for iteration in range(args.repeat):
                print(f"Catalog {kind} trial {iteration + 1}/{args.repeat}", flush=True)
                env["MOUNTLY_CATALOG_TRIAL"] = str(iteration + 1)
                command = ["swift", "test", "-c", args.configuration, "--filter", "protocolCatalog"]
                if args.skip_build:
                    command.append("--skip-build")
                result = await asyncio.to_thread(
                    subprocess.run, command, env=env, timeout=480, stdout=subprocess.PIPE,
                    stderr=subprocess.STDOUT, text=True)
                print(result.stdout, flush=True)
                result.check_returncode()
                args.skip_build = True
                assert "PASS catalog" in result.stdout
                if args.vary_dates and not args.short:
                    assert f"Catalog times checked {kind} {args.count}" in result.stdout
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
    parser.add_argument("--kind", choices=["FTP", "SFTP", "WebDAV"])
    parser.add_argument("--vary-dates", action="store_true", help="one distinct recent minute per file")
    parser.add_argument("--mount", action="store_true")
    parser.add_argument("--repeat", type=int, default=1)
    parser.add_argument("--short", action="store_true")
    parser.add_argument("--skip-build", action="store_true")
    options = parser.parse_args()
    if not 1 <= options.repeat <= 50:
        parser.error("use 1 to 50 trials")
    if not 4096 < options.count <= 100000 or not 0 <= options.delay_ms <= 2000:
        parser.error("use 4097 to 100000 entries and 0 to 2000 ms")
    if options.vary_dates:
        if options.kind not in ("FTP", "SFTP"):
            parser.error("use --kind FTP or --kind SFTP with --vary-dates")
        # Keep exact UTC expectations independent of DST overlaps on the test host.
        os.environ["TZ"] = "UTC"
        time.tzset()
    with tempfile.TemporaryDirectory(prefix="mountly-list-") as base:
        root = Path(base) / "files"
        root.mkdir()
        asyncio.run(measure(root, options))
