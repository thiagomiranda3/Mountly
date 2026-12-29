"""Interrupted directory transfers and remounts against disposable loopback services."""
import argparse
import asyncio
from contextlib import ExitStack
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import threading
import time
from urllib.parse import parse_qs, urlsplit

import asyncssh
from pyftpdlib.authorizers import DummyAuthorizer
from pyftpdlib.servers import FTPServer

from fixtures import FixtureFTP, FixtureFTPS, ImplicitFTPS, SSH, configure_ftps
from fixture_protocols import DIRECT, IMPLICIT_FTPS


HOST = "127.0.0.1"


class Series:
    def __init__(self, *faults):
        self.faults = faults
        self.seen = []

    def next(self):
        index = len(self.seen)
        value = self.faults[index] if index < len(self.faults) else "complete"
        self.seen.append(value)
        return value


def listing_server(handler, plan, text, pause):
    class Interrupt(handler):
        abort_transfer = False

        def ftp_LIST(self, path):
            mode = plan.next()
            time.sleep(pause)
            if mode == "complete":
                data = text
            else:
                data = text[:text.index(b"file-000230") + 9]
            self.abort_transfer = mode == "abort"
            # One transfer ends in a 426, one in an apparent 226 even
            # though the last name has been torn in the middle.
            self.push_dtp_data(data, isproducer=False, cmd="LIST")
            return path

        def respond(self, message, *args, **kwargs):
            if self.abort_transfer and message.startswith("226 "):
                self.abort_transfer = False
                message = "426 Directory transfer aborted."
            super().respond(message, *args, **kwargs)
    return FTPServer((HOST, 0), Interrupt)


