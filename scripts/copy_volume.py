"""Resume on the original APFS volume even if its device number changed."""

from contextlib import contextmanager
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import uuid


@contextmanager
def mounted(image, point):
    point.mkdir()
    subprocess.run(["diskutil", "image", "attach", "--mountOptions", "nobrowse",
                    "--mountPoint", point, image], check=True, timeout=60)
    try:
        assert point.is_mount() and point.stat().st_dev != point.parent.stat().st_dev
        yield point
    finally:
        if point.is_mount():
            subprocess.run(["diskutil", "eject", point], check=True, timeout=60)
        assert not point.is_mount()


def test(base):
    identity = str(uuid.uuid4())
    images = [base / f"test-{i}.dmg" for i in (0, 1)]
    for i, image in enumerate(images):
        subprocess.run(["diskutil", "image", "create", "blank", "--fs", "APFS",
                        "--size", str(128 << 20), "--volumeName", f"MountlyResume{i}",
                        image], check=True, timeout=90)

    def run(volume, phase):
        env = dict(os.environ, MOUNTLY_COPY_VOLUME=str(volume), MOUNTLY_COPY_VOLUME_ID=identity,
                   MOUNTLY_COPY_VOLUME_PHASE=phase)
        subprocess.run(["swift", "test", "--skip-build", "--filter", "checkpointRemountedVolume"],
                       check=True, env=env, timeout=120)

    with mounted(images[0], base / "first") as original:
        run(original, "create")
        partial, = original.glob(".Mountly-*.partial")
        previous = original.stat().st_dev
        saved = base / "retained"
        shutil.copytree(partial, saved)
        expected = b"S" * (128 << 10) + b"X" * 2048
        assert (saved / "content").read_bytes() == expected
        receipt = (saved / "progress.plist").read_bytes()
    with mounted(images[1], base / "other") as other:
        different = other / partial.name
        shutil.copytree(saved, different)
        run(other, "reject")
        assert (different / "content").read_bytes() == expected
        assert (different / "progress.plist").read_bytes() == receipt
        with mounted(images[0], base / "again") as same:
            current = same.stat().st_dev
            print("Device numbers before and after", previous, current, flush=True)
            assert current != previous, "The lab needs a different device number"
            assert (same / partial.name / "content").read_bytes() == expected
            run(same, "resume")
            assert not (same / partial.name).exists()
            assert (same / "saved.bin").read_bytes() == b"S" * (128 << 10) + b"T" * 4096
    print("PASS APFS resume after device reassignment, untouched second volume", flush=True)


if __name__ == "__main__":
    subprocess.run(["swift", "build", "--build-tests"], check=True, timeout=900)
    root = Path(tempfile.mkdtemp(prefix="mountly-remount-"))
    try:
        test(root)
    finally:
        # Never recursively clean up a path if a volume did not detach.
        if not any((root / label).is_mount() for label in ("first", "other", "again")):
            shutil.rmtree(root)
