"""A local Graph contract, two processes and an optional independent Alpine writer."""
import argparse
from collections import Counter
from contextlib import nullcontext
from hashlib import sha256
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import re
import socket
import subprocess
import tempfile
import threading
import time
import traceback
from urllib.parse import parse_qs, quote

PART = 5 << 20
SIZE = PART + 113
EDGES = {"byte": 1, "boundary": PART, "several": 3 * PART + 7}
LOCAL = b"M" * SIZE
OTHER = b"P" * SIZE
NAME = "Relatório 2026.bin"
DRIVE = "/graph/drives/Test"
FOLDER = DRIVE + "/items/Folder1"
DESTINATION = FOLDER + ":/" + quote(NAME)
SCOPE = "User.Read Files.ReadWrite.AppFolder"
BASE = "https://tenant.sharepoint.com"
CREATED = {}
CALLS = Counter()
ERRORS = []
PEERS = ("race", "identical", "replaced")
CONFLICT = {"error": {"code": "nameAlreadyExists"}}
ABSENT = {"error": {"code": "itemNotFound"}}


class GraphServer(ThreadingHTTPServer):
    request_queue_size = 32

    def handle_error(self, request, address):
        ERRORS.append(traceback.format_exc())


BLOCK = 64 << 10


def sample(index):
    # Mark each position independently, including offsets beyond 16 MiB.
    return index.to_bytes(8, "little") + bytes([index % 256]) * (BLOCK - 8)


