"""Hold rclone listing and payload responses during cancellation and session changes."""

import argparse
import os
from pathlib import Path
import secrets
import subprocess
import tempfile
from threading import Lock
import time

from vault_cost import reader_config, serve


def run(root, args):
    binary = Path(os.environ.get("MOUNTLY_RCLONE", ".build/tools/rclone")).resolve(strict=True)
    dav = root / "dav"
    dav.mkdir(mode=0o700)
    (root / "original").write_bytes(os.urandom((1 << 20) + 137))
    lock = Lock()
    turns = []
    timed_out = []

    def hold(method):
        with lock:
            try:
                mode = (root / "arm").read_text()
            except FileNotFoundError:
                return
            if method != ("GET" if mode.endswith("-read") else "PROPFIND"):
                return
            (root / "arm").unlink()
            turns.append(mode)
        (root / (mode + ".ready")).touch(exist_ok=False)
        end = time.monotonic() + 5
        while not (root / (mode + ".go")).exists():
            if time.monotonic() > end:
                timed_out.append(mode)
                return
            time.sleep(0.02)

    server, worker = serve(dav, [], before=hold)
    try:
        # Populate a local-only copy before exercising the independent remote.
        conf = reader_config(root, binary, secrets.token_urlsafe(30).encode(), server.bind_addr[1],
                             local_writer=True)
        subprocess.run([binary, "--config", conf, "copyto", "original", "writer:file"],
                       cwd=root, env={"HOME": str(root), "PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"},
                       check=True, timeout=20)
        env = dict(os.environ, MOUNTLY_RCLONE=str(binary), MOUNTLY_CLOUD_INTERRUPTS=str(root))
        build = ["--skip-build"] if args.skip_build else []
        subprocess.run(["swift", "test", *build, "--filter", "cloudInterruptionFixture"],
                       env=env, check=True, timeout=420)
    finally:
        server.stop()
        worker.join(timeout=6)
        print("CLOUD_SERVER", turns, "timeouts", timed_out)
    if worker.is_alive() or len(set(turns)) != 8 or timed_out:
        raise RuntimeError("Incomplete interruption observations")
    print("PASS same volume resumed before each held cloud response was released")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--skip-build", action="store_true")
    with tempfile.TemporaryDirectory(prefix="mountly-cloud-stop-") as temp:
        run(Path(temp).resolve(), parser.parse_args())
