"""Finder copies, attempted moves and error paths on disposable local images.

Prints disposable source, target and stop file. Finder interaction is external.
All data is synthetic. The low-space case uses a small, private mounted image.
"""
import argparse
import errno
from contextlib import contextmanager
from pathlib import Path
import os
import shutil
import stat
import subprocess
import tempfile
import threading
import time

from large_copy import BLOCK, FixtureServer, Origin, verify

DRAGS = ("copy", "option", "move", "delete")
SENTINEL = b"Mountly: keep the prior file intact.\n"


class ChangingObject(Origin):
    def reject_mutation(self):
        with self.server.lock:
            self.server.mutations.append(self.command)
        self.send_error(405)

    do_PUT = do_POST = do_DELETE = do_MOVE = do_PATCH = reject_mutation

    def do_GET(self):
        with self.server.lock:
            if self.server.change and self.server.sent >= 16 * BLOCK:
                # An independent client replaced the key with an equally long
                # object. The old If-Match must now receive HTTP 412.
                self.server.fault = "changed"
        super().do_GET()


@contextmanager
def target_folder(root, case):
    folder = root / "Cold"
    folder.mkdir(mode=0o700)
    if case == "exists":
        (folder / "sample.bin").write_bytes(SENTINEL)
    if case != "full":
        yield folder
        return
    image = root / "space.dmg"
    subprocess.run(["hdiutil", "create", "-size", "48m", "-volname", "Cold", "-fs", "HFS+", image],
                   check=True)
    subprocess.run(["diskutil", "image", "attach", "--mountOptions", "nobrowse",
                    "--mountPoint", folder, image], check=True)
    if not folder.is_mount():
        raise RuntimeError("Missing disposable volume")
    try:
        free = shutil.disk_usage(folder).free
        if free >= 48 * BLOCK:
            raise RuntimeError("Unexpected capacity of test image")
        print("LOW SPACE bytes available", free, flush=True)
        yield folder
    finally:
        if folder.is_mount():
            subprocess.run(["diskutil", "eject", folder], check=True)
        if folder.is_mount():
            raise RuntimeError("Target volume remains mounted")


def entries(folder):
    rows = []
    for file in folder.iterdir():
        if file.name in (".DS_Store", ".Trashes", ".fseventsd", ".Spotlight-V100",
                          ".TemporaryItems", ".DocumentRevisions-V100"):
            continue
        info = file.lstat()
        if not stat.S_ISREG(info.st_mode):
            raise RuntimeError("Unexpected destination entry")
        rows.append((file.name, info.st_size, info.st_blocks * 512))
    return sorted(rows)


def check_result(folder, server, case):
    rows = entries(folder)
    requests = server.calls
    requested = server.requested
    print("RESULT", case, "files", rows, "GET", requests, "bytes requested", requested,
          "changed replies", server.probes, flush=True)
    if server.mutations:
        raise RuntimeError(f"Unexpected mutation requests {server.mutations}")
    if case in DRAGS:
        if case == "delete":
            if rows:
                raise RuntimeError("Unexpected output while deleting")
            print("PASS read-only source intact, no destination", case)
            return
        if len(rows) != 1 or rows[0][0] != "sample.bin":
            raise RuntimeError("Expected one exact name in the destination")
        verify(folder / "sample.bin", server.length)
        print("PASS source intact, destination independently verified", case)
    elif case == "exists":
        if (folder / "sample.bin").read_bytes() != SENTINEL:
            raise RuntimeError("Previous file changed")
        choices = [file for file, _, _ in rows if file != "sample.bin"]
        if len(choices) != 1:
            raise RuntimeError("Choose Keep Both in Finder")
        verify(folder / choices[0], server.length)
        print("PASS previous file unchanged and new bytes verified")
    elif case == "full":
        if rows:
            raise RuntimeError("Unexpected output on the undersized volume")
        print("PASS no file published on undersized image")
    else:
        if not (0 < requested < server.length):
            raise RuntimeError("Expected an interrupted copy")
        if (case == "changed") != (server.probes > 0):
            raise RuntimeError("Expected a version change only during the stale test")
        if any(name == "sample.bin" and size == server.length for name, size, _ in rows):
            raise RuntimeError("A full-length name remained after interruption; investigate")
        print("PASS no complete file after", case)


def probe_stale(root, source):
    """Read through the actual mounted filesystem without driving the Finder."""
    if source.parent != root or not source.name.startswith("Large-") or not source.is_mount():
        raise RuntimeError("Expected disposable image mount")
    received = 0
    try:
        with (source / "sample.bin").open("rb", buffering=0) as file:
            while True:
                piece = file.read(BLOCK)
                if not piece:
                    raise RuntimeError("Stale source reached EOF")
                received += len(piece)
    except OSError as error:
        if error.errno not in (errno.EIO, errno.ESTALE, errno.ENXIO) or not (0 < received < 128 * BLOCK):
            raise
        print("PASS mounted read refused a changed object after", received, "bytes", flush=True)


