"""Hold two successful final replies while a third approved upload cancels."""
import argparse
import os
from pathlib import Path
import re
import subprocess
import tempfile
import threading

import dropbox_copy_lab as box
import google_drive_copy_lab as drive
import onedrive_copy_lab as graph
from cloud_copy_lab import CALLS, ERRORS, CopyServer, owner


class ParallelDropbox(box.CopyService):
    def reply(self, body, status=200):
        if isinstance(body, dict) and "account_id" in body:
            token = body.get("access_token") or self.headers["Authorization"].removeprefix("Bearer ")
            mode = re.fullmatch(r"sample-([a-z]+)-first", token).group(1)
            subject = owner(mode)
            body["account_id"] = "dbid:Example_" + subject
            if "email" in body:
                body["email"] = ("teste" if subject == "test" else subject) + "@example.invalid"
        super().reply(body, status)


class Traffic:
    # Keep-alive shutdown after the transfer is not a new request.
    def parse_request(self):
        if (self.server.signals / "idle").exists():
            self.server.idle_traffic.set()
        return super().parse_request()


def run(service, args, cmd):
    if service == "dropbox":
        handler, server_type = ParallelDropbox, box.Server
        counts, errors = box.COUNTS, box.ERRORS
        first, upload, read = "cost", "upload", "readback"
    else:
        provider = drive if service == "drive" else graph
        provider.EDGES.update(measured=args.mib << 20, together=args.mib << 20, smallcopy=1)
        handler = drive.Drive if service == "drive" else graph.Graph
        server_type = CopyServer
        counts, errors = CALLS, ERRORS
        first, upload, read = "measured", "last", "read"
    counts.clear()
    second = "together" if args.pair else "smallcopy"

    class ActiveCopy(Traffic, handler):
        pass

    with tempfile.TemporaryDirectory(prefix="mountly-parallel-") as temp, server_type(
            ("127.0.0.1", 0), ActiveCopy) as server:
        server.idle_traffic = threading.Event()
        server.signals = Path(temp)
        server.hold_receipts = True
        server.lab = None
        server.connection_ms = 0
        server.mib = args.mib
        if service == "dropbox" and args.mib > 150:
            modes = (first, second) if args.pair else (first,)
            server.sessions = {mode: box.SessionFile(mode, args.mib << 20) for mode in modes}
        worker = threading.Thread(target=server.serve_forever, daemon=True)
        worker.start()
        try:
            env = dict(os.environ, MOUNTLY_PARALLEL_PROVIDER=service,
                       MOUNTLY_PARALLEL_ROOT=temp, MOUNTLY_PARALLEL_PORT=str(server.server_port),
                       MOUNTLY_PARALLEL_MIB=str(args.mib), MOUNTLY_PARALLEL_PAIR=str(int(args.pair)),
                       MOUNTLY_PARALLEL_IDLE=str(args.idle))
            result = subprocess.run(cmd, env=env, timeout=300)
        finally:
            server.shutdown()
            worker.join()
        assert not errors, errors
        result.check_returncode()
        assert (server.signals / "idle").is_file()
        assert not server.idle_traffic.is_set(), "network traffic after the transfers"
        for mode in (first, second):
            assert counts[mode, upload] == counts[mode, read] == 1, counts
        if service == "dropbox" and args.mib > 150:
            assert not counts["queued", "start"]
            for mode in server.sessions:
                assert counts[mode, "start"] == 1 and counts[mode, "append"] == (args.mib - 1) // 16
        # All three users had completed approval before starting. Even the
        # small metadata probe after admission must be absent for the third.
        if service == "drive":
            assert counts["queued", "reserve"] == 1 and not counts["queued", "create"]
        elif service == "onedrive":
            assert counts["queued", "folder"] == 1 and not counts["queued", "lookup"]
        else:
            assert counts["queued", "identity"] == 1 and not counts["queued", "metadata"]
        assert not counts["queued", upload] and not counts["queued", read], counts
        print("PASS", service, second, "two uploads and readbacks, no request for queued operation")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--skip-build", action="store_true")
    parser.add_argument("--tsan", action="store_true")
    parser.add_argument("--service", choices=("drive", "onedrive", "dropbox"))
    parser.add_argument("--mib", type=int, default=16)
    parser.add_argument("--pair", action="store_true", help="two large files instead of one plus one byte")
    parser.add_argument("--idle", type=int, default=1, help="seconds after completion")
    args = parser.parse_args()
    if not __debug__:
        raise RuntimeError("Run this fixture with assertions enabled")
    limit = 1024
    if not 1 <= args.mib <= limit or not 0 <= args.idle <= 60:
        parser.error(f"Use --mib 1...{limit} and --idle 0...60")
    cmd = ["swift", "test", "--filter", "cloudCopyParallelLab"]
    if args.tsan:
        cmd.extend(["--scratch-path", ".build/tsan-rc", "--sanitize=thread"])
    if args.skip_build:
        cmd.append("--skip-build")
    for name in ([args.service] if args.service else ("drive", "onedrive", "dropbox")):
        run(name, args, cmd)
        if "--skip-build" not in cmd:
            cmd.append("--skip-build")


if __name__ == "__main__":
    main()
