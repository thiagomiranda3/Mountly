"""Drop an implicit FTPS connection before login on isolated loopback servers."""

import argparse
from collections import Counter
from contextlib import ExitStack
import os
from pathlib import Path
import socket
import struct
import subprocess
import tempfile
import threading

from fixtures import configure_ftps, DummyAuthorizer, FTPServer, ImplicitFTPS

CASES = ("reset", "repeat", "cancel", "session", "untrusted")


def configure(mode):
    events = Counter()

    class Control(ImplicitFTPS):
        def handle(self):
            events["connect"] += 1
            if mode != "untrusted" and (events["connect"] == 1 or mode == "repeat"):
                # Close just this synthetic accepted control connection.
                self.socket.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
                self.close()
                return
            super().handle()

        def process_command(self, cmd, *args, **kwargs):
            if cmd in ("USER", "MKD", "STOR", "RNFR", "RNTO", "DELE"):
                events[cmd] += 1
            super().process_command(cmd, *args, **kwargs)

    return FTPServer(("127.0.0.1", 0), Control), events


def trial(root, skip, rounds=1):
    auth = DummyAuthorizer()
    files = root / "server"
    files.mkdir(mode=0o700)
    auth.add_user("fixture", "test-only", str(files), perm="elradfmw")
    cert = configure_ftps(root, auth)
    with ExitStack() as stack:
        endpoints = {}
        cases = ("reset",) + tuple(f"reset-{i}" for i in range(2, rounds + 1)) + CASES[1:]
        for name in cases:
            (files / name).mkdir()
            endpoints[name] = configure(name)
        main = endpoints["reset"][0]
        stopping = threading.Event()

        def serve():
            while not stopping.is_set():
                main.ioloop.loop(timeout=0.1, blocking=False)

        worker = threading.Thread(target=serve, daemon=True)
        stack.callback(main.close_all)
        worker.start()
        stack.callback(worker.join, 5)
        stack.callback(stopping.set)
        for trusted in (True, False):
            env = os.environ.copy()
            env.pop("MOUNTLY_TEST_CA", None)
            if trusted:
                env["MOUNTLY_TEST_CA"] = str(cert)
            choices = cases[:-1] if trusted else cases[-1:]
            env["MOUNTLY_CONTROL_TRIAL"] = ",".join(
                f"{mode}={endpoints[mode][0].socket.getsockname()[1]}" for mode in choices
            )
            args = ["swift", "test", "--filter", "ftpControlBeforeLogin"]
            if skip or not trusted:
                args.append("--skip-build")
            status = subprocess.run(args, env=env, timeout=540)
            for mode in choices:
                events = endpoints[mode][1]
                print("CONTROL", mode, dict(events), flush=True)
            status.check_returncode()
        for mode, (_, events) in endpoints.items():
            folder = files / mode
            if mode == "reset" or mode.startswith("reset-"):
                assert events == Counter(connect=2, USER=1, MKD=1, STOR=1, RNFR=1, RNTO=1), events
                item = folder / "new.txt"
                assert list(folder.iterdir()) == [item] and item.read_bytes() == b"fixture upload"
            else:
                assert events == Counter(connect=2 if mode == "repeat" else 1), events
                assert not list(folder.iterdir())
        print("PASS connection reset before FTPS login, no TLS downgrade, no command replay")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--skip-build", action="store_true")
    parser.add_argument(
        "--rounds", type=int, default=4,
        help="Independent initial resets on separate loopback ports",
    )
    args = parser.parse_args()
    if not 1 <= args.rounds <= 128:
        parser.error("--rounds must be between 1 and 128")
    with tempfile.TemporaryDirectory(prefix="mountly-controls-") as base:
        trial(Path(base), args.skip_build, args.rounds)