class Graph(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    disable_nagle_algorithm = True

    def setup(self):
        super().setup()
        self.connection.settimeout(15)
        self.owner = None
        if self.server.connection_ms:
            time.sleep(self.server.connection_ms / 1000)

    def classify(self, kind, mode):
        # A reusable connection must never cross clients or leave read-only Graph.
        if self.owner is None:
            self.owner = (mode, kind)
            CALLS[mode, "connection-" + kind] += 1
        else:
            assert self.owner == (mode, kind) and kind == "graph"

    def log_message(self, *args):
        pass

    def response(self, status, body=b"", headers=()):
        self.send_response(status)
        self.send_header("Content-Length", str(len(body)))
        if self.owner == ("closed", "graph"):
            self.send_header("Connection", "close")
        for key, value in headers:
            self.send_header(key, value)
        self.end_headers()
        self.wfile.write(body)

    def json(self, body, status=200):
        self.response(status, json.dumps(body).encode(), [("Content-Type", "application/json")])

    def body(self, maximum):
        length = int(self.headers["Content-Length"])
        assert 0 < length <= maximum and not self.headers.get("Transfer-Encoding")
        data = self.rfile.read(length)
        assert len(data) == length
        return data

    def stall(self, mode):
        (self.server.signals / mode).touch(exist_ok=False)
        self.connection.settimeout(4)
        try:
            assert self.connection.recv(1) == b""
        except ConnectionResetError:
            pass
        CALLS[mode, "cancelled"] += 1

    def cut(self):
        self.close_connection = True
        self.connection.shutdown(socket.SHUT_RDWR)

    def mode(self):
        auth = self.headers["Authorization"]
        assert auth and auth.startswith("Bearer sample.") and not self.headers.get("Cookie")
        mode = auth.split(".", 1)[1]
        self.classify("graph" if self.command == "GET" else "create", mode)
        return mode

    def token(self):
        assert self.headers.get("Authorization") is None
        args = parse_qs(self.body(16384).decode(), strict_parsing=True)
        assert set(args) == {"client_id", "code", "code_verifier", "redirect_uri", "scope", "grant_type"}
        assert args["client_id"] == ["11111111-1234-4567-89ab-100000000001"]
        assert args["grant_type"] == ["authorization_code"] and args["scope"] == [SCOPE]
        assert args["redirect_uri"] == ["msauth.io.github.thiagomiranda3.Mountly://auth"]
        assert re.fullmatch(r"[\w-]{43}", args["code_verifier"][0])
        mode = args["code"][0]
        self.classify("identity", mode)
        CALLS[mode, "token"] += 1
        if mode == "stall-auth":
            return self.stall(mode)
        item = {"access_token": "sample." + mode, "token_type": "Bearer",
                "expires_in": 30 if mode == "expired" else 3600, "scope": SCOPE}
        if mode == "wide":
            item["scope"] += " Files.ReadWrite.All"
        if mode == "offline":
            item["refresh_token"] = "synthetic"
        self.json(item)

    @staticmethod
    def item(mode, different=False):
        return {"id": "Object1", "name": NAME, "file": {}, "eTag": '"changed"' if different else '"rev1"',
                "parentReference": {"driveId": "Test", "id": "Folder1"}, "size": EDGES.get(mode, SIZE)}

    def do_GET(self):
        if self.path.startswith("/bytes/read/"):
            return self.download()
        mode = self.mode()
        assert self.headers.get_all("Cache-Control") == ["no-cache"]
        assert len(self.headers.get_all("Authorization")) == 1
        if self.path == "/graph/me?$select=id,mail,userPrincipalName":
            CALLS[mode, "user"] += 1
            return self.json({"id": "someone" if mode == "account" else "test", "mail": "teste@example.invalid"})
        if self.path in (DRIVE + "/special/approot", FOLDER):
            CALLS[mode, "folder"] += 1
            assert CALLS[mode, "user"] == 1 and mode != "account"
            folder = {"id": "Folder1", "name": "Example", "folder": {}, "webUrl": BASE + "/Apps/Example",
                      "parentReference": {"driveId": "Test"}, "specialFolder": {"name": "approot"}}

            if mode.startswith("check-"):
                assert self.path == FOLDER, "must never recreate the app folder"
            if mode == "check-folder-gone":
                return self.json(ABSENT, 404)
            if mode == "check-moved":
                folder["id"] = "Different"
            if mode == "wrong-drive":
                folder["parentReference"]["driveId"] = "another"
            if mode == "shared":
                folder["remoteItem"] = {}
            if mode == "root-file":
                folder["file"] = {}
            if mode == "displaced" and self.path == FOLDER:
                folder["id"] = "moved"
            if mode == "stale" and CALLS[mode, "first"]:
                folder["name"] = "Replaced"
            return self.json(folder)
        if self.path == DESTINATION:
            CALLS[mode, "lookup"] += 1
            if mode == "refused":
                return self.json({"error": {"code": "accessDenied"}}, 403)
            if mode == "exists" or (mode == "between" and CALLS[mode, "first"]):
                CREATED[mode] = OTHER
            if mode in ("review", "review-cancel"):
                assert CREATED["lost"] == LOCAL
                CREATED[mode] = CREATED["lost"]
            if mode == "review-other":
                assert CREATED["race"] == OTHER
                CREATED[mode] = CREATED["race"]
            if mode in ("check-same", "check-changed"):
                assert CREATED["corrupt"] == LOCAL
                CREATED[mode] = CREATED["corrupt"]
            if mode == "check-other":
                CREATED[mode] = OTHER
            if mode not in CREATED or mode == "gone":
                return self.json(ABSENT, 404)
            return self.json(self.item(mode, mode in ("replaced", "check-changed") and CALLS[mode, "read"] > 0))
        assert self.path == DRIVE + "/items/Object1/content" and mode in CREATED
        location = f"https://files.1drv.com/read/{mode}?authkey=stub"
        if mode == "bad-cdn":
            location = "https://other.sharepoint.com/index"
        headers = [("Location", location)]
        if mode == "ambiguous":
            headers.append(("Location", location))
        self.response(302, headers=headers)

    def do_POST(self):
        if self.path == "/token":
            return self.token()
        assert self.path == DESTINATION + ":/createUploadSession"
        mode = self.mode()
        assert not mode.startswith("check-"), "attempt verification must never create a file"
        assert CALLS[mode, "lookup"] == 1 and mode not in CREATED
        body = json.loads(self.body(8192))
        assert body == {"item": {"name": NAME, "@microsoft.graph.conflictBehavior": "fail"}}
        CALLS[mode, "create"] += 1
        assert CALLS[mode, "create"] == 1
        if mode == "redirect":
            return self.response(307, headers=[("Location", "/forbidden")])

        url = f"https://upload.up.1drv.com/up/{mode}?authkey=stub"
        if mode == "wrong-host":
            url = "http://localhost.invalid/request"
        expiry = "2000-01-01T00:00:00Z" if mode == "expired-session" else "2099-01-30T18:05:05.123Z"
        self.json({"uploadUrl": url, "expirationDateTime": expiry, "nextExpectedRanges": ["0-"]})

    def peer(self, mode):
        assert mode in PEERS
        bytes_wanted = LOCAL if mode == "identical" else OTHER
        if self.server.lab is None:
            CREATED[mode] = bytes_wanted
            return
        from docker_lab import DOCKER, PYTHON, limits
        lab = self.server.lab
        peer = Path(__file__).with_name("onedrive_peer.py").read_bytes()
        result = subprocess.run([*DOCKER, "run", "-i", *limits(), "--label", lab.label,
                                 "--network", lab.name, "--entrypoint", "python", PYTHON,
                                 "-I", "-", str(self.server.server_port), mode],
                                input=peer, stdout=subprocess.PIPE, check=True, timeout=30)
        assert CREATED[mode] == bytes_wanted
        assert result.stdout.decode().strip() == sha256(bytes_wanted).hexdigest()
        print("PASS independent Alpine writer", mode, SIZE, "bytes", flush=True)

    def do_PUT(self):
        assert not self.headers.get("Authorization") and not self.headers.get("Cookie")
        peer = re.fullmatch(r"/peer/(race|identical|replaced)", self.path)
        if peer:
            mode = peer.group(1)
            assert self.server.lab is not None and CALLS[mode, "last"] == 1
            if mode == "replaced":
                assert CREATED[mode] == LOCAL and self.headers["If-Match"] == '"rev1"'
            else:
                assert mode not in CREATED and self.headers["If-None-Match"] == "*"
            value = self.body(SIZE)
            assert value == (LOCAL if mode == "identical" else OTHER)
            CREATED[mode] = value
            CALLS[mode, "peer"] += 1
            return self.json({"sha256": sha256(value).hexdigest()}, 201)

        mode = re.fullmatch(r"/bytes/up/([a-z-]+)\?authkey=stub", self.path).group(1)
        assert self.headers.get("Cache-Control") is None
        self.classify("send", mode)
        assert CALLS[mode, "create"] == 1 and mode not in CREATED
        span = self.headers["Content-Range"]
        size = EDGES.get(mode, SIZE)
        start = CALLS[mode, "accepted"]
        length = int(self.headers["Content-Length"])
        end = start + length
        assert 0 <= start < end <= size and span == f"bytes {start}-{end-1}/{size}"
        assert length <= (PART if start < PART * 2 else PART * 2)
        if end < size:
            assert length in (PART, PART * 2) and length % (320 << 10) == 0
        if mode == "measured":
            assert not self.headers.get("Transfer-Encoding")
            assert int(self.headers["Content-Length"]) == end - start
            assert start % BLOCK == end % BLOCK == 0
            for i in range(start // BLOCK, end // BLOCK):
                assert self.rfile.read(BLOCK) == sample(i), ("wrong block", i)
        else:
            assert self.body(PART * 2) == b"M" * (end-start)
        CALLS[mode, "accepted"] += length
        if end < size:
            CALLS[mode, "first"] += 1
            if mode == "stall-part":
                return self.stall(mode)
            return self.json({"nextExpectedRanges": ["1-" if mode == "bad-range" else f"{end}-"]}, 202)
        assert CALLS[mode, "lookup"] == 2
        CALLS[mode, "last"] += 1
        assert CALLS[mode, "last"] == 1
        if mode in ("race", "identical"):
            self.peer(mode)
            return self.json(CONFLICT, 409)
        if mode == "no-commit":
            return self.cut()
        if mode == "measured":
            CREATED[mode] = size
        else:
            CREATED[mode] = b"M" * size if mode in EDGES else LOCAL
        if mode == "stall-final":
            return self.stall(mode)
        if mode == "lost":
            return self.cut()
        if mode == "bad-receipt":
            return self.json({"unexpected": True}, 201)
        receipt = self.item(mode)
        if mode == "wrong-id":
            receipt["id"] = "Another"
        self.json(receipt, 201)

    def download(self):
        mode = re.fullmatch(r"/bytes/read/([a-z-]+)\?authkey=stub", self.path).group(1)
        assert not self.headers.get("Authorization") and not self.headers.get("Cookie")
        assert mode in CREATED and mode not in ("wrong-id", "ambiguous")
        self.classify("download", mode)
        body = CREATED[mode]
        if mode == "measured":
            self.send_response(200)
            self.send_header("Content-Length", str(body))
            self.end_headers()
            for index in range(body // BLOCK):
                self.wfile.write(sample(index))
            CALLS[mode, "read"] += 1
            return
        if mode == "replaced":
            self.peer(mode)
        CALLS[mode, "read"] += 1
        if mode == "review-cancel":
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            time.sleep(0.15)
            self.wfile.write(body[:512 << 10])
            return self.stall(mode)
        if mode == "stall-read":
            return self.stall(mode)
        if mode == "short":
            body = body[:-1]
        if mode == "corrupt":
            body = body[:-1] + b"X"
        self.response(200, body)


def verify(docker):
    assert CREATED["new"] == CREATED["lost"] == CREATED["once"] == LOCAL
    assert CREATED["race"] == CREATED["replaced"] == CREATED["between"] == CREATED["exists"] == OTHER
    assert CREATED["identical"] == LOCAL and "no-commit" not in CREATED
    for mode in ("offline", "wide", "expired"):
        assert not CALLS[mode, "user"]
    for mode in ("account", "offline", "wide", "expired"):
        assert not CALLS[mode, "folder"]
    for mode in ("wrong-drive", "shared", "root-file", "exists", "displaced", "local",
                 "review", "review-other", "review-missing", "refused"):
        assert not CALLS[mode, "create"] and not CALLS[mode, "first"]
    for mode in ("between", "bad-range", "stale", "expired-session", "wrong-host", "redirect"):
        assert not CALLS[mode, "last"]
    for mode in ("race", "identical", "wrong-id", "ambiguous", "gone", "bad-cdn", "no-commit"):
        assert CALLS[mode, "last"] == 1 and not CALLS[mode, "read"]
    for mode in ("new", "closed", "once", "lost", "bad-receipt", "corrupt", "short", "replaced"):
        assert CALLS[mode, "last"] == CALLS[mode, "read"] == 1
    assert CREATED["closed"] == LOCAL and CALLS["closed", "connection-graph"] == 11
    assert CALLS["review", "read"] == CALLS["review-other", "read"] == 1
    for mode in ("check-moved", "check-folder-gone", "check-refused", "check-same",
                 "check-other", "check-absent", "check-changed"):
        assert CALLS[mode, "token"] == 1 and not CALLS[mode, "create"]
        reads = mode in ("check-same", "check-other", "check-changed")
        assert CALLS[mode, "read"] == int(reads)
        assert CALLS[mode, "lookup"] == (2 if reads else int(mode == "check-absent"))
    assert CALLS["new", "connection-graph"] == 3
    assert CALLS["new", "connection-send"] == 2
    for key, length in EDGES.items():
        assert len(CREATED[key]) == length and CALLS[key, "last"] == CALLS[key, "read"] == 1
    for key in ("stall-auth", "stall-part", "stall-final", "stall-read"):
        assert CALLS[key, "cancelled"] == 1
    assert "stall-part" not in CREATED and CREATED["stall-final"] == CREATED["stall-read"] == LOCAL
    if docker:
        assert all(CALLS[mode, "peer"] == 1 for mode in PEERS)
    print("PASS OneDrive simulated sessions", sum(n for (_, k), n in CALLS.items() if k == "token"),
          "final PUTs", sum(n for (_, k), n in CALLS.items() if k == "last"), "no replay")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--docker", action="store_true")
    parser.add_argument("--gui", choices=("pt-BR", "en"))
    parser.add_argument("--skip-build", action="store_true")
    parser.add_argument("--mib", type=int, help="measure one upload from 1 to 1024 MiB")
    parser.add_argument("--connection-ms", type=int, default=0, help="delay on each new connection")
    args = parser.parse_args()
    if args.mib is not None:
        if not 1 <= args.mib <= 1024 or args.docker or args.gui:
            parser.error("Use --mib 1...1024 separately from --docker or --gui")
        EDGES["measured"] = args.mib << 20
    if not 0 <= args.connection_ms <= 1000 or (args.connection_ms and not args.mib):
        parser.error("Use --connection-ms 0...1000 with --mib")
    if args.gui and args.docker:
        parser.error("Use --docker without the GUI")
    if not __debug__:
        raise RuntimeError("Run this fixture with assertions enabled")
    cmd = ["swift", "test", "--filter", "oneDriveCopyCost" if args.mib else "oneDriveCopyLab"]
    if args.skip_build:
        cmd.append("--skip-build")
    lab = None
    if args.docker:
        from docker_lab import Lab, PYTHON, pull_if_missing
        lab = Lab()
        pull_if_missing(PYTHON)

    with (lab.network() if lab else nullcontext()), tempfile.TemporaryDirectory() as temp, \
            GraphServer(("127.0.0.1", 0), Graph) as server:
        server.lab = lab
        server.connection_ms = args.connection_ms
        server.signals = Path(temp)
        worker = threading.Thread(target=server.serve_forever, daemon=True)
        worker.start()
        try:
            env = dict(os.environ, MOUNTLY_ONEDRIVE_COPY_FIXTURE=str(server.server_port),
                       MOUNTLY_ONEDRIVE_SIGNALS=temp, MOUNTLY_ONEDRIVE_REVIEW="0")
            env.pop("MOUNTLY_ONEDRIVE_COST_MIB", None)
            if args.mib:
                env["MOUNTLY_ONEDRIVE_COST_MIB"] = str(args.mib)
                subprocess.run(cmd, env=env, check=True, timeout=600)
            elif args.gui:
                env["MOUNTLY_ONEDRIVE_COPY_UI"] = env.pop("MOUNTLY_ONEDRIVE_COPY_FIXTURE")
                subprocess.run(["scripts/smoke.sh", args.gui], env=env, check=True, timeout=240)
            else:
                subprocess.run(cmd, env=env, check=True, timeout=240)
                env["MOUNTLY_ONEDRIVE_REVIEW"] = "1"
                subprocess.run(cmd, env=env, check=True, timeout=45)
        finally:
            server.shutdown()
            worker.join()
            if ERRORS:
                raise RuntimeError(ERRORS[:3])
    if args.mib:
        counts = {key: value for (mode, key), value in CALLS.items() if mode == "measured"}
        assert CREATED["measured"] == EDGES["measured"]
        assert counts["last"] == counts["read"] == counts["create"] == counts["token"] == 1
        assert counts["connection-send"] == counts.get("first", 0) + 1
        assert counts["accepted"] == EDGES["measured"]
        assert 3 <= counts["connection-graph"] <= 4
        sockets = sum(n for k, n in counts.items() if k.startswith("connection-"))
        print("PASS measured MiB", args.mib, "new_connection_ms", args.connection_ms,
              "connections", sockets, "Graph_GET_connections", counts["connection-graph"],
              "upload_requests", counts["connection-send"], "one commit, all blocks match")
    elif args.gui:
        assert CREATED["lost"] == CREATED["corrupt"] == CREATED["new"] == LOCAL
        assert CREATED["race"] == OTHER and not CALLS["outdated", "create"]
        assert not CALLS["dismiss", "token"]
        assert CALLS["review-cancel", "cancelled"] == 1
        assert CALLS["check-same", "read"] == 1 and not CALLS["check-same", "create"]
        for mode in ("review", "review-other", "review-missing", "review-cancel"):
            assert not CALLS[mode, "create"]
        print("PASS OneDrive UI", args.gui, "no replay or unapproved writes")
    else:
        verify(args.docker)


if __name__ == "__main__":
    main()
