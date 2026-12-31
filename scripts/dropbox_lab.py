"""Offline Dropbox contract. This server receives only synthetic fixture values."""

import argparse
import base64
from collections import Counter
from hashlib import sha256
from http.server import BaseHTTPRequestHandler
from loopback_server import ThreadingHTTPServer
import json
import os
import re
import subprocess
from threading import Event, Lock, Thread
import time
from urllib.parse import parse_qs

from test_resources import watching

KEY = "exampleAppKey123"
USER = "dbid:Example-dummy_12345"
SCOPE = "account_info.read files.metadata.read files.content.read"
REV = "a1c10ce0dd78"
BLOCK = 4 << 20
DATA = bytes(range(256)) * (5 * 4096) + bytes(range(17))
HASH = sha256(
    b"".join(sha256(DATA[n : n + BLOCK]).digest() for n in range(0, len(DATA), BLOCK))
).hexdigest()
META = dict(
    name="Data.bin",
    size=len(DATA),
    rev=REV,
    content_hash=HASH,
    server_modified="2025-03-01T10:00:00Z",
    is_downloadable=True,
)
COUNTS = Counter()
CHALLENGES = set()
LOCK = Lock()
NAVIGATING = Event()
DOWNLOADING = Event()
ERRORS = []


def mark(which, name):
    with LOCK:
        COUNTS[which, name] += 1
        return COUNTS[which, name]


