"""Interrupted directory transfers and remounts against disposable loopback services."""
import argparse
import asyncio
from contextlib import ExitStack
from http.server import BaseHTTPRequestHandler
from loopback_server import ThreadingHTTPServer
import io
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
from fixture_protocols import DIRECT, IMPLICIT_FTPS, read_propfind


HOST = "127.0.0.1"


class Series:
    def __init__(self, *faults):
        self.faults = faults
        self.seen = []
        self.marker = None
        self.signal = None
        self.points = []
        self.fallback = False
        self.stale_pages = []
        self.warm_connection = None
        self.reused = False

    @property
    def responses(self):
        # A buffered FTP directory read may discard one interrupted LIST.
        # Distinguish a second abort from a torn retry and a torn first LIST.
        attempts = {"abort-twice": ("abort", "abort"),
                    "abort-then-torn": ("abort", "torn-success")}
        return [response for fault in self.faults for response in attempts.get(fault, (fault,))]

    def point(self):
        value = "current"
        if self.marker and self.marker.exists():
            value = self.marker.read_text() or "changed"
        if self.fallback:
            value = "fallback"
        self.points.append(value)
        return value

    def next(self, connection=None):
        index = len(self.seen)
        responses = self.responses
        value = responses[index] if index < len(responses) else "complete"
        if self.marker and self.marker.exists():
            value = "changed"
        if value == "late-reuse":
            assert connection is not None
            if self.warm_connection is None:
                self.warm_connection = connection
                return "complete"
            self.reused = connection is self.warm_connection
            self.warm_connection = None
        self.seen.append(value)
        if self.signal and value.startswith("late-"):
            marker = self.signal.with_suffix("." + value)
            marker.touch()
            deadline = time.monotonic() + 15
            release = Path(str(marker) + ".release")
            while not release.exists():
                if time.monotonic() > deadline:
                    raise TimeoutError("Session did not change during " + value)
                time.sleep(0.005)
            return "complete"
        if self.signal and value in ("cancel", "session"):
            self.signal.with_suffix("." + value).touch()
            time.sleep(0.35)
            return "complete"
        return value


# Let each path exercise its own transport while the old connection
# stays silent. Only the session-reads fixture serves these files.
SILENT = {"silent.bin": (".silent", ".resume"), "file-000000.txt": (".buffer", ".release")}


