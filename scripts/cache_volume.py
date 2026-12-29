"""Switch two disposable APFS volumes under a running block cache."""

import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import time
import uuid

from copy_volume import mounted


def test(base):
    images = [base / f"disk-{i}.dmg" for i in range(2)]
    label = "Cache-" + uuid.uuid4().hex[:8]
    for image in images:
        subprocess.run(["diskutil", "image", "create", "blank", "--fs", "APFS",
                        "--size", str(128 << 20), "--volumeName", label, image],
                       check=True, timeout=90)
    point = base / "mounted"
    child = None

    def phase(name):
        end = time.monotonic() + 90
        while not (base / (name + ".ready")).is_file():
            assert child.poll() is None, (name, child.returncode)
            assert time.monotonic() < end, name
            time.sleep(0.02)

    def resume(name):
        (base / (name + ".resume")).touch(exist_ok=False)

    def empty_point():
        if point.exists():
            assert not point.is_mount()
            point.rmdir()

    try:
        with mounted(images[0], point):
            first = point.stat().st_dev
            child = subprocess.Popen(
                ["swift", "test", "--skip-build", "--filter", "cacheVolumeReconnection"],
                env=dict(os.environ, MOUNTLY_CACHE_LAB=str(base)))
            phase("offline")
            original, = point.glob("Mountly Cache *.noindex")
            saved = base / original.name
            shutil.copytree(original, saved)
            assert {p.name for p in saved.iterdir()} == {"1" * 64, "keep"}
        resume("offline")
        phase("other")
        empty_point()
        with mounted(images[1], point):
            shutil.copytree(saved, original)
            resume("other")
            phase("original")
            assert {p.name for p in original.iterdir()} == {"1" * 64, "keep"}
            for item in saved.iterdir():
                assert item.read_bytes() == (original / item.name).read_bytes()
        empty_point()
        with mounted(images[1], base / "occupy"):
            with mounted(images[0], point):
                current = point.stat().st_dev
                assert current != first, "Expected a new device number after remount"
                resume("original")
                assert child.wait(timeout=60) == 0
                assert list(original.iterdir()) == [original / "keep"]
                assert (original / "keep").read_bytes() == b"unchanged"
        print("PASS live cache ejection, same name, different volume, remount, free space and purge")
    finally:
        if child and child.poll() is None:
            for name in ["offline", "other", "original"]:
                (base / (name + ".resume")).touch()
            child.wait(timeout=110)


if __name__ == "__main__":
    subprocess.run(["swift", "build", "--build-tests"], check=True, timeout=900)
    root = Path(tempfile.mkdtemp(prefix="mountly-cache-"))
    try:
        test(root)
    finally:
        if not any((root / name).is_mount() for name in ("mounted", "occupy")):
            shutil.rmtree(root)
