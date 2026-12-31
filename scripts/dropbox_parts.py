"""A disposable Dropbox upload session with distinct, reproducible 4 MiB blocks."""

from hashlib import sha256
import json
import socket

from cloud_copy_lab import before_receipt
from dropbox_lab import COUNTS, REV, mark

BLOCK = 4 << 20
PART = 16 << 20


class SessionFile:
    def __init__(self, mode, count, *, folder=None):
        self.mode = mode
        self.count = count
        self.offset = 0
        self.changed = False
        self.name = f"Relatório {mode} 😀.bin"
        self.remote_path = (folder["id"] if folder else "") + "/" + self.name
        visible = (folder["path_display"] if folder else "") + "/" + self.name
        self.session = "pid_upload_session:synthetic-" + mode
        self.blocks = [sha256(self.bytes_at(i)).digest() for i in range(0, count, BLOCK)]
        self.metadata = dict(name=self.name, path_display=visible, id="id:sample",
                             rev=REV, is_downloadable=True, size=count,
                             content_hash=sha256(b"".join(self.blocks)).hexdigest())

    def bytes_at(self, offset):
        n = min(self.count - offset, BLOCK)
        marker = (offset // BLOCK) ^ (128 if self.mode == "together" else 0)
        return bytes([marker ^ int(self.changed and offset == 0)]) + bytes(n - 1)

    def change_first_byte(self):
        self.changed = True
        self.blocks[0] = sha256(self.bytes_at(0)).digest()
        self.metadata.update(rev=REV + "e", content_hash=sha256(b"".join(self.blocks)).hexdigest())

    def make_original(self, path):
        with path.open("xb") as original:
            original.truncate(self.count)
            for offset in range(0, self.count, BLOCK):
                original.seek(offset)
                original.write(bytes([offset // BLOCK]))

    def check_original(self, path):
        with path.open("rb") as original:
            for block in self.blocks:
                assert sha256(original.read(BLOCK)).digest() == block
            assert original.read(1) == b""

    def handle(self, handler, size):
        mode, path = self.mode, handler.path
        if path == "/2/files/get_metadata":
            assert json.loads(handler.rfile.read(size)) == {"path": self.remote_path}
            call = mark(mode, "metadata")
            if mode == "partpreempt" and call == 2:
                assert self.offset == self.count
                handler.compete(mode)
                return handler.reply({**self.metadata, ".tag": "file", "size": 14})
            if not COUNTS[mode, "upload"] or mode == "partabsent":
                return handler.reply({"error": {".tag": "path", "path": {".tag": "not_found"}}}, 409)
            if mode == "partwrongrev" and call == 4:
                return handler.reply({**self.metadata, ".tag": "file", "rev": "b1c10ce0dd79"})
            return handler.reply({**self.metadata, ".tag": "file"})

        arg = json.loads(handler.headers["Dropbox-API-Arg"])
        if path == "/2/files/download":
            assert size == 0 and arg == {"path": "rev:" + REV}
            assert COUNTS[mode, "upload"] == 1 and mark(mode, "readback") == 1
            assert handler.headers["Range"] == f"bytes=0-{self.count - 1}"
            handler.send_response(206)
            handler.send_header("Content-Length", str(self.count))
            handler.send_header("Content-Range", f"bytes 0-{self.count-1}/{self.count}")
            handler.send_header("Dropbox-API-Result", json.dumps(self.metadata))
            handler.end_headers()
            for i in range(0, self.count, BLOCK):
                if mode == "partcutread" and i == PART:
                    handler.close_connection = True
                    return
                block = self.bytes_at(i)
                if mode == "partcorrupt" and i == PART:
                    block = b"X" + block[1:]
                handler.wfile.write(block)
            return

        assert handler.headers["Content-Type"] == "application/octet-stream"
        assert handler.headers.get_all("Content-Length") == [str(size)]
        cursor = dict(session_id=self.session, offset=self.offset)
        if self.offset == self.count:
            assert path == "/2/files/upload_session/finish" and size == 0
            assert handler.client_address != self.last_part_address
            assert COUNTS[mode, "metadata"] == 2 and mark(mode, "upload") == 1
            assert arg == dict(cursor=cursor, commit=dict(path=self.remote_path, mode="add",
                                                         autorename=False, strict_conflict=True))
            if mode in ("partlost", "partabsent"):
                handler.close_connection = True
                return
            if mode == "partrace":
                handler.compete(mode)
                return handler.reply({"error": {".tag": "path", "path": {
                    "reason": {".tag": "conflict", "conflict": {".tag": "file"}}}}}, 409)
            if mode in ("partfinishhold", "partreopen"):
                return handler.stall(mode)
            assert mode in ("cost", "together", "partcorrupt", "partcutread", "partwrongrev",
                           "parts", "partmoved")
            before_receipt(handler.server, mode)
            return handler.reply(self.metadata)

        assert size == min(PART, self.count - self.offset)
        end = self.offset + size
        chunks = self.blocks[self.offset // BLOCK:(end + BLOCK - 1) // BLOCK]
        digest = sha256(b"".join(chunks)).hexdigest()
        if self.offset == 0:
            assert path == "/2/files/upload_session/start" and mark(mode, "start") == 1
            assert arg == dict(content_hash=digest, close=False)
        else:
            assert path == "/2/files/upload_session/append_v2"
            assert mark(mode, "append") == self.offset // PART
            assert arg == dict(content_hash=digest, close=end == self.count, cursor=cursor)
        if mode == "partearly" and self.offset == 0:
            handler.close_connection = True
            handler.response(200, json.dumps(dict(session_id=self.session)).encode(),
                             [("Content-Type", "application/json"), ("Connection", "close")])
            handler.connection.shutdown(socket.SHUT_WR)
            handler.connection.settimeout(5)
            received = len(handler.rfile.read(size))
            assert received < size
            mark(mode, "incomplete")
            print("EARLY_SESSION", received, "of", size, flush=True)
            return
        if mode == "partcut" and self.offset == PART:
            assert len(handler.rfile.read(32771)) == 32771
            handler.close_connection = True
            return
        for pos in range(self.offset, end, BLOCK):
            expected = self.bytes_at(pos)
            assert handler.rfile.read(len(expected)) == expected
        self.offset = end
        self.last_part_address = handler.client_address
        if end == size:
            return handler.reply(dict(session_id="invalid\nsession" if mode == "partbadid" else self.session))
        if end == PART * 2:
            if mode == "partbadack":
                return handler.reply({"confirmed": True})
            if mode == "partlostack":
                handler.close_connection = True
                return
            if mode == "partoffset":
                return handler.reply({"error": {".tag": "incorrect_offset", "correct_offset": end + 1}}, 409)
            if mode == "partdigest":
                return handler.reply({"error": {".tag": "content_hash_mismatch"}}, 409)
            if mode == "parthold":
                return handler.stall(mode)
        return handler.reply(None)
