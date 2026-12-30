"""Count FTP mutations around a single, deliberately lost exchange in a test folder."""
import socket
import struct
import time
from pathlib import Path

from pyftpdlib.handlers import FTPHandler

from fixture_protocols import IMPLICIT_FTPS


class FTPDisconnect:
    modes = ("FTP", "FTPS", IMPLICIT_FTPS)
    recovered = ("early226", "list226", "finder226", "image226", "snapshot226", "visible226")
    cuts = ("shortStat", "shortList", "shortEmpty", "shortAgain", "shortCancel", "shortSession", "shortDirect")
    resets = ("reset125", "reset150", "twice125", "cancel150", "session125", "direct150")
    lookups = recovered + cuts + resets + ("twice226", "refused", "cancel226", "session226", "direct226")
    cases = ("first", "repeat", "changed", "claim", "reserved", "published", "cancel", "session",
             "during", "later", "competing", "prepare226", "reserved226", "staged226",
             "shortReserved", "shortStaged", "abortRead", "abortUpload", "reserved125", "staged150",
             "replace426") + lookups

    def __init__(self, root):
        self.resets_sent = {}
        self.commands = {}
        self.replies = {}
        for mode in self.modes:
            for case in self.cases:
                path = root / ("Opening-" + mode + "-" + case)
                path.mkdir()
                self.commands[path.resolve()] = (mode, case, [])
                if case == "replace426":
                    (path / "sample.bin").write_bytes(b"baseline")
                if case in self.lookups or case == "abortRead":
                    (path / "sample.bin").write_bytes(b"second writer")
                if case in self.lookups or case == "prepare226":
                    self.replies[path.resolve()] = []

    def after_type(self, handler):
        # Reproduce the observed ordering: TYPE, 200, 226, LIST. No user
        # files, other listeners or client-side state are involved.
        path = Path(handler.fs.ftp2fs(handler.fs.cwd)).resolve()
        if path not in self.replies:
            return
        mode, case, _ = self.commands[path]
        if mode != handler.protocol_name or getattr(handler, "opening_type", False):
            return
        handler.opening_type = True
        self.replies[path].append("TYPE")
        if case == "twice226" or (case not in self.cuts + self.resets + ("refused",) and len(self.replies[path]) == 1):
            handler.respond("226 Transfer complete.")

    def reset_data(self, handler, path, code):
        # Drop just the data connection after LIST has been accepted.
        # The client may only see 125/150 if it retires control before 426.
        handler.respond(code + " Opening data connection.")
        deadline = time.monotonic() + 5

        def cut():
            if not handler.connected:
                return
            peer = handler.data_channel
            if peer is None or getattr(peer, "_ssl_accepting", False):
                if time.monotonic() < deadline:
                    handler.ioloop.call_later(0.01, cut)
                else:
                    handler.close()
                return
            peer.socket.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
            # The loopback peer deliberately omits TLS close_notify.
            FTPHandler.dtp_handler.close(peer)
            self.resets_sent[path] = self.resets_sent.get(path, 0) + 1
            if handler.connected:
                handler.respond("426 Transfer aborted.")

        handler.ioloop.call_later(0.01, cut)

    def before(self, handler, cmd, args):
        recorded = ("LIST", "MKD", "STOR", "RNTO")
        if cmd not in recorded + ("RETR", "RNFR", "DELE", "RMD", "APPE", "MLSD") or not args:
            return False
        path = Path(args[0])
        directory = path if cmd in ("LIST", "MLSD") else path.parent
        record = self.commands.get(directory.resolve())
        if not record:
            return False
        mode, case, commands = record
        assert mode == handler.protocol_name
        if (case == "abortRead" and cmd == "RETR") or (case == "abortUpload" and cmd == "STOR"):
            handler.abort_transfer = True
        if cmd not in recorded and case not in self.lookups and case not in ("abortRead", "replace426"):
            return False
        commands.append(cmd)
        if cmd == "LIST":
            attempt = commands.count(cmd)
            if (case in self.resets and (attempt == 1 or case == "twice125")
                    or case == "reserved125" and attempt == 2
                    or case == "staged150" and attempt == 3):
                self.reset_data(handler, directory.resolve(), case[-3:])
                return True
            if case == "replace426" and "MKD" in commands and commands[-2] == "MKD":
                # Send a valid listing, then fail its final reply. Valid rows
                # must not be treated as evidence of an exclusive reservation.
                handler.abort_transfer = True
            if (case in self.cuts and (attempt == 1 or case == "shortAgain")
                    or case == "shortReserved" and attempt == 2
                    or case == "shortStaged" and attempt == 3):
                # A complete, parseable row from the wrong version. Only
                # the final control reply says this listing was truncated.
                handler.abort_transfer = True
                handler.push_dtp_data(
                    b"" if case == "shortEmpty" else b"-rw-r--r--   1 root root 5 Nov  3 09:45 sample.bin\r\n",
                    cmd="LIST")
                return True
            # Return a completion in place of the preliminary response after
            # a mutation. No publication phase may retry those lookups.
            if (case == "reserved226" and attempt == 2) or (case == "staged226" and attempt == 3):
                handler.respond("226 Transfer complete.")
                return True
            if case == "refused":
                handler.respond("550 Listing unavailable.")
                return True
            if (case == "changed" and attempt == 1) or (case == "during" and attempt == 2):
                (directory / "sample.bin").write_bytes(b"second writer")
            if case == "competing" and attempt == 2:
                found, = directory.glob("Mountly-lock-*.lock")
                prefix = found.name[:len("Mountly-lock-") + 65]
                (directory / (prefix + "other.lock")).mkdir()
            if (case in ("first", "changed", "cancel", "session") and attempt == 1
                    or case == "repeat"
                    or case == "reserved" and attempt == 2):
                handler.close()
                return True
        if case == "later" and cmd == "STOR":
            (directory / "sample.bin").write_bytes(b"second writer")
        if case == "claim" and cmd == "MKD" or case == "published" and cmd == "RNTO":
            handler.lose_acknowledgement = True
        return False

    def check(self):
        passed = True
        for path, (mode, case, commands) in self.commands.items():
            target = path / "sample.bin"
            data = target.read_bytes() if target.exists() else None
            if case in self.resets + ("reserved125", "staged150"):
                expected = 2 if case == "twice125" else 1
                if self.resets_sent.get(path, 0) != expected:
                    print("FTP_RESET_MISSING", mode, case, flush=True)
                    passed = False
            if case in self.lookups:
                retried = self.recovered + ("twice226", "shortStat", "shortList", "shortEmpty",
                                            "shortAgain", "reset125", "reset150", "twice125")
                wanted = 2 if case in retried else 1
                sessions = len(self.replies[path])
                ok = (sessions == wanted and data == b"second writer"
                      and commands.count("LIST") == len(commands) == wanted
                      and list(path.iterdir()) == [target])
                passed = passed and ok
                print("FTP_PRELIMINARY", mode, case, "sessions", sessions,
                      "commands", commands, "ok", ok, flush=True)
                continue
            if case == "replace426":
                ok = (commands == ["LIST", "LIST", "MKD", "LIST", "RMD"]
                      and data == b"baseline" and list(path.iterdir()) == [target])
                passed = passed and ok
                print("FTP_OPEN", mode, case, commands, "original", data == b"baseline", "ok", ok, flush=True)
                continue
            if case == "abortRead":
                ok = commands == ["LIST", "RETR"] and data == b"second writer" and list(path.iterdir()) == [target]
                passed = passed and ok
                print("FTP_OPEN", mode, case, commands, "ok", ok, flush=True)
                continue
            expected = (b"second writer" if case in ("changed", "during", "later") else
                        b"M" * 65536 if case in ("first", "published", "prepare226") else None)
            counts = tuple(commands.count(c) for c in ("MKD", "STOR", "RNTO"))
            allowed = {"first": (1, 1, 1), "repeat": (0, 0, 0), "changed": (1, 0, 0),
                       "prepare226": (1, 1, 1), "reserved226": (1, 0, 0), "staged226": (1, 1, 0),
                       "reserved125": (1, 0, 0), "staged150": (1, 1, 0),
                       "shortReserved": (1, 0, 0), "shortStaged": (1, 1, 0), "abortUpload": (1, 1, 0),
                       "cancel": (0, 0, 0), "session": (0, 0, 0),
                       "during": (1, 0, 0), "later": (1, 1, 0), "competing": (1, 0, 0),
                       "claim": (1, 0, 0), "reserved": (1, 0, 0), "published": (1, 1, 1)}
            abandoned = list(path.glob("Mountly-lock-*.lock"))
            partials = list(path.glob("Mountly-upload-*.partial"))
            ok = (data == expected and counts == allowed[case]
                  and len(abandoned) == int(case in ("claim", "competing"))
                  and len(partials) == int(case in ("later", "staged226", "shortStaged", "abortUpload", "staged150")))
            if case == "competing":
                ok = ok and abandoned[0].name.endswith("-other.lock")
            if case in ("later", "staged226", "shortStaged", "abortUpload", "staged150"):
                ok = ok and partials[0].read_bytes() == b"M" * 65536
            if case in ("repeat", "reserved"):
                ok = ok and commands.count("LIST") == 2
            if case in ("cancel", "session"):
                ok = ok and commands == ["LIST"]
            if case in ("first", "prepare226"):
                ok = ok and commands[:5] == ["LIST", "LIST", "MKD", "LIST", "STOR"]
            if case in ("during", "competing", "reserved226", "shortReserved", "reserved125"):
                ok = ok and commands == ["LIST", "MKD", "LIST"]
            if case == "abortUpload":
                ok = ok and commands == ["LIST", "MKD", "LIST", "STOR"]
            if case in ("later", "staged226", "shortStaged", "staged150"):
                ok = ok and commands == ["LIST", "MKD", "LIST", "STOR", "LIST"]
            passed = passed and ok
            print("FTP_OPEN", mode, case, commands, "size", len(data) if data else None,
                  "reservations", len(abandoned), "ok", ok, flush=True)
        return passed