def readonly_sample(root, source, length):
    if (source.parent != root or not source.name.startswith("Large-") or
            source.is_symlink() or not source.is_mount() or
            not (os.statvfs(source).f_flag & os.ST_RDONLY)):
        raise RuntimeError("Expected the disposable read-only image")
    item = source / "sample.bin"
    info = item.lstat()
    if not stat.S_ISREG(info.st_mode) or info.st_size != length:
        raise RuntimeError("Unexpected or missing original on the test image")
    return item


def probe_drag(root, source, folder, case, length):
    # Exercise the filesystem independently from the manual gestures.
    # Only attempt unlink on our own read-only, generated test volume.
    item = readonly_sample(root, source, length)
    if case != "delete":
        with item.open("rb") as reader, (folder / item.name).open("xb") as writer:
            shutil.copyfileobj(reader, writer, length=BLOCK)
    if case in ("move", "delete"):
        try:
            readonly_sample(root, source, length).unlink()
        except OSError as error:
            if error.errno not in (errno.EROFS, errno.EPERM, errno.EACCES):
                raise
            print("PASS rejected source removal", errno.errorcode[error.errno], flush=True)
        else:
            raise RuntimeError("Unexpected source removal")


def run(root, case, skip, probe):
    with target_folder(root, case) as folder, FixtureServer(("127.0.0.1", 0), ChangingObject) as server:
        server.lock = threading.Lock()
        server.change = case == "changed"
        server.fault = None
        server.probes = 0
        server.calls = server.sent = server.requested = server.lists = 0
        server.catalog = server.cut_listing = server.interrupt = False
        server.started = time.monotonic()
        server.trace = []
        server.mutations = []
        server.length = (512 if case == "cancel" else 128) * BLOCK
        if case in DRAGS:
            server.length = 24 * BLOCK + 17
        server.delay = {"cancel": .5, "exists": .025, "changed": .12, "full": .1}.get(case, .01)
        worker = threading.Thread(target=server.serve_forever, daemon=True)
        worker.start()
        try:
            env = dict(os.environ, MOUNTLY_LARGE_FAILURE=case, MOUNTLY_LARGE_MODE="negative", MOUNTLY_LARGE_AHEAD="0",
                       MOUNTLY_LARGE_ROOT=str(root), MOUNTLY_LARGE_CATALOG="0",
                       MOUNTLY_LARGE_LENGTH=str(server.length), MOUNTLY_LARGE_PORT=str(server.server_port))
            cmd = ["swift", "test", "--filter", "largeCopyTrial"]
            if skip:
                cmd.append("--skip-build")
            process = subprocess.Popen(cmd, env=env)
            ready, finish, last = root / "source", root / "finish", None
            try:
                while process.poll() is None:
                    if ready.exists():
                        if last is None:
                            print("SOURCE", ready.read_text(), "TARGET", folder, "STOP", finish, flush=True)
                            source = Path(ready.read_text())
                            if probe:
                                if case == "changed":
                                    probe_stale(root, source)
                                else:
                                    probe_drag(root, source, folder, case, server.length)
                                finish.touch(exist_ok=False)
                        sample = (server.calls, server.probes, server.sent, entries(folder))
                        if sample != last:
                            print("STEP", round(time.monotonic() - server.started, 2), sample, flush=True)
                            last = sample
                    if time.monotonic() - server.started > 750:
                        raise RuntimeError("No interactive result")
                    time.sleep(.5)
                if process.returncode or not finish.is_file():
                    raise RuntimeError("Image fixture failed or timed out")
            finally:
                if process.poll() is None:
                    finish.touch(exist_ok=True)
                    process.wait(timeout=60)
        finally:
            server.shutdown()
            worker.join()
        if any(p.is_mount() for p in root.glob("Large-*")):
            raise RuntimeError("Source volume remains mounted")
        check_result(folder, server, case)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("case", choices=("cancel", "changed", "exists", "full", *DRAGS))
    parser.add_argument("--skip-build", action="store_true")
    parser.add_argument("--probe", action="store_true",
                        help="use filesystem calls instead of interacting with Finder")
    args = parser.parse_args()
    if args.probe and args.case not in ("changed", "move", "delete", "copy"):
        parser.error("--probe requires changed, move, delete or copy")
    root = Path(tempfile.mkdtemp(prefix="mountly-finder-", dir="/private/tmp"))
    print("FIXTURE", root, args.case, flush=True)
    try:
        run(root, args.case, args.skip_build, args.probe)
        # Remove only expected lab outputs. Keep interrupted remnants for
        # inspection, and never recursively remove a mounted directory.
        allowed = {"Cold", "space.dmg", "source", "finish", ".DS_Store"}
        unexpected = [p for p in root.iterdir() if p.name not in allowed or p.is_mount() or p.is_symlink()]
        items = entries(root / "Cold")
        if unexpected or (args.case not in (*DRAGS, "exists") and items):
            print("Preserving trial for inspection", root)
        else:
            shutil.rmtree(root)
    except BaseException:
        print("Preserving trial for inspection", root)
        raise


if __name__ == "__main__":
    main()
