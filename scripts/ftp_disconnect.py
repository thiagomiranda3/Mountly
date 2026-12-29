"""Count FTP mutations around a single, deliberately lost exchange in a test folder."""
from pathlib import Path

from fixture_protocols import IMPLICIT_FTPS


class FTPDisconnect:
    modes = ("FTP", "FTPS", IMPLICIT_FTPS)
    cases = ("first", "repeat", "changed", "claim", "reserved", "published", "cancel", "session",
             "during", "later", "competing")

    def __init__(self, root):
        self.commands = {}
        for mode in self.modes:
            for case in self.cases:
                path = root / ("Opening-" + mode + "-" + case)
                path.mkdir()
                self.commands[path.resolve()] = (mode, case, [])

    def before(self, handler, cmd, args):
        if cmd not in ("LIST", "MKD", "STOR", "RNTO") or not args:
            return False
        path = Path(args[0])
        directory = path if cmd == "LIST" else path.parent
        record = self.commands.get(directory.resolve())
        if not record:
            return False
        mode, case, commands = record
        assert mode == handler.protocol_name
        commands.append(cmd)
        if cmd == "LIST":
            attempt = commands.count(cmd)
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
            expected = (b"second writer" if case in ("changed", "during", "later") else
                        b"M" * 65536 if case in ("first", "published") else None)
            counts = tuple(commands.count(c) for c in ("MKD", "STOR", "RNTO"))
            allowed = {"first": (1, 1, 1), "repeat": (0, 0, 0), "changed": (1, 0, 0),
                       "cancel": (0, 0, 0), "session": (0, 0, 0),
                       "during": (1, 0, 0), "later": (1, 1, 0), "competing": (1, 0, 0),
                       "claim": (1, 0, 0), "reserved": (1, 0, 0), "published": (1, 1, 1)}
            abandoned = list(path.glob("Mountly-lock-*.lock"))
            partials = list(path.glob("Mountly-upload-*.partial"))
            ok = (data == expected and counts == allowed[case]
                  and len(abandoned) == int(case in ("claim", "competing"))
                  and len(partials) == int(case == "later"))
            if case == "competing":
                ok = ok and abandoned[0].name.endswith("-other.lock")
            if case == "later":
                ok = ok and partials[0].read_bytes() == b"M" * 65536
            if case in ("repeat", "reserved"):
                ok = ok and commands.count("LIST") == 2
            if case in ("cancel", "session"):
                ok = ok and commands == ["LIST"]
            if case == "first":
                ok = ok and commands[:5] == ["LIST", "LIST", "MKD", "LIST", "STOR"]
            if case in ("during", "competing"):
                ok = ok and commands == ["LIST", "MKD", "LIST"]
            if case == "later":
                ok = ok and commands == ["LIST", "MKD", "LIST", "STOR", "LIST"]
            passed = passed and ok
            print("FTP_OPEN", mode, case, commands, "size", len(data) if data else None,
                  "reservations", len(abandoned), "ok", ok, flush=True)
        return passed
