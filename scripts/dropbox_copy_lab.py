"""Local Dropbox create-only upload laboratory. Never contacts a real account."""

import argparse
from contextlib import nullcontext
from pathlib import Path
from hashlib import sha256
import json
import os
import re
import subprocess
from threading import Thread

from dropbox_lab import (
    COUNTS, DATA, ERRORS, HASH, REV, SCOPE, USER, DropboxFixture, Server, mark,
)

CREATED = {}
OTHER = b"another writer"
SCOPES = SCOPE + " files.content.write"


class CopyService(DropboxFixture):
    def initial_grant(self, mode):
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
        mode = next(name for name in ("race", "identical", "replaced")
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

    def cost(self, size):
        count = self.server.mib << 20
        block = b"\0" * (4 << 20)
        expected = sha256(b"".join(sha256(block[:min(len(block), count - i)]).digest()
            for i in range(0, count, len(block)))).hexdigest()
        name = "Relatório cost 😀.bin"
        meta = dict(name=name, path_display="/" + name, id="id:sample", rev=REV,
                    size=count, content_hash=expected, is_downloadable=True)
        if self.path == "/2/files/get_metadata":
            assert json.loads(self.rfile.read(size)) == {"path": "/" + name}
            mark("cost", "metadata")
            if not COUNTS["cost", "upload"]:
                return self.reply({"error": {".tag": "path", "path": {".tag": "not_found"}}}, 409)
            meta[".tag"] = "file"
            return self.reply(meta)
        if self.path == "/2/files/upload":
            assert mark("cost", "upload") == 1 and size == count
            assert json.loads(self.headers["Dropbox-API-Arg"]) == dict(
                path="/" + name, content_hash=expected, mode="add", autorename=False, strict_conflict=True)
            while size:
                n = min(len(block), size)
                assert self.rfile.read(n) == block[:n]
                size -= n
            return self.reply(meta)
        assert self.path == "/2/files/download" and size == 0
        assert self.headers["Range"] == f"bytes=0-{count - 1}"
        assert json.loads(self.headers["Dropbox-API-Arg"]) == {"path": "rev:" + REV}
        assert mark("cost", "readback") == 1
        self.send_response(206)
        self.send_header("Content-Length", str(count))
        self.send_header("Content-Range", f"bytes 0-{count - 1}/{count}")
        self.send_header("Dropbox-API-Result", json.dumps(meta))
        self.end_headers()
        while count:
            n = min(count, len(block))
            self.wfile.write(block[:n])
            count -= n

    def handle_test(self):
        if self.headers.get("Authorization") == "Bearer synthetic-linux":
            return self.competing_request()
        if self.path == "/2/users/get_current_account" and (self.headers["Authorization"] or "").startswith("Bearer sample-gui"):
            assert json.loads(self.rfile.read(int(self.headers["Content-Length"]))) is None
            return self.reply(dict(email="teste@example.invalid", email_verified=True,
                                   account_id="dbid:EXAMPLE_ONLY", disabled=False))
        if self.path in ("/oauth2/token", "/2/users/get_current_account"):
            return super().handle_test()
        match = re.fullmatch(r"Bearer sample-([a-z]+)-first", self.headers["Authorization"] or "")
        assert match
        mode = match[1].removeprefix("gui")
        size = int(self.headers["Content-Length"])
        if mode == "cost" and self.server.mib:
            return self.cost(size)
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
            if mode == "replaced":
                self.compete(mode)
            if mode in ("lost", "before", "replaced"):
                self.close_connection = True
                return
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
    args = parser.parse_args()
    if args.mib is not None and (args.gui or args.docker or not 1 <= args.mib <= 150):
        parser.error("--mib accepts 1 to 150 MiB without --gui or --docker")
    cmd = ["swift", "test", "--filter", "dropboxNewCopyCost" if args.mib else "dropboxNewCopyLab"]
    if args.skip_build:
        cmd.append("--skip-build")
    lab = None
    if args.docker:
        from docker_lab import Lab, PYTHON, pull_if_missing
        lab = Lab()
    with (lab.network() if lab else nullcontext()), Server(("127.0.0.1", 0), CopyService) as server:
        if lab:
            pull_if_missing(PYTHON)
        server.lab = lab
        server.mib = args.mib
        worker = Thread(target=server.serve_forever, daemon=True)
        worker.start()
        try:
            env = dict(os.environ, MOUNTLY_DROPBOX_COPY_FIXTURE=str(server.server_port))
            if args.mib:
                env["MOUNTLY_DROPBOX_COPY_MIB"] = str(args.mib)
            if args.gui:
                env["MOUNTLY_DROPBOX_COPY_UI"] = env.pop("MOUNTLY_DROPBOX_COPY_FIXTURE")
                cmd = ["scripts/smoke.sh", args.gui]
            subprocess.run(cmd, env=env, check=True, timeout=240)
        finally:
            server.shutdown()
            worker.join()
            if ERRORS:
                print("Unexpected fixture calls", ERRORS)
    assert not ERRORS
    if args.mib:
        assert COUNTS["cost", "metadata"] == 3
        assert COUNTS["cost", "upload"] == COUNTS["cost", "readback"] == 1
        print("PASS bounded upload and independent byte verification", args.mib, "MiB")
        return
    if args.docker:
        modes = ["race"] if args.gui else ["race", "identical", "replaced"]
        assert all(COUNTS[mode, "peer"] == 1 for mode in modes)
    if args.gui:
        assert CREATED == {"ok": DATA, "lost": DATA, "race": OTHER, "damage": DATA}
        assert not COUNTS["stale", "upload"] and not COUNTS["stale", "metadata"]
        print("PASS Dropbox copy UI, explicit confirmation, stale profile, conflict and uncertain outcomes", args.gui)
        return
    assert CREATED == {
        **{mode: DATA for mode in ("ok", "lost", "badrefusal", "badreceipt", "damage", "late", "moved", "identical", "stop", "double")},
        **{mode: OTHER for mode in ("exists", "race", "replaced")},
        "empty": b"",
    }
    for mode in ("offline", "more", "less", "other", "changed", "cancel", "exists", "unreadable",
                 "partial", "encoded"):
        assert COUNTS[mode, "upload"] == 0, mode
    for mode in ("ok", "lost", "badrefusal", "badreceipt", "damage", "late", "moved", "empty", "identical",
                 "race", "replaced", "before", "redirect", "expired", "limit", "stop", "double"):
        assert COUNTS[mode, "upload"] == 1, mode
    assert COUNTS["ok", "readback"] == COUNTS["lost", "readback"] == 1
    assert not any(key[1] == "renew" for key in COUNTS)
    print("PASS create-only Dropbox copies, stable revisions, independent reread and no replay")


if __name__ == "__main__":
    main()
