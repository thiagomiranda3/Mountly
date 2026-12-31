"""Hold a submitted batch write while the mounted filesystem reads a sibling."""
from contextlib import contextmanager
from pathlib import Path
import tempfile
import time


class ForegroundRead:
    def __init__(self, base):
        self.folder = Path(base)
        self.reads = 0
        self.held = False
        self.finished = False

    def hold(self):
        if self.held:
            raise RuntimeError("Batch request repeated")
        self.held = True
        (self.folder / "pending").touch(exist_ok=False)
        deadline = time.monotonic() + 12
        while not (self.folder / "release").exists():
            if time.monotonic() >= deadline:
                break
            time.sleep(0.005)
        self.finished = (self.folder / "release").exists() and self.reads > 0

    def observe_read(self):
        if self.held and not self.finished:
            self.reads += 1


@contextmanager
def foreground_read():
    with tempfile.TemporaryDirectory(prefix="mountly-batch-read-") as path:
        request = ForegroundRead(path)
        yield request
        if not request.finished:
            raise RuntimeError("Mounted read did not finish before releasing write")
        print("PASS mounted sibling read before pending write response", request.reads)
