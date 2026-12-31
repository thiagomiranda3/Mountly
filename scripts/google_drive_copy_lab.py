"""Disposable Google Drive v3 contract. All data and credentials are synthetic."""
import argparse
from contextlib import nullcontext
from hashlib import sha256
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import threading
import time
from urllib.parse import parse_qs, quote, urlsplit

from cloud_copy_lab import BLOCK, CALLS, ERRORS, CopyServer, CopyService, before_receipt, owner, payload

PART = 5 << 20
SIZE = PART + 113
EDGES = {"byte": 1, "boundary": PART, "several": 3 * PART + 7}
NAME = "Relatório 2026.bin"
BASE = "/drive/v3/files"
UPLOAD = "/upload" + BASE
FIELDS = ("id,name,mimeType,ownedByMe,owners(permissionId),trashed,driveId,"
          "parents,size,version,headRevisionId,sha256Checksum")
CONTENT = "application/octet-stream"
LOCAL = b"M" * SIZE
OTHER = b"P" * SIZE
PEERS = ("race", "identical", "replaced")
CREATED = {}
PENDING = {}
DIGESTS = {}


def file_id(mode):
    return "Drive_id_" + mode


def target_key(mode):
    if mode == "alpine-replaced":
        return "replaced"
    return "pending" if mode.startswith("check-") else mode


def local(mode):
    if mode == "alpine-race":
        return OTHER
    return b"M" * EDGES[mode] if mode in EDGES else LOCAL


def metadata(mode, after=False):
    saved = target_key(mode)
    value = CREATED[saved]
    size = value if isinstance(value, int) else len(value)
    digest = DIGESTS[saved].hexdigest()
    result = {
        "id": file_id(saved), "name": NAME, "mimeType": CONTENT,
        "ownedByMe": True, "owners": [{"permissionId": owner(saved)}],
        "trashed": False, "parents": ["parent_123456"], "size": str(size),
        "version": "17", "headRevisionId": "Revision1", "sha256Checksum": digest,
    }
    if mode == "without-hash":
        del result["sha256Checksum"]
    if after or mode == "alpine-replaced":
        if mode in ("changed-version", "check-changed", "replaced", "alpine-replaced"):
            result["version"] = "18"
        if mode == "changed-parent":
            result["parents"] = ["another_234"]
        if mode == "changed-head":
            result["headRevisionId"] = "Revision2"
    return result


