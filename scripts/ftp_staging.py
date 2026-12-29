"""Keep a server-side record of the actual effects of interrupted FTP replacements."""

from pathlib import Path

from fixture_protocols import IMPLICIT_FTPS


class StagedDisconnect:
    modes = ("FTP", "FTPS", IMPLICIT_FTPS)
    cases = ("moved", "published", "backupList", "backupRead", "rollbackList",
             "rollbackRead", "unlock", "released", "inspect", "inspectRead")
    protocol_commands = {"LIST", "MKD", "STOR", "RNFR", "RNTO", "RMD", "RETR", "DELE", "APPE"}

    def __init__(self, root):
        self.scenarios = {}
        for mode in self.modes:
            for case in self.cases:
                folder = root / f"Interruption-{mode}-{case}"
                folder.mkdir()
                (folder / "sample.txt").write_bytes(b"baseline")
                self.scenarios[folder.resolve()] = (mode, case, [], [])

    def before(self, handler, command, args):
        if command not in self.protocol_commands or not args:
            return False
        path = Path(args[0])
        directory = path if command == "LIST" else path.parent
        scenario = self.scenarios.get(directory.resolve())
        if not scenario:
            return False
        mode, case, commands, faults = scenario
        assert mode == handler.protocol_name
        commands.append(command)
        if faults:
            return False

        if (command == "RNTO" and commands.count("RNTO") == (1 if case == "moved" else 2)
                and case in ("moved", "published")) or (command == "RMD" and case == "released"):
            # The mutation happens. Only its response goes missing.
            faults.append("after-" + command)
            handler.lose_acknowledgement = True
            return False

        if commands.count("STOR") != 2:
            return False
        # The second upload is a different client changing the displaced
        # original. Verify both its bytes and the staged upload independently.
        last_upload = len(commands) - commands[::-1].index("STOR")
        since_peer = commands[last_upload:]
        cuts = {
            "unlock": command == "RMD",
            "inspect": "RMD" in since_peer and command == "LIST",
            "inspectRead": "RMD" in since_peer and command == "RETR",
            "backupList": command == "LIST" and since_peer.count("LIST") == 1,
            "rollbackList": command == "LIST" and since_peer.count("LIST") == 2,
            "backupRead": (command == "RETR" and path.name.startswith("Mountly-backup-")
                           and since_peer.count("RETR") == 1),
            "rollbackRead": (command == "RETR" and path.name.startswith("Mountly-backup-")
                             and since_peer.count("RETR") == 2),
        }
        if not cuts.get(case, False):
            return False
        faults.append("before-" + command)
        handler.close()
        return True

    def check(self):
        passed = True
        for directory, (mode, case, commands, faults) in self.scenarios.items():
            target = directory / "sample.txt"
            backups = list(directory.glob("Mountly-backup-*"))
            stages = list(directory.glob("Mountly-upload-*.partial"))
            claims = list(directory.glob("Mountly-lock-*.lock"))
            mutations = [c for c in commands if c not in ("LIST", "RETR")]
            expected = ["MKD", "STOR", "RNFR", "RNTO"]
            if case == "published":
                expected += ["RNFR", "RNTO"]
            elif case != "moved":
                expected.append("STOR")
            expected.append("RMD")
            ok = (len(faults) == 1 and mutations == expected
                  and len(backups) == 1
                  and backups[0].read_bytes() == (
                      b"baseline" if case in ("moved", "published") else b"external")
                  and len(claims) == int(case == "unlock")
                  and all(p.is_dir() and not any(p.iterdir()) for p in claims)
                  and len(list(directory.iterdir())) == 2 + len(claims))
            if case == "published":
                ok = ok and not stages and target.is_file() and target.read_bytes() == b"my-edit!"
            else:
                ok = (ok and not target.exists() and len(stages) == 1
                      and stages[0].read_bytes() == b"my-edit!")
            passed = passed and ok
            print("FTP_STAGE", mode, case, faults, mutations, "ok", ok, flush=True)
            if not ok:
                print("FTP_STAGE_SEQUENCE", commands, flush=True)
        return passed
