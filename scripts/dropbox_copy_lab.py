"""Local Dropbox create-only upload laboratory. Never contacts a real account."""

import argparse
from contextlib import nullcontext
from pathlib import Path
from hashlib import sha256
import json
import os
import re
import socket
import subprocess
import tempfile
from threading import Thread

from cloud_copy_lab import before_receipt
from dropbox_parts import SessionFile
from dropbox_lab import (
    COUNTS, DATA, ERRORS, HASH, REV, SCOPE, USER, DropboxFixture, Server, mark,
)

CREATED = {}
OTHER = b"another writer"
# A read-only comparison uses a fresh process or the mounted reader's
# saved account. The simulated revision identifies the requested file
# independently of the order in which clients make requests.
READS = ("ok", "lost", "race", "damage", "before", "empty", "changedhash",
         "renamed", "vanished", "corrupt", "different", "fault", "unknown",
         "expiredread", "invalidread", "badsize", "otherrev", "deleted", "relaunch")
READ_REVS = {name: f"a10c1d0{number:05x}" for number, name in enumerate(READS)}
SCOPES = SCOPE + " files.content.write"
AMBIGUOUS_DENIALS = {"lostauth": 401, "lostscope": 403, "lostlimit": 429}


class CopyService(DropboxFixture):
    def stall(self, mode):
        (self.server.signals / mode).touch(exist_ok=False)
        self.close_connection = True
        self.connection.settimeout(4)
        try:
            assert self.connection.recv(1) == b""
        except ConnectionResetError:
            pass
        mark(mode, "cancelled")

    def initial_grant(self, mode):
        if mode in ("holdgrant", "holdlogin"):
            return self.stall(mode)
        grant = dict(
            access_token=f"sample-{mode}-first", expires_in=14400, account_id=USER,
            token_type="Bearer", scope=SCOPES,
        )
        if mode.startswith("gui"):
            grant["account_id"] = "dbid:EXAMPLE_ONLY"
        if mode == "offline":
            grant["refresh_token"] = "not-a-copy"
        if mode == "more":
            grant["scope"] += " sharing.write"
        if mode == "less":
            grant["scope"] = SCOPE
        return self.reply(grant)

    def compete(self, mode):
        target = DATA if mode == "identical" else OTHER
        if self.server.lab is None:
            CREATED[mode] = target
            return
        from docker_lab import DOCKER, PYTHON, limits
        lab = self.server.lab
        peer = Path(__file__).with_name("dropbox_peer.py").read_bytes()
        result = subprocess.run(
            [*DOCKER, "run", "-i", *limits(), "--label", lab.label,
             "--network", lab.name, "--entrypoint", "python", PYTHON,
             "-I", "-", str(self.server.server_port), mode], input=peer,
            stdout=subprocess.PIPE, check=True, timeout=25)
        assert CREATED[mode] == target and result.stdout.decode().strip() == (
            HASH if mode == "identical" else sha256(sha256(OTHER).digest()).hexdigest())
        print("PASS independent Alpine writer", mode, len(target), "bytes", flush=True)

    def competing_request(self):
        assert self.server.lab is not None and self.path == "/2/files/upload"
        args = json.loads(self.headers["Dropbox-API-Arg"])
        mode = next(name for name in ("race", "identical", "replaced", "partrace", "partpreempt")
                    if args["path"] == f"/Relatório {name} 😀.bin")
        assert mark(mode, "peer") == 1
        assert args["strict_conflict"] is True and args["autorename"] is False
        if mode == "replaced":
            assert CREATED[mode] == DATA and args["mode"] == {"update": REV}
        else:
            assert mode not in CREATED and args["mode"] == "add"
        size = int(self.headers["Content-Length"])
        assert size == (len(DATA) if mode == "identical" else len(OTHER))
        payload = self.rfile.read(size)
        assert payload == (DATA if mode == "identical" else OTHER)
        expected = HASH if mode == "identical" else sha256(sha256(OTHER).digest()).hexdigest()
        assert args["content_hash"] == expected
        CREATED[mode] = payload
        return self.reply(dict(content_hash=expected))

    def cost(self, mode, size):
        count = 1 if mode == "smallcopy" else self.server.mib << 20
        block = (b"M" if mode != "cost" else b"\0") * min(count, 4 << 20)
        expected = sha256(b"".join(sha256(block[:min(len(block), count - i)]).digest()
            for i in range(0, count, len(block)))).hexdigest()
        name = f"Relatório {mode} 😀.bin"
        meta = dict(name=name, path_display="/" + name, id="id:sample", rev=REV,
                    size=count, content_hash=expected, is_downloadable=True)
        if self.path == "/2/files/get_metadata":
            assert json.loads(self.rfile.read(size)) == {"path": "/" + name}
            mark(mode, "metadata")
            if not COUNTS[mode, "upload"]:
                return self.reply({"error": {".tag": "path", "path": {".tag": "not_found"}}}, 409)
            meta[".tag"] = "file"
            return self.reply(meta)
        if self.path == "/2/files/upload":
            assert mark(mode, "upload") == 1 and size == count
            assert json.loads(self.headers["Dropbox-API-Arg"]) == dict(
                path="/" + name, content_hash=expected, mode="add", autorename=False, strict_conflict=True)
            while size:
                n = min(len(block), size)
                assert self.rfile.read(n) == block[:n]
                size -= n
            before_receipt(self.server, mode)
            return self.reply(meta)
        assert self.path == "/2/files/download" and size == 0
        assert self.headers["Range"] == f"bytes=0-{count - 1}"
        assert json.loads(self.headers["Dropbox-API-Arg"]) == {"path": "rev:" + REV}
        assert mark(mode, "readback") == 1
        self.send_response(206)
        self.send_header("Content-Length", str(count))
        self.send_header("Content-Range", f"bytes 0-{count - 1}/{count}")
        self.send_header("Dropbox-API-Result", json.dumps(meta))
        self.end_headers()
        while count:
            n = min(count, len(block))
            self.wfile.write(block[:n])
            count -= n

    def compare_file(self):
        size = int(self.headers["Content-Length"])
        assert 0 <= size <= 1024
        reading = self.path == "/2/files/download"
        if reading:
            assert size == 0
            rev = json.loads(self.headers["Dropbox-API-Arg"])["path"]
            mode = next(name for name, tag in READ_REVS.items() if rev == "rev:" + tag)
            turn = mark(mode, "compareRead")
        else:
            assert self.path == "/2/files/get_metadata" and size > 0
            arg = json.loads(self.rfile.read(size))
            match = re.fullmatch(r"/Relatório ([a-z]+) 😀\.bin", arg["path"])
            assert match and match[1] in READS and len(arg) == 1
            mode = match[1]
            turn = mark(mode, "compareMeta")
            if mode == "expiredread" and turn == 1:
                return self.reply({"error": {".tag": "expired_access_token"}}, 401)
            if mode == "before" or (mode == "vanished" and turn == 2):
                return self.reply({"error": {".tag": "path", "path": {".tag": "not_found"}}}, 409)
            if mode == "unknown":
                return self.reply({"error": {".tag": "path", "path": {".tag": "restricted_content"}}}, 409)
        name = f"Relatório {mode} 😀.bin"
        payload = CREATED.get(mode, DATA)
        if mode == "different":
            payload = bytes([DATA[0] ^ 1]) + DATA[1:]
        if mode in ("ok", "lost", "damage", "race", "empty"):
            assert mode in CREATED
        meta = dict(name=name, path_display="/" + name, id="id:Check_" + mode, rev=READ_REVS[mode],
                    content_hash=HASH, size=len(payload), is_downloadable=True)
        if payload != DATA:
            meta["content_hash"] = sha256(b"".join(sha256(payload[i:i + (4 << 20)]).digest()
                                                 for i in range(0, len(payload), 4 << 20))).hexdigest()
        if not reading:
            meta[".tag"] = "deleted" if mode == "deleted" else "file"
            if mode == "invalidread":
                meta["content_hash"] = "invalid"
            if mode == "badsize":
                meta["size"] = -1
            if turn == 2:
                if mode == "renamed":
                    meta["id"] = "id:Replacement"
                if mode == "otherrev":
                    meta["rev"] += "0"
                if mode == "changedhash":
                    meta["content_hash"] = "0" * 64
            return self.reply(meta)
        assert len(payload) and self.headers["Range"] == f"bytes=0-{len(payload) - 1}"
        assert mode not in ("race", "different")
        headers = [("Content-Range", f"bytes 0-{len(payload)-1}/{len(payload)}"),
                   ("Dropbox-API-Result", json.dumps(meta))]
        if mode == "corrupt":
            payload = payload[:-1] + bytes([payload[-1] ^ 1])
        if mode == "fault" or (mode == "lost" and turn == 2):
            self.send_response(206)
            self.send_header("Content-Length", str(len(payload)))
            for key, value in headers:
                self.send_header(key, value)
            self.end_headers()
            self.wfile.write(payload[:32768])
            self.close_connection = True
            return
        return self.response(206, payload, headers)

    def handle_test(self):
        if self.headers.get("Authorization") == "Bearer synthetic-linux":
            return self.competing_request()
        auth = self.headers["Authorization"] or ""
        if auth in ("Bearer sample-preview-only-fresh", "Bearer sample-reader-fresh"):
            if self.path != "/2/users/get_current_account":
                if "partreopen" in getattr(self.server, "sessions", {}):
                    return self.server.sessions["partreopen"].handle(self, int(self.headers["Content-Length"]))
                return self.compare_file()
        if self.path == "/2/users/get_current_account" and (
                auth.startswith("Bearer sample-gui") or auth == "Bearer sample-preview-only-fresh"):
            assert json.loads(self.rfile.read(int(self.headers["Content-Length"]))) is None
            return self.reply(dict(email="teste@example.invalid", email_verified=True,
                                   account_id="dbid:EXAMPLE_ONLY", disabled=False))
        if self.path in ("/oauth2/token", "/2/users/get_current_account"):
            return super().handle_test()
        match = re.fullmatch(r"Bearer sample-([a-z]+)-first", self.headers["Authorization"] or "")
        assert match
        mode = match[1].removeprefix("gui")
        size = int(self.headers["Content-Length"])
        if mode.startswith("part") and getattr(self.server, "sessions", None) is not None:
            if mode not in self.server.sessions:
                self.server.sessions[mode] = SessionFile(mode, 151 << 20)
            try:
                return self.server.sessions[mode].handle(self, size)
            except AssertionError:
                print("Rejected Dropbox exchange", mode, self.path, size, self.server.sessions[mode].offset,
                      "append calls", COUNTS[mode, "append"], flush=True)
                raise
        if mode in ("cost", "together") and self.server.mib and self.server.mib > 150:
            return self.server.sessions[mode].handle(self, size)
        if mode in ("cost", "smallcopy", "together") and self.server.mib:
            return self.cost(mode, size)
        expected = b"" if mode == "empty" else DATA
        digest = sha256().hexdigest() if mode == "empty" else HASH
        name = f"Relatório {mode} 😀.bin"
        path = "/" + name
        metadata = dict(name=name, path_display=path, id="id:Sample_" + mode, rev=REV,
                        size=len(expected), content_hash=digest, is_downloadable=True)

        if self.path == "/2/files/get_metadata":
            assert 0 < size <= 1024
            assert json.loads(self.rfile.read(size)) == {"path": path}
            turn = mark(mode, "metadata")
            if mode == "holdbefore" or (mode == "holdconfirm" and turn == 2):
                return self.stall(mode)
            if mode in AMBIGUOUS_DENIALS and turn > 1:
                return self.reply({"error": {".tag": "access_denied"}}, 403)
            if mode == "unreadable":
                return self.reply({"error": {".tag": "path", "path": {".tag": "restricted_content"}}}, 409)
            if mode in ("partial", "encoded"):
                body = json.dumps({"error": {".tag": "path", "path": {".tag": "not_found"}}}).encode()
                header = ("Content-Range", "bytes 0-1/50") if mode == "partial" else ("Content-Encoding", "gzip")
                return self.response(409, body, [header])
            if mode == "exists":
                CREATED[mode] = OTHER
            if mode not in CREATED:
                return self.reply({"error": {".tag": "path", "path": {".tag": "not_found"}}}, 409)
            metadata[".tag"] = "file"
            if mode == "moved" and turn == 3:
                metadata["id"] = "id:OtherIdentity"
            if mode == "late" and turn == 3:
                metadata["rev"] = REV + "f"
            if CREATED[mode] == OTHER:
                metadata.update(size=len(OTHER), content_hash=sha256(sha256(OTHER).digest()).hexdigest())
            return self.reply(metadata)

        if self.path == "/2/files/upload":
            assert mark(mode, "upload") == 1
            assert self.headers["Content-Type"] == "application/octet-stream"
            assert not self.headers["Range"]
            header = self.headers["Dropbox-API-Arg"]
            assert header.isascii() and "\x7f" not in header
            assert json.loads(header) == {
                "path": path, "mode": "add", "autorename": False,
                "strict_conflict": True, "content_hash": digest,
            }
            assert size == len(expected)
            if mode == "earlyok":
                # Another client has already published identical content.
                # Even a plausible 200 and a matching read cannot prove
                # that this Mac created it if this request was incomplete.
                CREATED[mode] = expected
                self.close_connection = True
                self.response(200, json.dumps(metadata).encode(),
                              [("Content-Type", "application/json"), ("Connection", "close")])
                self.connection.shutdown(socket.SHUT_WR)
                self.connection.settimeout(5)
                received = self.rfile.read(size)
                assert received == expected[:len(received)] and len(received) < size
                mark(mode, "incomplete")
                print("EARLY_DROPBOX", len(received), "of", size, flush=True)
                return
            assert self.rfile.read(size) == expected
            if mode == "redirect":
                return self.response(307, headers=[("Location", "/unwanted-retry")])
            if mode == "expired":
                return self.reply({"error": {".tag": "expired_access_token"}}, 401)
            if mode == "limit":
                return self.reply({"error": {".tag": "too_many_requests"}}, 429)
            if mode in ("race", "identical"):
                self.compete(mode)
            if mode in CREATED:
                return self.reply({"error": {".tag": "path", "path": {
                    "reason": {".tag": "conflict", "conflict": {".tag": "file"}}
                }}}, 409)
            if mode != "before":
                CREATED[mode] = expected
            if mode == "holdfinal" or mode == getattr(self.server, "stop_after_commit", None):
                return self.stall(mode)
            if mode == "replaced":
                self.compete(mode)
            if mode in ("lost", "before", "replaced"):
                self.close_connection = True
                return
            if mode in AMBIGUOUS_DENIALS:
                # The bytes reached the service, but a broken intermediary
                # returned an incomplete or encoded denial. Do not discard
                # the reference without an independent confirmation.
                status = AMBIGUOUS_DENIALS[mode]
                if status == 401:
                    self.send_response(status)
                    self.send_header("Content-Length", "128")
                    self.end_headers()
                    self.wfile.write(b"{")
                    self.close_connection = True
                    return
                header = ("Content-Encoding", "gzip") if status == 403 else ("Content-Range", "bytes 0-1/50")
                return self.response(status, b"{}", [header])
            if mode == "badrefusal":
                body = json.dumps({"error": {".tag": "path", "path": {
                    "reason": {".tag": "conflict", "conflict": {".tag": "file"}}
                }}}).encode()
                return self.response(409, body, [("Content-Range", "bytes 0-1/50")])
            if mode == "badreceipt":
                metadata["rev"] = REV + "e"
            return self.reply(metadata)

        assert self.path == "/2/files/download" and size == 0
        assert self.headers["Range"] == f"bytes=0-{len(expected) - 1}"
        assert json.loads(self.headers["Dropbox-API-Arg"]) == {"path": "rev:" + REV}
        mark(mode, "readback")
        if mode == "holdread":
            return self.stall(mode)
        payload = CREATED[mode]
        if mode == "damage":
            payload = payload[:-1] + bytes([payload[-1] ^ 1])
        return self.response(206, payload, [
            ("Content-Range", f"bytes 0-{len(expected) - 1}/{len(expected)}"),
            ("Dropbox-API-Result", json.dumps(metadata)),
        ])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--skip-build", action="store_true")
    parser.add_argument("--gui", choices=("pt-BR", "en"))
    parser.add_argument("--docker", action="store_true")
    parser.add_argument("--mib", type=int)
    parser.add_argument("--sessions", action="store_true")
    parser.add_argument("--tsan", action="store_true", help="use .build/tsan-rc with Thread Sanitizer")
    args = parser.parse_args()
    if args.mib is not None and (args.gui or args.docker or not 1 <= args.mib <= 1024):
        parser.error("--mib accepts 1 to 1024 MiB without --gui or --docker")
    if args.sessions and (args.gui or args.mib):
        parser.error("Use --sessions without --gui or --mib")
    if args.gui and args.tsan:
        parser.error("Use --tsan without the GUI")
    if not __debug__:
        raise RuntimeError("Run this fixture with assertions enabled")
    swift = ["swift", "test"]
    if args.tsan:
        swift.extend(["--scratch-path", ".build/tsan-rc", "--sanitize=thread"])
    cmd = [*swift, "--filter", "dropboxNewCopyCost" if args.mib or args.sessions else "dropboxNewCopyLab"]
    if args.skip_build:
        cmd.append("--skip-build")
    lab = None
    if args.docker:
        from docker_lab import Lab, PYTHON, pull_if_missing
        lab = Lab()
    with (lab.network() if lab else nullcontext()), tempfile.TemporaryDirectory() as temp, \
            Server(("127.0.0.1", 0), CopyService) as server:
        server.signals = Path(temp)
        if lab:
            pull_if_missing(PYTHON)
        server.lab = lab
        server.mib = args.mib
        if args.mib and args.mib > 150:
            server.sessions = {"cost": SessionFile("cost", args.mib << 20)}
        worker = Thread(target=server.serve_forever, daemon=True)
        worker.start()
        try:
            env = dict(os.environ, MOUNTLY_DROPBOX_COPY_FIXTURE=str(server.server_port),
                       MOUNTLY_DROPBOX_SIGNALS=temp)
            env.pop("MOUNTLY_DROPBOX_SESSIONS", None)
            if args.sessions:
                server.sessions = {}
                env.update(MOUNTLY_DROPBOX_COPY_MIB="151", MOUNTLY_DROPBOX_SESSIONS="1")
            if args.mib:
                env["MOUNTLY_DROPBOX_COPY_MIB"] = str(args.mib)
            if args.gui:
                env["MOUNTLY_DROPBOX_COPY_UI"] = env.pop("MOUNTLY_DROPBOX_COPY_FIXTURE")
                cmd = ["scripts/smoke.sh", args.gui]
            subprocess.run(cmd, env=env, check=True, timeout=240)
            if not (args.mib or args.gui or args.sessions):
                assert not any(key[1] == "renew" for key in COUNTS)
                before = {mode: count for (mode, action), count in COUNTS.items() if action == "upload"}
                subprocess.run([*swift, "--skip-build", "--filter", "dropboxCompareRelaunch"],
                               env=env, check=True, timeout=120)
                assert before == {mode: count for (mode, action), count in COUNTS.items() if action == "upload"}
                assert COUNTS["expiredread", "compareMeta"] == 3 and COUNTS["reader", "renew"] == 2
                assert COUNTS["fault", "compareRead"] == 1 and COUNTS["lost", "compareRead"] == 2
                assert not any(COUNTS[m, "compareRead"] for m in ("before", "race", "different", "empty"))
                print("PASS new process checked existing files and a dropped read using read-only scope")
        finally:
            server.shutdown()
            worker.join()
            if ERRORS:
                print("Unexpected fixture calls", ERRORS)
    assert not ERRORS
    if args.sessions:
        failures = {"partearly", "partbadid", "partbadack", "partcut", "partlostack", "partoffset", "partdigest", "parthold"}
        closed = {"partchanged", "partpreempt", "partdisk"}
        published = {"partfinishhold", "partabsent", "partrace", "partcorrupt", "partcutread",
                     "partlost", "partwrongrev"}
        assert set(server.sessions) == failures | closed | published
        assert COUNTS["partearly", "incomplete"] == 1
        for mode in server.sessions:
            assert COUNTS[mode, "start"] == 1 and not COUNTS[mode, "renew"], mode
            assert COUNTS[mode, "upload"] == int(mode in published), mode
            assert COUNTS[mode, "append"] == (0 if mode in ("partbadid", "partearly")
                                                      else 1 if mode in failures else 9), mode
            assert COUNTS[mode, "readback"] == int(mode in {"partlost", "partcorrupt", "partcutread", "partwrongrev"}), mode
        assert COUNTS["parthold", "cancelled"] == COUNTS["partfinishhold", "cancelled"] == 1
        assert CREATED == {"partrace": OTHER, "partpreempt": OTHER}
        if args.docker:
            assert COUNTS["partrace", "peer"] == COUNTS["partpreempt", "peer"] == 1
        print("PASS 18 Dropbox session faults, refused conflicting paths and no duplicate publication")
        return
    if args.mib:
        if args.mib > 150:
            assert COUNTS["cost", "start"] == 1
            assert COUNTS["cost", "append"] == (args.mib - 1) // 16
            print("PASS closed Dropbox session with", COUNTS["cost", "append"] + 1, "verified parts")
        assert COUNTS["cost", "metadata"] == (4 if args.mib > 150 else 3)
        assert COUNTS["cost", "upload"] == COUNTS["cost", "readback"] == 1
        print("PASS bounded upload and independent byte verification", args.mib, "MiB")
        return
    if args.docker:
        modes = ["race"] if args.gui else ["race", "identical", "replaced"]
        assert all(COUNTS[mode, "peer"] == 1 for mode in modes)
    if args.gui:
        assert CREATED == {"ok": DATA, "lost": DATA, "race": OTHER, "damage": DATA,
                           "holdfinal": DATA, "holdconfirm": DATA, "holdread": DATA}
        assert not COUNTS["guipausebrowser", "grant"]
        assert all(not COUNTS[m, "upload"] for m in ("paused", "holdbefore"))
        assert not COUNTS["paused", "metadata"]
        for mode in ("holdbefore", "holdconfirm", "holdread"):
            assert COUNTS[mode, "cancelled"] == 1
            assert COUNTS[mode, "upload"] == int(mode != "holdbefore")
            assert COUNTS[mode, "readback"] == int(mode == "holdread")
        assert not COUNTS["ejectreview", "upload"] and not COUNTS["ejectreview", "metadata"]
        assert COUNTS["holdfinal", "upload"] == COUNTS["holdfinal", "cancelled"] == 1
        assert not COUNTS["holdfinal", "readback"] and not COUNTS["holdfinal", "compareMeta"]
        assert not COUNTS["stale", "upload"] and not COUNTS["stale", "metadata"]
        assert not any(COUNTS["guibefore", op] for op in ("grant", "upload"))
        assert COUNTS["before", "compareMeta"] == 1 and COUNTS["lost", "compareRead"] == 3
        assert COUNTS["preview-only", "renew"] == 1
        assert COUNTS["damage", "compareRead"] == 2 and COUNTS["damage", "upload"] == 1
        assert COUNTS["guidamage", "grant"] == 1
        print("PASS Dropbox copy UI, stale profile, conflict, read-only recheck and cancellation", args.gui)
        return
    assert not COUNTS["queuedlogin", "grant"] and COUNTS["independent", "identity"] == 1
    committed = ("holdfinal", "holdconfirm", "holdread")
    for mode in ("holdgrant", "holdlogin", "holdbefore", *committed):
        assert COUNTS[mode, "cancelled"] == 1 and COUNTS[mode, "upload"] == int(mode in committed), mode
        assert COUNTS[mode, "readback"] == int(mode == "holdread")
    assert COUNTS["earlyok", "upload"] == COUNTS["earlyok", "incomplete"] == COUNTS["earlyok", "readback"] == 1
    assert CREATED == {
        "earlyok": DATA,
        **{mode: DATA for mode in committed},
        **{mode: DATA for mode in (*AMBIGUOUS_DENIALS, "ok", "lost", "badrefusal", "badreceipt", "damage", "late", "moved", "identical", "stop", "double")},
        **{mode: OTHER for mode in ("exists", "race", "replaced")},
        "empty": b"",
    }
    for mode in ("offline", "more", "less", "other", "changed", "cancel", "exists", "unreadable",
                 "partial", "encoded"):
        assert COUNTS[mode, "upload"] == 0, mode
    for mode in (*AMBIGUOUS_DENIALS, "ok", "lost", "badrefusal", "badreceipt", "damage", "late", "moved", "empty", "identical",
                 "race", "replaced", "before", "redirect", "expired", "limit", "stop", "double"):
        assert COUNTS[mode, "upload"] == 1, mode
    for mode in AMBIGUOUS_DENIALS:
        assert COUNTS[mode, "metadata"] == 2 and not COUNTS[mode, "readback"]
    assert COUNTS["ok", "readback"] == COUNTS["lost", "readback"] == 1
    assert not any(key[1] == "renew" and key[0] != "reader" for key in COUNTS)
    print("PASS create-only Dropbox copies, stable revisions, independent reread and no replay")


if __name__ == "__main__":
    main()