async def run(base, options):
    root = base / "public"
    root.mkdir()
    size = options.count
    last = f"file-{size - 1:06}.txt"
    content = bytes(i % 251 for i in range(65536))
    (root / last).write_bytes(content)
    delay = options.delay_ms / 1000
    rows = b"".join(f"-rw-r--r-- 1 user group 65536 Dec 16 2025 file-{n:06}.txt\r\n".encode()
                    for n in range(size))
    auth = DummyAuthorizer()
    auth.add_user("fixture", "test-only", str(root), perm="elr")
    FixtureFTP.authorizer = auth
    cert = configure_ftps(base, auth)
    plans = {name: Series("abort", "torn-success") for name in ("FTP", "FTPS", IMPLICIT_FTPS)}
    ports = {}
    known = base / "known"
    with ExitStack() as cleanup:
        for handler in (FixtureFTP, FixtureFTPS, ImplicitFTPS):
            name = handler.protocol_name
            ftp = listing_server(handler, plans[name], rows, delay)
            cleanup.callback(ftp.close_all)
            ports[name] = ftp.socket.getsockname()[1]
        stopped = threading.Event()

        def pump():
            while not stopped.is_set():
                ftp.ioloop.loop(timeout=0.05, blocking=False)

        worker = threading.Thread(target=pump, daemon=True)
        worker.start()
        cleanup.callback(worker.join, 5)
        cleanup.callback(stopped.set)
        plans["SFTP"] = Series("abort", "disconnect")

        class Files(asyncssh.SFTPServer):
            def format_user(self, uid):
                return "fixture"

            def format_group(self, gid):
                return "group"

            async def scandir(self, path):
                mode = plans["SFTP"].next()
                await asyncio.sleep(delay)
                for i in range(size):
                    if i == 230 and mode != "complete":
                        if mode == "disconnect":
                            self.connection.abort()
                        raise asyncssh.SFTPFailure("Interrupted directory read")
                    yield asyncssh.SFTPName(
                        filename=f"file-{i:06}.txt".encode(),
                        attrs=asyncssh.SFTPAttrs(size=65536, uid=100, gid=100,
                                                 permissions=0o100644, atime=1730000000,
                                                 mtime=1730000000))

        key = asyncssh.generate_private_key("ssh-ed25519")
        SSH.expired = base / "expired"
        SSH.testKey = None
        ssh = await asyncssh.create_server(SSH, HOST, 0, server_host_keys=[key],
                                           sftp_factory=lambda c: Files(c, chroot=str(root)))
        cleanup.callback(ssh.close)
        ports["SFTP"] = ssh.get_port()
        known.write_text(f"[{HOST}]:{ssh.get_port()} " + key.export_public_key().decode())
        http_faults = ("interrupted", "partial-code", "partial-header", "partial-trailer", "broken-xml")
        plans["WebDAV"] = Series(*http_faults)
        plans["S3"] = Series(*http_faults, "wrong-prefix", "wrong-token", "wrong-delimiter")

        sent_partial = set()

        class Web(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def page(self, data, status, mode):
                time.sleep(delay)
                if mode == "partial-trailer":
                    self.protocol_version = "HTTP/1.1"
                    self.send_response(status)
                    self.send_header("Transfer-Encoding", "chunked")
                    self.send_header("Trailer", "Content-Range")
                    self.send_header("Connection", "close")
                    self.end_headers()
                    self.wfile.write(f"{len(data):x}\r\n".encode() + data + b"\r\n0\r\n")
                    self.wfile.write(f"Content-Range: bytes 0-{len(data)-1}/{len(data)+128}\r\n\r\n".encode())
                    return
                self.send_response(206 if mode == "partial-code" else status)
                if mode == "partial-header":
                    self.send_header("Content-Range", f"bytes 0-{len(data)-1}/{len(data)+128}")
                if mode == "broken-xml":
                    data = data[:-7]
                self.send_header("Content-Length", str(len(data)))
                self.send_header("Content-Type", "application/xml")
                self.end_headers()
                if mode == "interrupted":
                    self.wfile.write(data[:len(data) // 2])
                    self.connection.shutdown(socket.SHUT_RDWR)
                    self.close_connection = True
                    return
                self.wfile.write(data)

            def do_PROPFIND(self):
                if self.path != "/" or self.headers.get("Depth") != "1":
                    self.send_error(400)
                    return
                mode = plans["WebDAV"].next()
                limit = size if mode == "complete" else 230
                data = b'<d:multistatus xmlns:d="DAV:">' + b"".join(
                    (f'<d:response><d:href>/file-{i:06}.txt</d:href><d:propstat><d:prop>'
                     '<d:getcontentlength>65536</d:getcontentlength><d:getetag>"v1"</d:getetag>'
                     '</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>').encode()
                    for i in range(limit)) + b"</d:multistatus>"
                self.page(data, 207, mode)

            def do_GET(self):
                url = urlsplit(self.path)
                if url.path == "/listing-test/":
                    query = parse_qs(url.query, keep_blank_values=True)
                    if query.get("list-type") != ["2"] or query.get("delimiter") != ["/"]:
                        self.send_error(400)
                        return
                    offset = int(query.get("continuation-token", ["0"])[0])
                    mode = plans["S3"].next() if offset == 0 else plans["S3"].seen[-1]
                    # First page is always intact. Even a complete XML tree on
                    # the second page cannot overrule the HTTP range metadata.
                    if offset == 0:
                        mode = "complete"
                    end = min(size, offset + (1000 if mode == "complete" else 230))
                    more = end < size and mode == "complete"
                    next_token = f"<NextContinuationToken>{end}</NextContinuationToken>" if more else ""
                    files = "".join(
                        f'<Contents><Key>file-{n:06}.txt</Key><ETag>"v1"</ETag><Size>65536</Size></Contents>'
                        for n in range(offset, end))
                    token = "old" if mode == "wrong-token" else str(offset)
                    prefix = "elsewhere/" if mode == "wrong-prefix" else ""
                    separator = "|" if mode == "wrong-delimiter" else "/"
                    cursor = f"<ContinuationToken>{token}</ContinuationToken>" if offset else ""
                    scope = f"<Prefix>{prefix}</Prefix><Delimiter>{separator}</Delimiter>{cursor}"
                    data = (f"<ListBucketResult>{scope}<IsTruncated>{str(more).lower()}</IsTruncated>"
                            f"<KeyCount>{end-offset}</KeyCount>{files}{next_token}</ListBucketResult>").encode()
                    return self.page(data, 200, mode)
                if (url.path not in ("/" + last, "/listing-test/" + last)
                        or self.headers.get("If-Match") != '"v1"'
                        or self.headers.get("Range") != "bytes=0-65535"):
                    self.send_error(412)
                    return
                time.sleep(delay)
                name = "S3" if url.path.startswith("/listing-test/") else "WebDAV"
                if name not in sent_partial:
                    sent_partial.add(name)
                    self.send_response(200)
                    self.send_header("ETag", '"v1"')
                    self.send_header("Content-Range", "bytes 0-65535/65537")
                    self.send_header("Content-Length", str(len(content)))
                    self.end_headers()
                    self.wfile.write(b"!" * len(content))
                    return
                self.send_response(206)
                self.send_header("ETag", '"v1"')
                self.send_header("Content-Range", "bytes 0-65535/65536")
                self.send_header("Content-Length", str(len(content)))
                self.end_headers()
                self.wfile.write(content)

        server = cleanup.enter_context(ThreadingHTTPServer((HOST, 0), Web))
        threading.Thread(target=server.serve_forever, args=(0.05,), daemon=True).start()
        cleanup.callback(server.shutdown)
        ports["S3"] = ports["WebDAV"] = server.server_port
        selected = [name for name in DIRECT if name in ports and (not options.kind or name in options.kind)]
        assert selected, "No selected protocols"
        payload = [dict(kind=name, port=ports[name], faults=plans[name].faults) for name in selected]
        env = dict(os.environ, MOUNTLY_TEST_CA=str(cert), MOUNTLY_TEST_HOSTS=str(known),
                   MOUNTLY_LIST_LAB=json.dumps(payload), MOUNTLY_LIST_COUNT=str(size),
                   MOUNTLY_LIST_REPEAT=str(options.repeat), MOUNTLY_LIST_MOUNT=str(int(options.mount)))
        cmd = ["swift", "test", "-j", "4", "--filter", "interruptedCatalogRoundTrip"]
        if options.skip_build:
            cmd.append("--skip-build")
        process = await asyncio.create_subprocess_exec(
            *cmd, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        try:
            output, _ = await asyncio.wait_for(process.communicate(), 900)
        except BaseException:
            if process.returncode is None:
                process.terminate()
                await process.wait()
            raise
        report = output.decode(errors="replace")
        print(report, flush=True)
        for name in selected:
            print("SEEN", name, plans[name].seen, flush=True)
        if process.returncode:
            raise subprocess.CalledProcessError(process.returncode, cmd)
        for name in selected:
            plan = plans[name]
            assert plan.seen[:len(plan.faults)+1] == list(plan.faults) + ["complete"]
            assert all(f"REFUSED {name} {fault} " in report for fault in plan.faults)
            assert f"RECOVERED {name} faults={len(plan.faults)} entries={size}" in report
            if name in ("WebDAV", "S3"):
                assert name in sent_partial and f"REFUSED {name} partial-file " in report
            if options.mount:
                assert report.count(f"IMAGE {name} opens=") == options.repeat
        print("PASS interrupted listings", ",".join(selected), size, options.delay_ms, flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--count", type=int, default=3007)
    parser.add_argument("--delay-ms", type=int, default=0)
    parser.add_argument("--kind", choices=DIRECT, action="append")
    parser.add_argument("--mount", action="store_true")
    parser.add_argument("--repeat", type=int, default=1, help="mount and verify the same catalog again")
    parser.add_argument("--skip-build", action="store_true")
    opts = parser.parse_args()
    if not 1 <= opts.repeat <= 50 or (opts.repeat > 1 and not opts.mount):
        parser.error("Use --mount and 1–50 repetitions")
    if not 2001 <= opts.count <= 100000 or not 0 <= opts.delay_ms <= 500:
        parser.error("Use 2001–100000 files and 0–500 ms delay")
    with tempfile.TemporaryDirectory(prefix="mountly-lists-") as scratch:
        asyncio.run(run(Path(scratch), opts))
