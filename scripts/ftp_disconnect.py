"""Count FTP mutations around a single, deliberately lost exchange in a test folder."""
from pathlib import Path

from fixture_protocols import IMPLICIT_FTPS


class FTPDisconnect:
    modes = ("FTP", "FTPS", IMPLICIT_FTPS)
    cases = ("first", "repeat", "changed", "claim", "reserved", "published", "cancel", "session")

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
            if case == "changed" and attempt == 1:
                (directory / "sample.bin").write_bytes(b"second writer")
            if (case in ("first", "changed", "cancel", "session") and attempt == 1
                    or case == "repeat"
                    or case == "reserved" and attempt == 2):
                handler.close()
                return True
        if case == "claim" and cmd == "MKD" or case == "published" and cmd == "RNTO":
            handler.lose_acknowledgement = True
        return False

    def check(self):
        passed = True
        for path, (mode, case, commands) in self.commands.items():
            target = path / "sample.bin"
            data = target.read_bytes() if target.exists() else None
            expected = (b"second writer" if case == "changed" else
                        b"M" * 65536 if case in ("first", "published") else None)
            counts = tuple(commands.count(c) for c in ("MKD", "STOR", "RNTO"))
            allowed = {"first": (1, 1, 1), "repeat": (0, 0, 0), "changed": (1, 0, 0),
                       "cancel": (0, 0, 0), "session": (0, 0, 0),
                       "claim": (1, 0, 0), "reserved": (1, 0, 0), "published": (1, 1, 1)}
            abandoned = list(path.glob("Mountly-lock-*.lock"))
            ok = (data == expected and counts == allowed[case]
                  and len(abandoned) == int(case == "claim")
                  and not list(path.glob("Mountly-upload-*.partial")))
            if case in ("repeat", "reserved"):
                ok = ok and commands.count("LIST") == 2
            if case in ("cancel", "session"):
                ok = ok and commands == ["LIST"]
            if case == "first":
                ok = ok and commands[:3] == ["LIST", "LIST", "MKD"]
            passed = passed and ok
            print("FTP_OPEN", mode, case, commands, "size", len(data) if data else None,
                  "reservations", len(abandoned), "ok", ok, flush=True)
        return passed
