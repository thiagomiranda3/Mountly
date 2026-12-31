"""Loopback proof of parent identity across consent, write, read and restart."""

import argparse
from contextlib import nullcontext
from pathlib import Path
from hashlib import sha256
import json
import os
import re
import subprocess
import tempfile
from threading import Thread

from dropbox_copy_lab import CopyService
from dropbox_lab import COUNTS, DATA, ERRORS, HASH, REV, Server, mark
from dropbox_parts import SessionFile

NOT_FOUND = {"error": {".tag": "path", "path": {".tag": "not_found"}}}
REPLACED = {"browser": 2, "swapped": 3, "partswap": 4, "late": 5, "readswap": 3}
PUBLISHED = {"ordinary", "late", "shared", "moved", "lost", "parts", "partmoved"}
MOVED = {"moved", "partmoved"}


def folder(mode):
    return {".tag": "folder", "name": "Férias", "id": "id:Folder-" + mode,
            "path_display": f"/Espaço {mode}/Férias"}


def metadata(mode):
    name = f"Relatório {mode} 😀.bin"
    return dict(name=name, path_display=folder(mode)["path_display"] + "/" + name,
                id="id:Sample-" + mode, rev=REV, size=len(DATA), content_hash=HASH,
                is_downloadable=True)


class FolderService(CopyService):
    """A second client can replace the displayed folder as a commit arrives."""

    def move(self, mode):
        assert mode in MOVED and mark(mode, "move") == 1
        if self.server.lab is None:
            self.server.replacements[mode] = b"other client"

    def move_from_peer(self, mode):
        lab = self.server.lab
        if lab is None:
            self.move(mode)
            return
        from docker_lab import DOCKER, PYTHON, limits
        peer = Path(__file__).with_name("dropbox_folder_peer.py").read_bytes()
        subprocess.run([*DOCKER, "run", "-i", *limits(), "--label", lab.label,
                        "--network", lab.name, "--entrypoint", "python", PYTHON,
                        "-I", "-", str(self.server.server_port), mode], input=peer,
                       check=True, timeout=25)
        assert self.server.replacements[mode] == b"other client"
        print("PASS independent Alpine client replaced folder during", mode, flush=True)

    def directory(self, mode, reader):
        item = folder(mode)
        turn = mark(mode, "folder")
        if turn == 1 or self.server.reopening or mode in ("absent", "readswap"):
            assert reader
        if mode == "missing" or (mode == "gone" and turn == 3):
            return self.reply(NOT_FOUND, 409)
        if mode == "removed":
            item[".tag"] = "deleted"
        if mode == "malformed":
            item["id"] += "/different"
        if (mode in ("shared", "denied", "readonly") or (mode == "sharing" and turn >= 3)
                or (mode == "unshared" and turn == 1)):
            item["sharing_info"] = dict(read_only=mode == "readonly", parent_shared_folder_id="410")
        changed = turn >= REPLACED.get(mode, 100) or mode in self.server.replacements
        if changed and not self.server.restored:
            item["id"] = "id:Replacement"
        return self.reply(item)

    def child(self, mode, reader):
        mark(mode, "metadata")
        if self.server.reopening:
            assert reader and self.server.restored
        if mode == "occupied":
            return self.reply({**metadata(mode), ".tag": "file"})
        if not COUNTS[mode, "upload"]:
            return self.reply(NOT_FOUND, 409)
        if mode.startswith("part"):
            return self.reply({**self.server.sessions[mode].metadata, ".tag": "file"})
        self.server.for_read = mode
        return self.reply({**metadata(mode), ".tag": "file"})

    def handle_test(self):
        if self.path in ("/oauth2/token", "/2/users/get_current_account"):
            return super().handle_test()
        token = self.headers["Authorization"] or ""
        size = int(self.headers["Content-Length"])
        if token == "Bearer synthetic-linux":
            assert 0 < size < 1024
            body = self.rfile.read(size)
            if self.path == "/2/files/upload":
                args = json.loads(self.headers["Dropbox-API-Arg"])
                mode = next(m for m in MOVED if args["path"] == metadata(m)["path_display"])
                digest = sha256(sha256(body).digest()).hexdigest()
                assert body == b"other client" and args["content_hash"] == digest
                assert args["mode"] == "add" and args["strict_conflict"] and not args["autorename"]
                assert COUNTS[mode, "replace"] == 1 and mode not in self.server.replacements
                self.server.replacements[mode] = body
                return self.reply(dict(content_hash=digest))
            request = json.loads(body)
            if self.path == "/2/files/create_folder_v2":
                mode = next(m for m in MOVED if request["path"] == folder(m)["path_display"])
                assert not request["autorename"] and COUNTS[mode, "move"] == 1
                assert mark(mode, "replace") == 1
                return self.reply({"metadata": {**folder(mode), "id": "id:Replacement"}})
            assert self.path == "/2/files/move_v2"
            mode = next(m for m in MOVED if request["from_path"] == folder(m)["id"])
            assert request["to_path"] == "/Moved-" + mode and not request["autorename"]
            self.move(mode)
            return self.reply({"metadata": {**folder(mode), "path_display": request["to_path"]}})

        reader = token in ("Bearer sample-reader-fresh", "Bearer sample-preview-only-fresh")
        if not reader:
            match = re.fullmatch(r"Bearer sample-(?:gui)?([a-z]+)-first", token)
            assert match and not self.server.reopening
            mode = match[1]
        else:
            assert self.path in ("/2/files/get_metadata", "/2/files/download")
        if self.path == "/2/files/get_metadata":
            assert 0 < size < 1024
            arg = json.loads(self.rfile.read(size))
            target = arg["path"]
            case = re.fullmatch(r"/Espaço ([a-z]+)/Férias", target)
            if case:
                assert reader or mode == case[1]
                return self.directory(case[1], reader)
            case = re.fullmatch(r"id:Folder-([a-z]+)/Relatório \1 😀\.bin", target)
            assert case and (reader or mode == case[1]), target
            self.server.for_read = case[1]
            return self.child(case[1], reader)

        if reader:
            mode = self.server.for_read
        if mode.startswith("part"):
            part = self.server.sessions[mode]
            if self.path == "/2/files/upload_session/finish" and mode in MOVED:
                self.move_from_peer(mode)
            return part.handle(self, size)

        arg = json.loads(self.headers["Dropbox-API-Arg"])
        meta = metadata(mode)
        if self.path == "/2/files/download":
            assert arg == {"path": "rev:" + REV} and not size
            assert COUNTS[mode, "upload"] == 1
            mark(mode, "readback")
            return self.response(206, DATA, [
                ("Content-Range", f"bytes 0-{len(DATA)-1}/{len(DATA)}"),
                ("Dropbox-API-Result", json.dumps(meta))])

        assert self.path == "/2/files/upload" and mode in PUBLISHED and not reader
        assert mark(mode, "upload") == 1
        assert arg == dict(path=folder(mode)["id"] + "/" + meta["name"], content_hash=HASH,
                           mode="add", strict_conflict=True, autorename=False)
        assert size == len(DATA) and self.rfile.read(size) == DATA
        if mode in MOVED:
            self.move_from_peer(mode)
            meta["path_display"] = "/Moved-" + mode + "/" + meta["name"]
        if mode == "lost":
            self.close_connection = True
            return
        return self.reply(meta)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--skip-build", action="store_true")
    parser.add_argument("--tsan", action="store_true")
    parser.add_argument("--docker", action="store_true")
    parser.add_argument("--gui", choices=("en", "pt-BR"))
    args = parser.parse_args()
    if not __debug__:
        parser.error("Enable assertions")
    command = ["swift", "test"]
    if args.tsan:
        command += ["--scratch-path", ".build/tsan-rc", "--sanitize=thread"]
    if args.skip_build:
        command.append("--skip-build")
    lab = None
    if args.docker:
        from docker_lab import Lab, PYTHON, pull_if_missing
        lab = Lab()
        pull_if_missing(PYTHON)
    with (lab.network() if lab else nullcontext()), tempfile.TemporaryDirectory() as temp, \
            Server(("127.0.0.1", 0), FolderService) as server:
        server.lab = lab
        server.sessions = {m: SessionFile(m, 151 << 20, folder=folder(m))
                           for m in ("parts", "partswap", "partmoved")}
        server.replacements = {}
        server.restored = server.reopening = False
        root = Path(temp)
        (root / "small").write_bytes(DATA)
        server.sessions["parts"].make_original(root / "large")
        env = dict(os.environ, MOUNTLY_DROPBOX_FOLDERS=str(server.server_port),
                   MOUNTLY_DROPBOX_FOLDER_ROOT=temp)
        env.pop("MOUNTLY_FOLDER_RESTORED", None)
        worker = Thread(target=server.serve_forever, daemon=True)
        worker.start()
        try:
            if args.gui:
                subprocess.run(["scripts/smoke.sh", args.gui],
                               env=dict(env, MOUNTLY_DROPBOX_COPY_UI=str(server.server_port)),
                               timeout=240, check=True)
                assert not ERRORS and server.replacements == {"moved": b"other client"}
                assert all(COUNTS[m, "upload"] == 1 for m in ("ordinary", "shared", "moved"))
                assert not COUNTS["moved", "readback"]
                print("PASS Dropbox UI, shared consent and changed directory", args.gui)
                return
            subprocess.run([*command, "--filter", "dropboxFolderWrites"], env=env, check=True,
                           timeout=360)
            assert {mode for (mode, op), count in COUNTS.items() if op == "upload" and count} == PUBLISHED
            assert all(COUNTS[m, "upload"] == 1 for m in PUBLISHED)
            assert all(COUNTS[m, "append"] == 9 for m in server.sessions)
            assert all(COUNTS[m, "folder"] == n for m, n in REPLACED.items())
            assert all(COUNTS[m, "grant"] == 0 for m in ("missing", "readonly", "malformed", "removed"))
            assert server.replacements == {m: b"other client" for m in MOVED}
            before = COUNTS.copy()
            server.reopening = True
            recover = ["swift", "test", "--skip-build", "--filter", "dropboxFolderRecover"]
            if args.tsan:
                recover += ["--scratch-path", ".build/tsan-rc", "--sanitize=thread"]
            subprocess.run(recover, env=env, check=True, timeout=90)
            assert not any(op in ("upload", "readback", "metadata", "grant")
                           for _, op in (COUNTS - before))
            server.restored = True
            subprocess.run(recover, env=dict(env, MOUNTLY_FOLDER_RESTORED="1"), check=True, timeout=120)
            assert not any(op in ("upload", "start", "append", "grant") for _, op in (COUNTS - before))
            assert all((COUNTS - before)[m, "readback"] == 1 for m in (*MOVED, "late"))
        finally:
            server.shutdown()
            worker.join()
            if ERRORS:
                print("Unexpected requests", ERRORS)
        assert not ERRORS
        assert server.replacements == {m: b"other client" for m in MOVED}
        assert (root / "small").read_bytes() == DATA
        server.sessions["parts"].check_original(root / "large")
        print("PASS Dropbox pinned folders, consent, changed sharing, read-only recovery and concurrent moves")


if __name__ == "__main__":
    main()
