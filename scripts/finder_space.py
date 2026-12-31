"""Exercise the macOS WebDAV client when the journal volume is almost full."""
import argparse
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import threading

from dav_write_lab import running
from lab_image import LabImage, check
from wsgidav.wsgidav_app import WsgiDAVApp


def fill_journal(root, disk):
    device = disk.stat().st_dev
    check(disk.is_mount() and device != root.stat().st_dev, "Missing journal test volume")
    space = shutil.disk_usage(disk)
    blocks = (space.free >> 20) - 66
    check(120 << 20 < space.total <= 192 << 20 and 0 < blocks <= 128,
          "Unexpected test image capacity")
    with (disk / "ballast").open("xb") as f:
        check(os.fstat(f.fileno()).st_dev == device, "Journal volume changed")
        block = b"M" * (1 << 20)
        for _ in range(blocks):
            f.write(block)
        f.flush()
        os.fsync(f.fileno())


def run(root, mib):
    remote = root / "server"
    remote.mkdir()
    original = b"Q" * (128 << 10)
    proof = remote / "Original.bin"
    proof.write_bytes(original)
    app = WsgiDAVApp({
        "provider_mapping": {"/": str(remote)},
        "simple_dc": {"user_mapping": {"*": True}},
        "http_authenticator": {"domain_controller": None},
        "verbose": 0,
    })
    writes = []
    lock = threading.Lock()

    def service(environ, respond):
        method = environ["REQUEST_METHOD"]
        if method in ("PUT", "MOVE", "DELETE", "COPY", "MKCOL"):
            with lock:
                writes.append((method, environ["PATH_INFO"]))
        return app(environ, respond)

    image = LabImage(root / "state.dmg", 192, "MountlyJournal")
    with image.attached(root / "disk") as disk, running(service) as port:
        fill_journal(root, disk)
        remaining = shutil.disk_usage(disk).free
        check(65 << 20 < remaining < 69 << 20, f"Unexpected free space: {remaining}")
        check(shutil.disk_usage(root).free > (mib + 1024) << 20, "Not enough room for the native Mac copy")
        env = dict(os.environ, MOUNTLY_JOURNAL_PRESSURE=str(port), MOUNTLY_JOURNAL_ROOT=str(root),
                   MOUNTLY_JOURNAL_MIB=str(mib))
        result = subprocess.run(["swift", "test", "-j", "4", "--filter", "finderJournalSpace"],
                                env=env, timeout=300)
        after = shutil.disk_usage(disk).free
        print("Finder pressure", remaining, after, "remote mutations", writes, flush=True)
        check(proof.read_bytes() == original and after >= 64 << 20, "Original or safety margin changed")
        check(not writes, "The server received a mutation after refusing this edit")
        result.check_returncode()
        print(f"PASS mounted edit out of space, original intact, no remote mutation ({mib} MiB)")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--mib", type=int, default=8, choices=(8, 96, 512))
    args = parser.parse_args()
    root = Path(tempfile.mkdtemp(prefix="mountly-writer-")).resolve()
    try:
        run(root, args.mib)
    finally:
        mounts = root / "volumes"
        if (root / "disk").is_mount() or (mounts.is_dir() and any(p.is_mount() for p in mounts.iterdir())):
            raise RuntimeError(f"Test disk still mounted in {root}")
        shutil.rmtree(root)
