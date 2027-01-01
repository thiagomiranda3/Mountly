#!/usr/bin/env python3
"""Report macOS task ledgers while a test is running. Never control the Mac."""

from collections import deque
from contextlib import contextmanager
from datetime import datetime, timezone
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
import threading

ACTIVE = "MOUNTLY_TEST_WATCH_ACTIVE"
INTERVAL = 30
# These are early notices, not a macOS limit or a quota. The incident
# that motivated this check reached 17,068 with low VM pressure.
ADVISORY = 8_000
HIGH = 12_000


def parse_zprint(output):
    """Read the 'cur inuse' field, not element size or capacity."""
    counts = {}
    for line in output.splitlines():
        fields = line.split()
        if not fields or fields[0] not in ("Per-task.ledger", "proc_task"):
            continue
        if fields[0] in counts or len(fields) < 7 or not fields[6].isdigit():
            raise ValueError("ambiguous zprint counters")
        counts[fields[0]] = int(fields[6])
    if counts.get("Per-task.ledger", 0) <= 0:
        raise ValueError("missing Per-task.ledger")
    return counts["Per-task.ledger"], counts.get("proc_task")


def measure():
    result = subprocess.run(
        ["/usr/bin/zprint"], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
        stdin=subprocess.DEVNULL, check=True, text=True, encoding="utf-8",
        errors="replace", timeout=5, env={"LC_ALL": "C", "PATH": "/usr/bin:/bin"},
    )
    return parse_zprint(result.stdout)


class Trend:
    def __init__(self):
        self.initial = None
        self.peak = 0
        self.recent = deque(maxlen=4)

    def observe(self, value, tasks):
        if self.initial is None:
            self.initial = value
        self.peak = max(value, self.peak)
        self.recent.append(value)
        growth = value - self.initial
        sustained = len(self.recent) == 4 and all(
            later > earlier for earlier, later in zip(self.recent, list(self.recent)[1:])
        )
        level = "ok"
        if value >= HIGH:
            level = "high"
        elif value >= ADVISORY or growth >= 1024 or (growth >= 512 and sustained):
            level = "watch"
        tasks = "unknown" if tasks is None else tasks
        return (
            f"Per-task.ledger={value} proc_task={tasks} delta={growth:+d} "
            f"peak={self.peak} level={level}"
        )


def sample(trend, stage, read=measure):
    stamp = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    try:
        detail = trend.observe(*read())
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        # Keep diagnostics separate from the test's result. No substitute
        # zero, process arguments, server addresses or private file names.
        trend.recent.clear()
        detail = f"Per-task.ledger=unknown level=unknown error={type(error).__name__}"
        if isinstance(error, OSError):
            detail += f" errno={error.errno}"
    print(f"[mountly-tests] {stamp} {stage} {detail}", file=sys.stderr, flush=True)
    if "level=watch" in detail or "level=high" in detail:
        print("[mountly-tests] ALERT Notify the operator now. Save open work. "
              "A restart may be needed if this persists or allocations fail.",
              file=sys.stderr, flush=True)
    elif "level=unknown" in detail:
        print("[mountly-tests] WARNING Cannot measure the kernel counters. "
              "Check the Mac before continuing a long run.", file=sys.stderr, flush=True)


@contextmanager
def fixture_scratch(parent=None):
    """Keep mounted Python fixtures away from the Mac's shared compiler directory."""
    previous = tempfile.tempdir
    if parent is None:
        if sys.platform != "darwin":
            yield
            return
        system = Path(tempfile.gettempdir()).resolve()
        if not system.match("/private/var/folders/*/*/T"):
            yield
            return
        parent = "/private/tmp"
    # Only redirect Python's temporary files. Changing TMPDIR in a child
    # would also relocate SwiftPM's package and build locks.
    directory = tempfile.mkdtemp(prefix="mly-", dir=parent)
    info = os.lstat(directory)
    tempfile.tempdir = directory
    try:
        yield
    finally:
        tempfile.tempdir = previous
        try:
            if os.path.samestat(info, os.lstat(directory)):
                # Keep all leftovers for inspection. A fixture may still be mounted.
                os.rmdir(directory)
            else:
                print("[mountly-tests] Preserved relocated scratch directory", file=sys.stderr, flush=True)
        except OSError:
            print(f"[mountly-tests] Preserved scratch directory {directory}", file=sys.stderr, flush=True)


@contextmanager
def fixture_workspace(*, preserve_on_error=False):
    """Only clean up the original workspace after its mounts have left."""
    folder = Path(tempfile.mkdtemp())
    original = folder.lstat()
    completed = False
    try:
        yield str(folder)
        completed = True
    finally:
        if preserve_on_error and not completed:
            # A manual Finder action could have delivered unrelated user data.
            print(f"[mountly-tests] Preserved unfinished Finder test at {folder}",
                  file=sys.stderr, flush=True)
        else:
            if sys.platform == "darwin":
                volumes = subprocess.check_output(["/sbin/mount"])
                if not volumes.strip():
                    raise RuntimeError(f"Preserved fixture without a mount table at {folder}")
                # The file system and diskutil can use different /private spellings.
                if any(os.fsencode(p) + b"/" in volumes or os.fsencode(p) + b" (" in volumes
                       for p in {folder, folder.resolve()}):
                    raise RuntimeError(f"Preserved fixture with an active volume at {folder}")
            if not os.path.samestat(original, folder.lstat()):
                raise RuntimeError(f"Preserved relocated fixture at {folder}")
            shutil.rmtree(folder)


@contextmanager
def watching(interval=INTERVAL, read=measure):
    """Sample once per tree, also giving each Python fixture its own scratch path."""
    with fixture_scratch():
        if os.environ.get(ACTIVE):
            yield
        else:
            with sampler(interval, read):
                yield


@contextmanager
def sampler(interval, read):
    trend = Trend()
    finished = threading.Event()

    def monitor():
        while not finished.wait(interval):
            sample(trend, "during", read)

    sample(trend, "start", read)
    worker = threading.Thread(target=monitor, name="mountly-test-resources")
    worker.start()
    os.environ[ACTIVE] = "1"
    try:
        yield
    finally:
        finished.set()
        worker.join()
        os.environ.pop(ACTIVE, None)
        sample(trend, "end", read)


def run(command):
    with watching():
        child = subprocess.Popen(command)
        # Forward targeted signals, keeping teardown with the fixture owner.
        def forward(number, _frame):
            if child.poll() is None:
                child.send_signal(number)
        previous = {n: signal.signal(n, forward) for n in (signal.SIGHUP, signal.SIGTERM, signal.SIGINT)}
        try:
            result = child.wait()
        finally:
            for number, handler in previous.items():
                signal.signal(number, handler)
    return result if result >= 0 else 128 - result


if __name__ == "__main__":
    if len(sys.argv) == 1:
        sample(Trend(), "snapshot")
    elif sys.argv[1] == "--" and len(sys.argv) > 2:
        raise SystemExit(run(sys.argv[2:]))
    else:
        raise SystemExit("Usage: test_resources.py [-- COMMAND [ARG ...]]")
