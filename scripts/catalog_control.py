"""Compare the native directory readers without Mountly, storage or network."""
import argparse
import os
from pathlib import Path
import subprocess
import tempfile
import time

from lab_image import CATALOG_FORMATS, LabImage, check, identity


def trial(reader, kind, count, rounds):
    base = Path(tempfile.mkdtemp(prefix="mountly-control-")).resolve()
    point = base / "volume"
    image = LabImage(base / "control.dmg", 256, "DIRPROBE", catalog=kind)
    print("CONTROL", kind, count, base, flush=True)
    folder = point / "Catalog"
    with image.attached(point):
        folder.mkdir(mode=0o700)
        start = time.monotonic()
        fd = os.open(folder, os.O_DIRECTORY | os.O_RDONLY | os.O_NOFOLLOW)
        try:
            check(os.fstat(fd).st_dev == point.stat().st_dev, "Unexpected directory device")
            for index in range(count):
                os.close(os.open(f"file-{index:06d}.txt", os.O_CREAT | os.O_EXCL | os.O_WRONLY,
                                 0o600, dir_fd=fd))
                if index and index % 20000 == 0:
                    print("CREATED", kind, index, flush=True)
        finally:
            os.close(fd)
        print("PREPARED", kind, count, time.monotonic() - start, flush=True)
    with image.attached(point, read_only=True):
        check(os.statvfs(point).f_flag & os.ST_RDONLY, "Not mounted read-only")
        check(not folder.is_symlink() and folder.stat().st_dev == point.stat().st_dev,
              "Unexpected directory on remount")
        result = subprocess.run([reader, folder, str(count), str(rounds)], timeout=600)
    # No recursive cleanup. Any failed check above leaves the image
    # for inspection instead of traversing a mount of unknown identity.
    if point.exists():
        point.rmdir()
    check(identity(image.path) == image.file_id, "Image changed")
    image.path.unlink()
    base.rmdir()
    print("FINISHED", kind, result.returncode, flush=True)
    return result.returncode == 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--format", choices=tuple(CATALOG_FORMATS), action="append")
    parser.add_argument("--count", type=int, default=100000)
    parser.add_argument("--rounds", type=int, default=80)
    args = parser.parse_args()
    if not 1024 <= args.count <= 100000 or not 1 <= args.rounds <= 100:
        parser.error("Use 1024 to 100000 items and 1 to 100 rounds.")
    good = True
    with tempfile.TemporaryDirectory(prefix="mountly-control-reader-") as tmp:
        reader = Path(tmp) / "reader"
        source = Path(__file__).with_suffix(".swift")
        subprocess.run(["/usr/bin/xcrun", "swiftc", "-swift-version", "6", "-parse-as-library",
                        "-O", source, "-o", reader], check=True)
        for kind in args.format or ("HFSX",):
            if not trial(reader, kind, args.count, args.rounds):
                good = False
    return 0 if good else 1


if __name__ == "__main__":
    raise SystemExit(main())
