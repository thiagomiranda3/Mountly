"""Test OS lease ownership from a second process, using temporary local files."""
import fcntl
import os
from pathlib import Path
import subprocess
import tempfile
import time


def trial(folder):
    child = subprocess.Popen(["swift", "test", "--skip-build", "--filter", "independentClaimObserver"],
                             env=dict(os.environ, MOUNTLY_CLAIM_FOLDER=str(folder)))

    def wait(name):
        deadline = time.monotonic() + 30
        while not (folder / name).is_file():
            if child.poll() is not None or time.monotonic() >= deadline:
                raise RuntimeError("Missing lease checkpoint " + name)
            time.sleep(.025)

    def release(name):
        (folder / (name + ".go")).touch(exist_ok=False)

    def expect_busy(handle):
        try:
            fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return
        raise AssertionError("Overlapping owners")

    try:
        wait("writing")
        with (folder / "writer.lock").open("rb+") as owner:
            expect_busy(owner)
            release("writing")
            wait("between")
            fcntl.flock(owner, fcntl.LOCK_EX | fcntl.LOCK_NB)
            release("between")
            wait("blocked")
            fcntl.flock(owner, fcntl.LOCK_UN)
            release("blocked")
            wait("reviewing")
            expect_busy(owner)
            release("reviewing")
            wait("released")
            fcntl.flock(owner, fcntl.LOCK_EX | fcntl.LOCK_NB)
            release("released")
        for start, key, pattern in (("editing", "edit", "*/session.lock"),
                                    ("uploading", "upload", "upload.data")):
            wait(start)
            target, = folder.glob(pattern)
            with target.open("rb+") as owner:
                expect_busy(owner)
                release(start)
                wait(key + "Released")
                fcntl.flock(owner, fcntl.LOCK_EX | fcntl.LOCK_NB)
                release(key + "Released")
                wait(key + "Blocked")
                fcntl.flock(owner, fcntl.LOCK_UN)
                release(key + "Blocked")
        if child.wait(timeout=30):
            raise AssertionError("Claim test failed")
    finally:
        if child.poll() is None:
            child.terminate()
            child.wait()


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="mountly-leases-") as work:
        trial(Path(work))