class Drive(CopyService):
    def classify(self, mode, kind):
        if self.owner is None:
            self.owner = (mode, kind)
            self.force_close = mode == "closed"
            CALLS[mode, "socket-" + kind] += 1
        else:
            assert self.owner == (mode, kind) and kind == "metadata"
        assert self.headers["Accept-Encoding"] == "identity"
        assert not self.headers.get("Cookie")

    def auth(self, kind):
        match = re.fullmatch(r"Bearer google-test\.([a-z-]+)", self.headers["Authorization"])
        mode = match.group(1)
        self.classify(mode, kind)
        return mode

    def do_GET(self):
        # Never substitute a name search or a query in another account.
        target = urlsplit(self.path)
        query = parse_qs(target.query, strict_parsing=True)
        if target.path == BASE + "/generateIds":
            mode = self.auth("reserve")
            assert query == {"count": ["1"], "space": ["drive"], "type": ["files"]}
            assert not mode.startswith("check-")
            assert not CALLS[mode, "reserve"]
            CALLS[mode, "reserve"] += 1
            if mode == "stall-id":
                return self.stall(mode)
            if mode == "throttle":
                return self.response(429)
            if mode == "no-permission":
                return self.response(403)
            ids = [file_id(mode)]
            if mode == "wrong-id":
                ids = ["unexpected/route"]
            if mode == "twice":
                ids *= 2
            return self.json({"kind": "drive#generatedIds", "space": "drive", "ids": ids})

        media = query == {"alt": ["media"]}
        mode = self.auth("download" if media else "metadata")
        key = target_key(mode)
        assert target.path == BASE + "/" + file_id(key)
        assert self.headers["Cache-Control"] == "no-cache"
        if media:
            return self.download(mode, key)
        assert query == {"fields": [FIELDS]}
        CALLS[mode, "metadata"] += 1
        assert CALLS[mode, "metadata"] <= 2
        if mode in ("lost-before", "check-missing"):
            return self.response(404)
        if mode == "pending":
            return self.response(503)
        result = metadata(mode, after=CALLS[mode, "metadata"] == 2)
        result.update({
            "trash": {"trashed": True},
            "owner": {"owners": [{"permissionId": "someone"}]},
            "shortcut": {"mimeType": "application/vnd.google-apps.shortcut"},
            "another-drive": {"driveId": "sharedFolder"},
            "hash-mismatch": {"sha256Checksum": "f" * 64},
            "different-size": {"size": str(SIZE - 1)},
            "wrong-name": {"name": "Another.bin"},
        }.get(mode, {}))
        self.json(result)

    def do_POST(self):
        mode = self.auth("create")
        target = urlsplit(self.path)
        assert target.path == UPLOAD
        query = parse_qs(target.query, strict_parsing=True)
        assert query == {"uploadType": ["resumable"], "fields": [FIELDS]}
        assert CALLS[mode, "reserve"] == 1 and not CALLS[mode, "create"]
        CALLS[mode, "create"] += 1
        assert self.headers["Content-Type"] == "application/json"
        assert self.headers["X-Upload-Content-Type"] == CONTENT
        assert self.headers["X-Upload-Content-Length"] == str(EDGES.get(mode, SIZE))
        assert json.loads(self.body(8192)) == {"name": NAME, "id": file_id(mode), "mimeType": CONTENT}
        if mode == "offline-start":
            return self.cut()
        if mode == "post-conflict":
            return self.response(409)
        if mode == "redirect":
            return self.response(307, headers=[("Location", "/forbidden")])
        base = "https://www.googleapis.com" + UPLOAD
        query = "?uploadType=resumable&upload_id=session_" + mode
        if mode == "new":
            query += "&fields=" + quote(FIELDS)
        if mode == "session-path":
            base += "/wrong"
        if mode == "bad-location":
            base = "https://example.invalid" + UPLOAD
        headers = [("Location", base + query)]
        if mode == "two-locations":
            headers *= 2
        if mode == "cookie":
            headers.append(("Set-Cookie", "test=unexpected"))
        PENDING[mode] = query
        DIGESTS[mode] = sha256()
        self.response(200, headers=headers)

    def peer(self, mode):
        assert mode in PEERS
        expected = LOCAL if mode == "identical" else OTHER
        key = mode if mode == "replaced" else "alpine-" + mode
        if self.server.lab is None:
            CREATED[key] = expected
            DIGESTS[key] = sha256(expected)
            return
        observed = self.alpine_writer(mode, "google_drive_peer.py")
        assert CREATED[key] == expected and observed == sha256(expected).hexdigest()
        print("PASS Drive independent Alpine writer", mode, len(expected), "bytes", flush=True)

    def do_PATCH(self):
        # Only the synthetic second client may edit an existing ID.
        assert self.server.lab and self.auth("replace") == "alpine-replaced"
        assert self.path == UPLOAD + "/" + file_id("replaced") + "?uploadType=media"
        assert self.headers["If-Match"] == '"rev1"' and CREATED["replaced"] == LOCAL
        data = self.body(SIZE)
        assert data == OTHER
        CREATED["replaced"] = data
        DIGESTS["replaced"] = sha256(data)
        self.json(metadata("replaced", after=True))

    def await_local_edit(self, mode):
        marker = self.server.signals / mode
        marker.touch(exist_ok=False)
        deadline = time.monotonic() + 10
        while not marker.with_suffix(".edited").exists():
            assert time.monotonic() < deadline
            time.sleep(0.005)

    def do_PUT(self):
        assert not self.headers.get("Authorization") and not self.headers.get("Cookie")
        target = urlsplit(self.path)
        assert target.path == UPLOAD
        session = parse_qs(target.query, strict_parsing=True)["upload_id"][0]
        mode = session.removeprefix("session_")
        self.classify(mode, "send")
        assert self.path == UPLOAD + PENDING[mode]
        assert self.headers["Content-Type"] == CONTENT and not self.headers.get("Expect")
        match = re.fullmatch(r"bytes (\d+)-(\d+)/(\d+)", self.headers["Content-Range"])
        start, last, size = map(int, match.groups())
        end = last + 1
        assert size == EDGES.get(mode, SIZE) and not CALLS[mode, "last"]
        assert start == CALLS[mode, "accepted"] and start < end <= size
        data = self.body(2 * PART)
        assert len(data) == end - start
        if mode in ("measured", "together"):
            for pos in range(0, len(data), BLOCK):
                assert data[pos:pos + BLOCK] == payload((start + pos) // BLOCK, mode)
        else:
            assert data == local(mode)[start:end]
        DIGESTS[mode].update(data)
        CALLS[mode, "accepted"] = end
        if end < size:
            assert len(data) in (PART, PART * 2) and len(data) % (256 << 10) == 0
            CALLS[mode, "part"] += 1
            if mode == "local-part":
                self.await_local_edit(mode)
            if mode == "stall-part":
                return self.stall(mode)
            if mode == "offline-part":
                return self.cut()
            headers = [("Range", f"bytes=0-{last}")]
            if mode == "no-range":
                headers.clear()
            if mode == "two-ranges":
                headers *= 2
            if mode in ("short-range", "wrong-part"):
                headers = [("Range", f"bytes=0-{last - 1 if mode == 'short-range' else last + 1}")]
            if mode == "range-redirect":
                headers.append(("Location", "/forbidden"))
            body = b"unexpected" if mode == "ack-body" else b""
            return self.response(202 if mode == "incomplete" else 308, body, headers)

        CALLS[mode, "last"] += 1
        if mode in ("race", "identical"):
            self.peer(mode)
        if mode == "lost-before":
            return self.cut()
        if mode == "conflict":
            return self.response(409)
        if mode == "expired-final":
            return self.response(401)
        assert mode not in CREATED
        CREATED[mode] = size if mode in ("measured", "together") else local(mode)
        PENDING.pop(mode)
        if mode == "local-final":
            self.await_local_edit(mode)
        before_receipt(self.server, mode)
        if mode == "stall-final" or mode == getattr(self.server, "stop_after_commit", None):
            return self.stall(mode)
        if mode in ("lost", "pending"):
            return self.cut()
        if mode == "receipt-malformed":
            return self.response(200, b"{")
        receipt = metadata(mode)
        if mode == "receipt-id":
            receipt["id"] = "another_file"
        if mode == "stale":
            receipt["version"] = "16"
        self.json(receipt, 201 if mode == "created" else 200)

    def download(self, mode, key):
        CALLS[mode, "read"] += 1
        assert CALLS[mode, "read"] == 1 and CALLS[mode, "metadata"] == 1
        if mode == "read-offline":
            return self.cut()
        if mode == "stall-read":
            return self.stall(mode)
        if mode == "media-redirect":
            return self.response(302, headers=[("Location", "/forbidden")])
        body = CREATED[key]
        if mode in ("measured", "together"):
            self.send_response(200)
            self.send_header("Content-Length", str(body))
            self.end_headers()
            for index in range(body // BLOCK):
                self.wfile.write(payload(index, mode))
            return
        if mode == "replaced":
            self.peer(mode)  # The reader still has the previous version.
        if mode in ("corrupt", "check-different"):
            body = OTHER
        if mode == "truncated":
            body = body[:-1]
        if mode == "compressed":
            return self.response(200, body, [("Content-Encoding", "gzip")])
        if mode == "partial-read":
            return self.response(206, body, [("Content-Range", f"bytes 0-{SIZE-1}/{SIZE}")])
        if mode in ("cancel", "sleep"):
            try:
                self.response(200, body)
                self.connection.settimeout(6)
                assert self.connection.recv(1) == b""
            except (BrokenPipeError, ConnectionResetError):
                pass
            self.close_connection = True
            CALLS[mode, "cancelled"] += 1
            return
        self.response(200, body)


def verify():
    assert CREATED["race"] == CREATED["identical"] == LOCAL
    assert CREATED["alpine-race"] == OTHER and CREATED["alpine-identical"] == LOCAL
    assert CREATED["replaced"] == OTHER and CREATED["pending"] == LOCAL
    assert CALLS["local-part", "part"] == 1 and not CALLS["local-part", "last"]
    assert CREATED["local-final"] == LOCAL and CALLS["local-final", "last"] == 1
    assert not CALLS["pinned", "reserve"] and not CALLS["moved", "reserve"]
    assert not CALLS["local", "create"] and not CALLS["profile", "create"]
    assert not CALLS["lost-before", "read"] and CALLS["lost", "read"] == 1
    for mode in ("check-same", "check-missing", "check-different", "check-changed"):
        assert not CALLS[mode, "create"] and CALLS[mode, "metadata"]
    for mode in ("stall-id", "stall-part", "stall-final", "stall-read"):
        assert CALLS[mode, "cancelled"] == 1
    assert "stall-part" not in CREATED and CREATED["stall-final"] == CREATED["stall-read"] == LOCAL
    for mode in ("no-range", "wrong-part", "short-range", "two-ranges", "range-redirect",
                 "ack-body", "incomplete", "offline-part", "stall-part"):
        assert CALLS[mode, "part"] == 1 and not CALLS[mode, "last"]
    for mode in ("redirect", "session-path", "bad-location", "two-locations", "post-conflict"):
        assert not CALLS[mode, "accepted"]
    for mode in ("trash", "owner", "shortcut", "another-drive", "hash-mismatch",
                 "different-size", "wrong-name", "receipt-id", "stale"):
        assert not CALLS[mode, "read"]
    for (mode, kind), count in CALLS.items():
        if kind in ("last", "create", "reserve", "read"):
            assert count == 1, (mode, kind, count)
        if kind == "socket-send":
            assert count == CALLS[mode, "part"] + CALLS[mode, "last"]
    def mac_count(event):
        return sum(n for (scenario, label), n in CALLS.items()
                   if label == event and not scenario.startswith("alpine-"))

    print("PASS Drive simulated reservations", mac_count("reserve"),
          "final PUTs", mac_count("last"), "no replay")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--docker", action="store_true")
    parser.add_argument("--gui", choices=("pt-BR", "en"))
    parser.add_argument("--skip-build", action="store_true")
    parser.add_argument("--tsan", action="store_true", help="use .build/tsan-rc with Thread Sanitizer")
    parser.add_argument("--mib", type=int, help="measure one transfer from 1 to 1024 MiB")
    parser.add_argument("--connection-ms", type=int, default=0)
    args = parser.parse_args()
    if args.gui and (args.docker or args.tsan or args.mib is not None):
        parser.error("Use --gui separately from --docker, --tsan and --mib")
    if not __debug__:
        raise RuntimeError("Use assertions in the test fixture")
    if args.mib is not None:
        if args.docker or not 1 <= args.mib <= 1024:
            parser.error("Use --mib 1...1024 separately from --docker")
        EDGES["measured"] = args.mib << 20
    if not 0 <= args.connection_ms <= 1000 or (args.connection_ms and not args.mib):
        parser.error("Use --connection-ms 0...1000 with --mib")
    cmd = ["swift", "test", "--filter", "googleDriveCopyCost" if args.mib else "googleDriveCopyLab"]
    if args.tsan:
        cmd.extend(["--scratch-path", ".build/tsan-rc", "--sanitize=thread"])
    if args.skip_build:
        cmd.append("--skip-build")
    lab = None
    if args.docker:
        from docker_lab import Lab, PYTHON, pull_if_missing
        lab = Lab()
        pull_if_missing(PYTHON)
    with (lab.network() if lab else nullcontext()), tempfile.TemporaryDirectory() as temp, \
            CopyServer(("127.0.0.1", 0), Drive) as server:
        server.lab = lab
        server.connection_ms = args.connection_ms
        server.signals = Path(temp)
        worker = threading.Thread(target=server.serve_forever, daemon=True)
        worker.start()
        try:
            env = dict(os.environ, MOUNTLY_GOOGLE_COPY_FIXTURE=str(server.server_port),
                       MOUNTLY_GOOGLE_SIGNALS=temp)
            env.pop("MOUNTLY_GOOGLE_COST_MIB", None)
            if args.mib:
                env["MOUNTLY_GOOGLE_COST_MIB"] = str(args.mib)
            if args.gui:
                env["MOUNTLY_GOOGLE_COPY_UI"] = env.pop("MOUNTLY_GOOGLE_COPY_FIXTURE")
                subprocess.run(["scripts/smoke.sh", args.gui], env=env, check=True, timeout=240)
            else:
                subprocess.run(cmd, env=env, check=True, timeout=600)
        finally:
            server.shutdown()
            worker.join()
            if ERRORS:
                raise RuntimeError(ERRORS[:3])
    if args.mib:
        counts = {key: value for (mode, key), value in CALLS.items() if mode == "measured"}
        assert CREATED["measured"] == EDGES["measured"]
        assert counts["last"] == counts["read"] == counts["create"] == counts["reserve"] == 1
        assert counts["metadata"] == 2 and counts["socket-metadata"] in (1, 2)
        assert counts["socket-send"] == counts.get("part", 0) + 1
        assert counts["accepted"] == EDGES["measured"]
        print("PASS Drive measured MiB", args.mib, "new_connection_ms", args.connection_ms,
              "connections", sum(n for k, n in counts.items() if k.startswith("socket-")),
              "upload_requests", counts["socket-send"], "one commit, all blocks match")
    elif args.gui:
        assert CREATED == {mode: LOCAL for mode in ("new", "lost", "pending", "cancel", "sleep")}
        assert not CALLS["paused", "create"] and CALLS["paused", "reserve"] == 1
        assert CALLS["sleep", "cancelled"] == CALLS["sleep", "last"] == 1
        assert CALLS["cancel", "cancelled"] == 1
        assert not CALLS["outdated", "create"] and not CALLS["dismiss", "reserve"]
        assert all(not CALLS[key, "create"] for key in ("check-missing", "check-changed", "check-same"))
        assert CALLS["check-same", "read"] == 1 and CALLS["pending", "last"] == 1
        assert CALLS["check-recovered", "read"] == 1
        assert not CALLS["check-recovered", "create"] and not CALLS["check-recovered", "last"]
        print("PASS Drive UI", args.gui, "no unapproved writes or replays")
    else:
        verify()


if __name__ == "__main__":
    main()