def listing_server(handler, plan, text, pause):
    class Interrupt(handler):
        abort_listing = False

        def ftp_RETR(self, path):
            if plan.signal and Path(path).name in SILENT:
                self.respond("150 Opening data connection.")
                print("SILENT_RETR", self.protocol_name, self.remote_port, flush=True)
                plan.signal.with_suffix(SILENT[Path(path).name][0]).touch()
                return
            return super().ftp_RETR(path)

        def ftp_LIST(self, path):
            if os.path.isfile(path):
                mode = plan.point()
                time.sleep(pause)
                if mode == "fallback":
                    self.respond("502 Individual listing unsupported.")
                    return
                row = text[text.rindex(b"-rw-r--r--"):]
                if mode == "changed":
                    row = row.replace(b"65536", b"65537", 1)
                elif mode == "other":
                    row = row.replace(b"file-", b"else-")
                elif mode == "torn":
                    row = row[:-4]
                elif mode == "duplicate":
                    row += row
                self.push_dtp_data(row, isproducer=False, cmd="LIST")
                return path
            mode = plan.next(self)
            time.sleep(pause)
            if mode == "complete":
                data = text
            elif mode == "changed":
                last = text.rindex(b"65536")
                data = text[:last] + b"65537" + text[last+5:]
            else:
                data = text[:text.index(b"file-000230") + 9]
            self.abort_listing = mode == "abort"
            # A torn final row may also arrive with an apparent 226.
            self.push_dtp_data(data, isproducer=False, cmd="LIST")
            return path

        def respond(self, message, *args, **kwargs):
            if self.abort_listing and message.startswith("226 "):
                self.abort_listing = False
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
    if options.session_reads:
        (root / "file-000000.txt").write_bytes(content)
        (root / "file-000001.txt").write_bytes(content)
        (root / "silent.bin").write_bytes(content)
        (root / "recovered.bin").write_bytes(content)
    modified = (int(time.time()) // 60 - 3) * 60 + 5
    os.utime(root / last, (modified, modified))
    delay = options.delay_ms / 1000
    rows = io.BytesIO()
    if not options.kind or any(kind in ("FTP", "FTPS", IMPLICIT_FTPS) for kind in options.kind):
        for n in range(size):
            rows.write(f"-rw-r--r-- 1 user group 65536 Dec 16 2025 file-{n:06}.txt\r\n".encode())
    rows = rows.getvalue()
    auth = DummyAuthorizer()
    auth.add_user("fixture", "test-only", str(root), perm="elr")
    FixtureFTP.authorizer = auth
    cert = configure_ftps(base, auth)
    ftp_faults = ("abort", "torn-success") if options.catalog else (
        "abort-twice", "abort-then-torn", "torn-success")
    plans = {name: Series(*ftp_faults) for name in ("FTP", "FTPS", IMPLICIT_FTPS)}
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
            async def open(self, path, pflags, attrs):
                name = path.split(b"/")[-1].decode("ascii", errors="replace")
                if options.session_reads and name in SILENT:
                    signal = plans["SFTP"].signal
                    marker, release = SILENT[name]
                    signal.with_suffix(marker).touch()
                    deadline = time.monotonic() + 8
                    while not signal.with_suffix(release).exists() and time.monotonic() < deadline:
                        await asyncio.sleep(0.01)
                return super().open(path, pflags, attrs)

            def format_user(self, uid):
                return "fixture"

            def format_group(self, gid):
                return "group"

            async def inspected(self):
                mode = plans["SFTP"].point()
                await asyncio.sleep(delay)
                if mode == "missing":
                    raise asyncssh.SFTPNoSuchFile("No longer present")
                return asyncssh.SFTPAttrs(
                    size=65536 + (mode == "changed"), uid=100, gid=100, permissions=0o100644,
                    atime=modified, mtime=0 if mode == "fallback" else modified + (mode == "second"))

            def stat(self, path):
                if path.split(b"/")[-1] == last.encode():
                    return self.inspected()
                return super().stat(path)

            def fstat(self, file_obj):
                if Path(os.fsdecode(file_obj.name)).name == last:
                    return self.inspected()
                return super().fstat(file_obj)

            async def scandir(self, path):
                mode = plans["SFTP"].next(self)
                await asyncio.sleep(delay)
                for i in range(size):
                    if i == 230 and mode not in ("complete", "changed"):
                        if mode == "disconnect":
                            self.connection.abort()
                        raise asyncssh.SFTPFailure("Interrupted directory read")
                    yield asyncssh.SFTPName(
                        filename=f"file-{i:06}.txt".encode(),
                        attrs=asyncssh.SFTPAttrs(size=65536 + (mode == "changed" and i == size-1),
                                                 uid=100, gid=100,
                                                 permissions=0o100644, atime=modified,
                                                 mtime=modified))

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
        duplicate_actions = ("duplicate-put", "duplicate-delete", "duplicate-move", "duplicate-copy")
        plans["S3"] = Series(*http_faults, "wrong-prefix", "wrong-token", "wrong-delimiter",
                             "duplicate-exact", "duplicate-version", "duplicate-page", *duplicate_actions)
        unexpected = []

        sent_partial = set()

        class Web(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def handle_one_request(self):
                self.interrupted = False
                try:
                    super().handle_one_request()
                except (BrokenPipeError, ConnectionResetError):
                    if not self.interrupted:
                        raise

            def listing(self, plan):
                index = len(plan.seen)
                mode = plan.next()
                # Record this request's fault. Another connection may start
                # while we wait for permission to send the obsolete answer.
                fault = plan.seen[index]
                self.interrupted = fault in ("cancel", "session") or fault.startswith("late-")
                return mode

            def do_PUT(self):
                unexpected.append(self.command)
                self.send_error(405)

            do_DELETE = do_POST = do_PUT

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
                read_propfind(self)
                one = self.path == "/" + last and self.headers.get("Depth") == "0"
                if one:
                    if self.headers.get("If-Match") != '"v1"':
                        self.send_error(412)
                        return
                    mode = plans["WebDAV"].point()
                    if mode == "fallback":
                        self.send_error(405)
                        return
                elif self.path == "/" and self.headers.get("Depth") == "1":
                    mode = self.listing(plans["WebDAV"])
                else:
                    self.send_error(400)
                    return
                head = b'<d:multistatus xmlns:d="DAV:">'
                tail = b"</d:multistatus>"

                def row(i):
                    tag = "v2" if i == size-1 and mode == "changed" else "v1"
                    return (f'<d:response><d:href>/file-{i:06}.txt</d:href><d:propstat><d:prop>'
                            f'<d:getcontentlength>65536</d:getcontentlength><d:getetag>"{tag}"</d:getetag>'
                            '</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>').encode()

                if one:
                    value = row(size-1)
                    if mode == "other":
                        value = row(0)
                    elif mode == "duplicate":
                        value += value
                    elif mode == "torn":
                        mode = "broken-xml"
                    self.page(head + value + tail, 207, mode)
                    return
                if mode not in ("complete", "changed"):
                    self.page(head + b"".join(row(i) for i in range(230)) + tail, 207, mode)
                    return
                self.complete_listing(head, tail, row)

            def complete_listing(self, head, tail, row):
                time.sleep(delay)
                self.send_response(207)
                self.send_header("Content-Length", str(len(head)+len(row(0))*size+len(tail)))
                self.send_header("Content-Type", "application/xml")
                self.end_headers()
                self.wfile.write(head)
                for start in range(0, size, 2048):
                    self.wfile.write(b"".join(row(i) for i in range(start, min(start+2048, size))))
                self.wfile.write(tail)

            def do_GET(self):
                url = urlsplit(self.path)
                file = url.path.split("/")[-1]
                if options.session_reads and file in ("recovered.bin", "file-000001.txt"):
                    if self.headers.get("If-Match") != '"v1"' or self.headers.get("Range") != "bytes=0-65535":
                        self.send_error(412)
                        return
                    self.send_response(206)
                    self.send_header("ETag", '"v1"')
                    self.send_header("Content-Range", "bytes 0-65535/65536")
                    self.send_header("Content-Length", str(len(content)))
                    self.end_headers()
                    self.wfile.write(content)
                    return
                if options.session_reads and file in SILENT:
                    name = "WebDAV" if url.path == "/" + file else "S3"
                    signal = plans[name].signal
                    marker, release = SILENT[file]
                    signal.with_suffix(marker).touch()
                    deadline = time.monotonic() + 8
                    while not signal.with_suffix(release).exists() and time.monotonic() < deadline:
                        time.sleep(0.01)
                    self.close_connection = True
                    return
                if url.path == "/listing-test/":
                    query = parse_qs(url.query, keep_blank_values=True)
                    if query.get("list-type") != ["2"] or query.get("delimiter") != ["/"]:
                        self.send_error(400)
                        return
                    offset = int(query.get("continuation-token", ["0"])[0])
                    mode = self.listing(plans["S3"]) if offset == 0 else plans["S3"].seen[-1]
                    if offset and mode.startswith("late-"):
                        plans["S3"].stale_pages.append((mode, offset))
                        mode = "complete"
                    # A real object could have occupied the missing slot. Do not
                    # deduplicate the reply and infer absence from the remainder.
                    if mode.startswith("duplicate-") and mode != "duplicate-page":
                        assert offset == 0
                        second = "v2" if mode == "duplicate-version" else "v1"
                        keys = ((8, "v1"), (8, second), (14, "v1"), (15, "v1"))
                        files = "".join(
                            f'<Contents><Key>slot-{key:02}.bin</Key><ETag>"{tag}"</ETag><Size>5</Size></Contents>'
                            for key, tag in keys)
                        data = ("<ListBucketResult><Prefix/><Delimiter>/</Delimiter>"
                                "<IsTruncated>false</IsTruncated><KeyCount>4</KeyCount>"
                                f"{files}</ListBucketResult>").encode()
                        return self.page(data, 200, mode)
                    # The other faults occur on page two. A complete XML tree
                    # cannot overrule the HTTP range metadata.
                    if offset == 0:
                        mode = "complete"
                    page_size = min(1000, int(query.get("max-keys", ["1000"])[0]))
                    end = min(size, offset + (page_size if mode == "complete" else 230))
                    more = end < size and mode == "complete"
                    next_token = f"<NextContinuationToken>{end}</NextContinuationToken>" if more else ""
                    files = "".join(
                        f'<Contents><Key>file-{n:06}.txt</Key><ETag>"v1"</ETag><Size>65536</Size></Contents>'
                        for n in range(offset, end))
                    if mode == "duplicate-page":
                        files = files.replace(f"file-{offset:06}.txt", "file-000008.txt", 1)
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
        if options.catalog:
            selected = [name for name in selected if name != "S3"]
        assert selected, "No selected protocols"
        for name in selected:
            plans[name].fallback = options.fallback
            if options.session_reads:
                plans[name].signal = base / ("request-" + name)
                plans[name].faults = ("late-list", "late-stat", "late-missing", "late-image", "late-snapshot",
                                     "late-resolve", "late-browse", "late-finder", "late-copy", "late-folder",
                                     "late-review")
                if name not in ("S3", "WebDAV"):
                    plans[name].faults += ("late-reuse",)
            if options.interrupt:
                plans[name].signal = base / ("request-" + name)
                plans[name].faults += ("cancel", "session")
            if options.changed:
                plans[name].marker = base / ("changed-" + name)
        payload = [dict(kind=name, port=ports[name], faults=plans[name].faults) for name in selected]
        env = dict(os.environ, MOUNTLY_TEST_CA=str(cert), MOUNTLY_TEST_HOSTS=str(known),
                   MOUNTLY_LIST_CATALOG=str(int(options.catalog)), MOUNTLY_LIST_COLD=str(int(options.cold)),
                   MOUNTLY_LIST_FALLBACK=str(int(options.fallback)), MOUNTLY_LIST_FAULTS=str(int(options.item_faults)),
                   MOUNTLY_LIST_IDLE=str(options.idle), MOUNTLY_LIST_CHANGED=str(int(options.changed)),
                   MOUNTLY_LIST_SCRATCH=str(base),
                   MOUNTLY_LIST_LAB=json.dumps(payload), MOUNTLY_LIST_COUNT=str(size),
                   MOUNTLY_LIST_REPEAT=str(options.repeat), MOUNTLY_LIST_MOUNT=str(int(options.mount)))
        cmd = ["swift", "test", "-j", "4", "--filter", "interruptedCatalogRoundTrip"]
        if options.release:
            cmd.extend(["-c", "release"])
        if options.thread_sanitizer:
            cmd.extend(["--scratch-path", ".build/tsan-rc", "--sanitize=thread"])
        if options.optimized_lab:
            # Retain only the debug loopback trust store for isolated FTPS.
            # Never inject a lab CA into the installed app or the release build.
            cmd.extend(["--scratch-path", ".build/catalog-optimized", "-Xswiftc", "-O", "-Xcc", "-O2"])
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
            print("SEEN", name, plans[name].seen, "ITEM", plans[name].points, flush=True)
            if options.session_reads:
                print("STALE_PAGES", name, plans[name].stale_pages, flush=True)
        if process.returncode:
            raise subprocess.CalledProcessError(process.returncode, cmd)
        for name in selected:
            plan = plans[name]
            assert not plan.stale_pages, plan.stale_pages
            if options.session_reads:
                assert f"SILENT_BULK {name} " in report, name
                assert f"FRESH_BULK {name} 65536" in report, name
                assert f"FRESH_BUFFER {name} 65536" in report, name
                assert all(f"INTERRUPTED {name} {fault} true " in report for fault in plan.faults)
                if "late-reuse" in plan.faults:
                    assert plan.reused, f"{name} did not reuse the listing connection"
            responses = plan.responses
            assert plan.seen[:len(responses)+1] == responses + ["complete"], plan.seen
            assert all(f"REFUSED {name} {fault} " in report for fault in plan.faults)
            assert f"RECOVERED {name} faults={len(plan.faults)} entries={size}" in report
            if name in ("WebDAV", "S3"):
                assert name in sent_partial and f"REFUSED {name} partial-file " in report
            targeted = options.catalog and options.count > 4096 and (options.changed or options.cold)
            if targeted:
                assert plan.points, "Missing item query " + name
                if not options.fallback:
                    assert plan.seen[len(responses):] == ["complete"] * options.repeat, plan.seen
            if options.changed:
                if not targeted or options.fallback:
                    assert plan.seen[-1] == "changed"
                else:
                    assert "changed" in plan.points
            if options.item_faults:
                faults = ("second", "fallback", "missing") if name == "SFTP" else ("other", "torn", "duplicate")
                if name == "WebDAV":
                    faults += ("partial-code", "partial-header", "partial-trailer")
                for failure in faults:
                    assert failure in plan.points and f"PASS refused {failure} for {name}" in report
                assert f"PASS changed catalog during recheck {name}" in report
            if options.mount:
                assert report.count(f"IMAGE {name} opens=") == options.repeat
        if "S3" in selected:
            assert not unexpected, unexpected
            print("PASS ambiguous S3 listings, no PUT, DELETE, POST or partial cache", flush=True)
        print("PASS interrupted listings", ",".join(selected), size, options.delay_ms, flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--count", type=int, default=3007)
    parser.add_argument("--delay-ms", type=int, default=0)
    parser.add_argument("--kind", choices=DIRECT, action="append")
    parser.add_argument("--mount", action="store_true")
    parser.add_argument("--catalog", action="store_true", help="Use the large catalog on non-S3 protocols")
    parser.add_argument("--interrupt", action="store_true", help="Cancel or invalidate a live listing")
    parser.add_argument("--session-reads", action="store_true",
                        help="Reset a live session before a complete directory response")
    parser.add_argument("--changed", action="store_true", help="Change metadata on the next refresh")
    parser.add_argument("--item-faults", action="store_true", help="Return incorrect per-file metadata")
    parser.add_argument("--fallback", action="store_true", help="Server has no individual metadata support")
    parser.add_argument("--cold", action="store_true", help="Expire directory metadata before copying the file")
    parser.add_argument("--idle", type=int, default=0)
    build = parser.add_mutually_exclusive_group()
    build.add_argument("--release", action="store_true")
    build.add_argument("--thread-sanitizer", action="store_true")
    build.add_argument("--optimized-lab", action="store_true")
    parser.add_argument("--repeat", type=int, default=1, help="mount and verify the same catalog again")
    parser.add_argument("--skip-build", action="store_true")
    opts = parser.parse_args()
    if opts.session_reads and opts.catalog:
        parser.error("Use --interrupt for packed directory catalogs")
    if not 1 <= opts.repeat <= 50 or (opts.repeat > 1 and not opts.mount):
        parser.error("Use --mount and 1–50 repetitions")
    if opts.release and (not opts.kind or any(k in ("FTPS", IMPLICIT_FTPS) for k in opts.kind)):
        parser.error("Choose --kind FTP, SFTP, WebDAV or S3 for release. Use --optimized-lab for FTPS.")
    if opts.item_faults and (not opts.changed or not opts.cold or opts.fallback or opts.count <= 4096):
        parser.error("--item-faults requires --changed --cold and more than 4096 entries, without --fallback")
    if opts.fallback and (not opts.catalog or opts.count <= 4096):
        parser.error("--fallback requires --catalog and more than 4096 entries")
    if opts.cold and not (opts.mount and opts.catalog):
        parser.error("--cold requires --mount --catalog")
    if ((opts.interrupt or opts.changed or opts.idle) and not opts.catalog) or not 0 <= opts.idle <= 600:
        parser.error("--interrupt, --changed and --idle 0–600 require --catalog")
    if opts.catalog and opts.kind and "S3" in opts.kind:
        parser.error("Use large_catalog.py to exercise S3")
    if not 2001 <= opts.count <= (1000000 if opts.catalog else 100000) or not 0 <= opts.delay_ms <= 500:
        parser.error("Use 2001–100000 files (1000000 with --catalog) and 0–500 ms delay")
    with tempfile.TemporaryDirectory(prefix="mountly-lists-") as scratch:
        asyncio.run(run(Path(scratch), opts))
