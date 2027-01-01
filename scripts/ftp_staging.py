"""Keep a server-side record of the actual effects of interrupted FTP replacements."""

from collections import Counter, defaultdict, deque
from itertools import count
from pathlib import Path

from fixture_protocols import IMPLICIT_FTPS


class MutableTrace:
    """Bounded control-channel history for the mutable staging fixture only."""

    def __init__(self):
        self.channels = count(1)
        self.history = defaultdict(lambda: deque(maxlen=96))
        self.reads = defaultdict(Counter)
        self.aborts = Counter()
        self.sequences = Counter()

    def command(self, handler, command, args):
        if command == "ABOR" and not handler.stage_channel:
            self.aborts[handler.protocol_name] += 1
        if command == "CWD" and args:
            folder = Path(args[0]).name
            if folder == "Integrity-Mutable" or folder.startswith("Integrity-Mutable-"):
                if not handler.stage_channel:
                    handler.stage_channel = next(self.channels)
        if not handler.stage_channel:
            return
        # Record only command names, file roles and numeric replies. Avoid
        # paths, passive ports, command parameters and session secrets.
        if command not in StagedDisconnect.protocol_commands | {
            "CWD", "EPSV", "PASV", "ABOR", "REST", "TYPE", "SIZE", "QUIT"
        }:
            return
        event = command
        if command in ("STOR", "RETR", "SIZE", "RNFR", "RNTO") and args:
            name = Path(args[0]).name
            role = ("stage" if name.startswith("Mountly-upload-") else
                    "backup" if name.startswith("Mountly-backup-") else "target")
            event += "-" + role
            if command == "STOR" and name == "backupChanged.txt":
                handler.stage_inspection = []
        if handler.stage_inspection is not None and command in ("LIST", "RETR"):
            self.reads[handler.protocol_name][event] += 1
            handler.stage_inspection.append(event)
            if handler.stage_inspection == ["LIST", "RETR-stage", "RETR-backup"]:
                self.sequences[handler.protocol_name] += 1
        self.record(handler, event)

    def record(self, handler, event):
        self.history[handler.protocol_name].append(f"{handler.stage_channel}/{event}")

    def check(self, root, rounds, failed):
        if rounds is not None:
            for mode in StagedDisconnect.modes:
                actual = self.reads[mode]
                expected = Counter({"LIST": rounds, "RETR-stage": rounds, "RETR-backup": rounds})
                verified = 0
                for index in range(rounds):
                    folder = root / ("External-" + mode) / ("Integrity-Mutable-" + str(index))
                    if not folder.is_dir():
                        break
                    files = list(folder.iterdir())
                    uploads = [p for p in files if p.match("Mountly-upload-*.partial")]
                    backups = [p for p in files if p.match("Mountly-backup-*")]
                    if (len(files) != 2 or len(uploads) != 1 or len(backups) != 1
                            or uploads[0].read_bytes() != b"my-edit!"
                            or backups[0].read_bytes() != b"external"):
                        break
                    verified += 1
                print("FTP_REUSE", mode, dict(actual), "same_control", self.sequences[mode],
                      "other_aborts", self.aborts[mode], "verified", verified, flush=True)
                failed |= (actual != expected or self.sequences[mode] != rounds
                           or verified != rounds)
        if failed:
            for mode, events in self.history.items():
                print("FTP_CONTROL", mode, *events.copy(), flush=True)
        return not failed


class StagedDisconnect:
    modes = ("FTP", "FTPS", IMPLICIT_FTPS)
    reused = ("reusedList", "reusedStage", "reusedBackup",
              "receiptList", "receiptStage", "receiptBackup")
    lost_peer = ("peerCreate", "peerReplace", "peerEmptyCreate", "peerEmptyReplace",
                 "peerShortCreate", "peerShortReplace")
    cases = ("moved", "published", "backupList", "backupRead", "rollbackList",
             "rollbackRead", "unlock", "released", "inspect", "inspectRead") + reused + lost_peer
    protocol_commands = {"LIST", "MKD", "STOR", "RNFR", "RNTO", "RMD", "RETR", "DELE", "APPE"}

    def __init__(self, root):
        self.scenarios = {}
        self.inspections = {}
        for mode in self.modes:
            for case in self.cases:
                folder = root / f"Interruption-{mode}-{case}"
                folder.mkdir()
                if case not in self.reused and not case.endswith("Create"):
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

        if case in self.lost_peer:
            # Receive exactly the competing writer's data, then discard
            # only the final 226. Never disturb the publishing connection.
            if command == "STOR" and path.name == "sample.txt" and commands.count("STOR") == 2:
                handler.lose_transfer_reply = faults
            return False

        if (command == "RNTO" and commands.count("RNTO") == (1 if case == "moved" else 2)
                and case in ("moved", "published")) or (command == "RMD" and case == "released"):
            # The mutation happens. Only its response goes missing.
            faults.append("after-" + command)
            handler.lose_acknowledgement = True
            return False

        if case in self.reused:
            # Use an opaque identifier for the control channel, even when
            # the OS happens to reuse a port. Do not retain the connection.
            if command == "STOR" and commands.count("STOR") == 1:
                handler.initial_load = (mode, case)
                self.inspections[mode, case] = []
            if "RMD" not in commands or command not in ("LIST", "RETR"):
                return False
            step = ("List" if command == "LIST" else
                    "Stage" if path.name.startswith("Mountly-upload-") else
                    "Backup" if path.name.startswith("Mountly-backup-") else "Other")
            same = getattr(handler, "initial_load", None) == (mode, case)
            self.inspections[mode, case].append(step if same else "new-control")
            if case == "receipt" + step:
                # Deliver the entire data channel, including its EOF.
                # Do not cut the 125/150 preliminary response.
                handler.lose_transfer_reply = faults
                return False
            if case == "reused" + step:
                faults.append("before-" + step)
                handler.close()
                return True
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
            if case in self.lost_peer:
                replacing = case.endswith("Replace")
                data = b"" if "Empty" in case else b"exte" if "Short" in case else b"external"
                expected = ["MKD", "STOR"] + (["RNFR", "RNTO"] if replacing else []) + ["STOR", "RMD"]
                ok = (faults == ["after-data"] and mutations == expected and not claims
                      and target.is_file() and target.read_bytes() == data
                      and len(stages) == 1 and stages[0].read_bytes() == b"my-edit!"
                      and [p.read_bytes() for p in backups] == ([b"baseline"] if replacing else [])
                      and len(list(directory.iterdir())) == 2 + int(replacing))
                passed = passed and ok
                print("FTP_PEER", mode, case, faults, mutations, "ok", ok, flush=True)
                if not ok:
                    print("FTP_PEER_SEQUENCE", commands, flush=True)
                continue
            expected = ["MKD", "STOR", "RNFR", "RNTO"]
            if case == "published":
                expected += ["RNFR", "RNTO"]
            elif case != "moved":
                expected.append("STOR")
            expected.append("RMD")
            reused_ok = True
            if case in self.reused:
                expected.insert(0, "STOR")
                steps = ["List", "Stage", "Backup"]
                through = next(i for i, step in enumerate(steps) if case.endswith(step))
                reused_ok = self.inspections.get((mode, case)) == steps[:through + 1]
            ok = (reused_ok and len(faults) == 1 and mutations == expected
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
                print("FTP_STAGE_SEQUENCE", commands, self.inspections.get((mode, case)), flush=True)
        return passed