class DropboxFixture(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def handle_one_request(self):
        # A rejected range can close the keep-alive connection while
        # BaseHTTPRequestHandler is already waiting for the next request.
        try:
            super().handle_one_request()
        except ConnectionResetError:
            self.close_connection = True

    def response(self, code, body=b"", headers=()):
        self.send_response(code)
        self.send_header("Content-Length", str(len(body)))
        for k, v in headers:
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    def reply(self, body, status=200):
        self.response(status, json.dumps(body).encode(), [("Content-Type", "application/json")])

    def do_POST(self):
        try:
            self.handle_test()
        except (BrokenPipeError, ConnectionResetError):
            pass
        except Exception as failure:
            ERRORS.append(
                (self.path, type(failure).__name__, failure.__traceback__.tb_next.tb_lineno)
            )
            self.close_connection = True

    def handle_test(self):
        n = int(self.headers["Content-Length"])
        assert 0 <= n < 131072
        body = self.rfile.read(n)
        if self.path == "/oauth2/token":
            assert self.headers["Authorization"] is None
            assert self.headers["Content-Type"] == "application/x-www-form-urlencoded"
            return self.grant(body)
        match = re.fullmatch(
            r"Bearer sample-(\w+)-(first|fresh)", self.headers["Authorization"] or ""
        )
        assert match
        mode, lease = match.groups()
        if self.path == "/2/users/get_current_account":
            assert json.loads(body) is None
            mark(mode, "identity")
            return self.reply(
                dict(
                    email="info@example.invalid",
                    email_verified=mode != "unverified",
                    account_id=USER if mode != "other" else USER + "2",
                    disabled=False,
                )
            )
        if self.path == "/2/auth/token/revoke":
            assert json.loads(body) is None
            mark(mode, "revoke")
            return self.reply(None)
        if self.path == "/2/files/download":
            return self.download(mode, lease, body)
        if self.path == "/2/files/list_folder":
            arg = json.loads(body)
            if arg["path"] == "/Equipe":
                return self.reply(dict(entries=[], cursor="done", has_more=False))
            assert arg == {
                "path": "",
                "recursive": False,
                "limit": 1000,
                "include_non_downloadable_files": False,
            }
            mark(mode, "list")
            if mode == "browse":
                assert DOWNLOADING.wait(timeout=4), "Streaming was blocked"
                NAVIGATING.set()
            if mode == "denied":
                return self.reply({"error": "fake-private-value"}, 403)
            if mode == "throttle":
                return self.reply({"error": "fake-private-value"}, 429)
            if mode == "always401" or (mode == "expired" and lease == "first"):
                return self.reply({"error": "expired_access_token"}, 401)
            if mode == "redirect":
                return self.response(307, headers=[("Location", "/forbidden")])
            return self.reply(
                dict(entries=[{".tag": "file", **META}], cursor="next", has_more=True)
            )
        if self.path == "/2/files/list_folder/continue":
            assert json.loads(body) == {"cursor": "next"}
            mark(mode, "continue")
            if mode == "broken":
                return self.response(200, b'{"entries":[')
            if mode == "repeat":
                return self.reply(dict(entries=[], cursor="next", has_more=True))
            return self.reply(
                dict(entries=[{".tag": "folder", "name": "Equipe"}], cursor="last", has_more=False)
            )
        raise AssertionError("Unknown API call")

    def initial_grant(self, mode):
        return self.reply(
            dict(
                access_token="sample-" + mode + "-first",
                expires_in=14400,
                scope=SCOPE + (" files.content.write" if mode == "excess" else ""),
                account_id=USER,
                token_type="Bearer",
                refresh_token="refresh-" + mode,
            )
        )

    def grant(self, body):
        values = parse_qs(body.decode(), strict_parsing=True)
        assert values["client_id"] == [KEY]
        if values["grant_type"] == ["authorization_code"]:
            assert set(values) == {"client_id", "grant_type", "code", "code_verifier"}
            mode, challenge = values["code"][0].split("|")
            computed = (
                base64.urlsafe_b64encode(sha256(values["code_verifier"][0].encode()).digest())
                .rstrip(b"=")
                .decode()
            )
            assert challenge == computed
            with LOCK:
                assert challenge not in CHALLENGES
                CHALLENGES.add(challenge)
            mark(mode, "grant")
            if mode == "cancel":
                time.sleep(0.45)
            if mode == "invalid":
                return self.reply({"error": "invalid_grant"}, 400)
            return self.initial_grant(mode)
        assert values["grant_type"] == ["refresh_token"]
        assert values["scope"] == [SCOPE]
        assert set(values) == {"client_id", "grant_type", "refresh_token", "scope"}
        mode = values["refresh_token"][0].removeprefix("refresh-")
        mark(mode, "renew")
        if mode == "race":
            time.sleep(0.15)
        if mode == "revoked":
            return self.reply({"error": "invalid_grant"}, 400)
        return self.reply(
            dict(
                access_token="sample-" + mode + "-fresh",
                expires_in=14400,
                token_type="bearer",
                scope=SCOPE if mode != "broader" else SCOPE + " sharing.write",
            )
        )

    def download(self, mode, lease, body):
        assert not body
        assert json.loads(self.headers["Dropbox-API-Arg"]) == {"path": "rev:" + REV}
        match = re.fullmatch(r"bytes=(\d+)-(\d+)", self.headers["Range"] or "")
        assert match
        start, end = map(int, match.groups())
        assert start <= end < len(DATA)
        mark(mode, "download")
        if mode == "read401" and lease == "first":
            return self.reply({"error": "expired_access_token"}, 401)
        data = DATA[start : end + 1]
        meta = META.copy()
        if mode == "revision":
            meta["rev"] = REV + "a"
        if mode == "wrongsize":
            meta["size"] += 1
        if mode == "wronghash":
            meta["content_hash"] = "0" * 64
        if mode.startswith("split") and start > 0:
            mark(mode, "resumed")
            if mode == "splitbad":
                data = data[:-1] + bytes([data[-1] ^ 1])
        if mode == "corrupt":
            data = data[:-1] + bytes([255 - data[-1]])
        if mode == "truncate":
            data = data[:-1]
        headers = [] if mode == "missing" else [("Dropbox-API-Result", json.dumps(meta))]
        if mode == "duplicate":
            headers *= 2
        if mode == "encoded":
            headers.append(("Content-Encoding", "gzip"))
            data = b"X" * len(data)
        if mode == "doublecoding":
            headers += [("Content-Encoding", "identity"), ("Content-Encoding", "br")]
            data = b"X" * len(data)
        if mode == "ignored":
            return self.response(200, data, headers)
        if mode == "wrongstart":
            start += 1
        headers.append(("Content-Range", f"bytes {start}-{end}/{len(DATA)}"))
        if mode == "disconnect":
            self.send_response(206)
            self.send_header("Content-Length", str(len(data)))
            for k, v in headers:
                self.send_header(k, v)
            self.end_headers()
            self.wfile.write(data[:100000])
            self.close_connection = True
            return
        if mode == "browse":
            DOWNLOADING.set()
            assert NAVIGATING.wait(timeout=4), "Listing blocked by stream"
        self.response(206, data, headers)


class Server(ThreadingHTTPServer):
    request_queue_size = 32


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--skip-build", action="store_true")
    parser.add_argument("--sanitize", choices=("thread", "address"))
    args = parser.parse_args()
    command = ["swift", "test", "--filter", "dropboxLaboratory"]
    if args.skip_build:
        command.append("--skip-build")
    if args.sanitize:
        command.extend(["--sanitize", args.sanitize])
        if args.sanitize == "thread":
            command.extend(["--scratch-path", ".build/tsan-rc"])
    with watching(), Server(("127.0.0.1", 0), DropboxFixture) as service:
        worker = Thread(target=service.serve_forever, daemon=True)
        worker.start()
        try:
            env = dict(os.environ, MOUNTLY_DROPBOX_FIXTURE=str(service.server_port))
            subprocess.run(command, env=env, check=True, timeout=480)
        finally:
            service.shutdown()
            worker.join()
            if ERRORS:
                print("Unexpected fixture calls", ERRORS)
    assert not ERRORS
    for case, metric, n in [
        ("race", "renew", 1),
        ("race", "identity", 1),
        ("race", "list", 8),
        ("expired", "renew", 1),
        ("expired", "list", 2),
        ("read401", "download", 2),
        ("always401", "renew", 1),
        ("always401", "list", 2),
        ("revoked", "renew", 1),
        ("revoked", "list", 0),
        ("excess", "identity", 0),
        ("throttle", "list", 1),
        ("cancel", "identity", 0),
        ("redirect", "list", 1),
        ("browse", "download", 1),
        ("splitgood", "resumed", 1),
        ("splitbad", "resumed", 1),
        ("disconnect", "download", 1),
        ("resetsession", "download", 1),
        ("ok", "revoke", 1),
        ("ok", "renew", 0),
        ("other", "list", 0),
        ("broader", "list", 0),
    ]:
        assert COUNTS[case, metric] == n, (case, metric, COUNTS[case, metric], n)
    print(
        "PASS Dropbox mock, PKCE, read-only scopes, concurrent refresh, no redirect, pinned downloads and revocation"
    )
