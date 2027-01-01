"""Disposable capacity tests. Create only new image files, never format a device."""
from contextlib import contextmanager
import os
from pathlib import Path
import plistlib
import re
import stat
import subprocess
import tempfile
from uuid import UUID

DISK = "/usr/sbin/diskutil"
FORMATS = {"APFS": "apfs", "HFS+": "hfs"}
CATALOG_FORMATS = {**FORMATS, "HFSX": "hfs", "ExFAT": "exfat"}


def check(condition, message):
    # The limits and device checks must survive python -O.
    if not condition:
        raise RuntimeError(message)


def identity(path):
    info = path.lstat()
    check(stat.S_ISREG(info.st_mode) and info.st_nlink == 1, f"Not a private image: {path}")
    return info.st_dev, info.st_ino


def attached_device(data, point):
    entries = [e for e in data["system-entities"] if e.get("mount-point")]
    check(len(entries) == 1 and entries[0]["mount-point"] == str(point),
          f"Unexpected mount point for {point}")
    device = entries[0]["dev-entry"].removeprefix("/dev/")
    check(re.fullmatch(r"disk[0-9]+(?:s[0-9]+)+", device), "Expected a volume identifier")
    return device


class LabImage:
    """A small, single-volume image inside a fresh private fixture directory."""
    def __init__(self, path, mib, name, *, catalog=None):
        if catalog is None:
            self.kind = os.getenv("MOUNTLY_LAB_FILESYSTEM", "APFS")
            check(self.kind in FORMATS and mib in (48, 192), "Invalid lab image kind or capacity")
        else:
            check(catalog in CATALOG_FORMATS and mib == 256, "Invalid catalog control")
            self.kind = catalog
        check(re.fullmatch(r"[A-Za-z0-9]{1,27}", name), "Invalid volume name")
        root = path.parent
        check(root.is_absolute() and root.resolve(strict=True) == root and not root.is_mount()
              and root.stat().st_uid == os.getuid() and not root.stat().st_mode & 0o077,
              f"Expected a private fixture directory: {root}")
        check(path.suffix == ".dmg" and not os.path.lexists(path), f"Image path occupied: {path}")
        self.path, self.size, self.name = path, mib << 20, name
        self.options = "nobrowse,noexec,nodev,nosuid" if catalog else "nobrowse"
        self.uuid = None
        if self.kind in ("APFS", "ExFAT"):
            command = [DISK, "image", "create", "blank", "--volumeName", name,
                       "--size", str(self.size), "--fs", self.kind, path]
        else:
            # diskutil image create blank does not offer HFS+ on macOS 27.
            command = ["/usr/bin/hdiutil", "create", "-size", f"{mib}m",
                       "-volname", name, "-fs", self.kind, path]
        subprocess.run(command, check=True)
        self.file_id = identity(path)

    def verify(self, point, device):
        check(identity(self.path) == self.file_id, f"Lab image replaced: {self.path}")
        check(point.is_mount() and point.resolve(strict=True) == point
              and point.stat().st_dev != self.file_id[0], f"Missing test mount: {point}")
        info = plistlib.loads(subprocess.check_output([DISK, "info", "-plist", point]))
        uuid = UUID(info["VolumeUUID"])
        check(info["DeviceIdentifier"] == device and info["MountPoint"] == str(point)
              and info["VolumeName"] == self.name and info["FilesystemType"] == CATALOG_FORMATS[self.kind]
              and self.size // 2 < info["TotalSize"] <= self.size and uuid.int
              and self.uuid in (None, uuid), f"Unexpected test volume: {point}")
        self.uuid = uuid
        return point.stat().st_dev

    @contextmanager
    def attached(self, point, *, read_only=False):
        check(identity(self.path) == self.file_id and self.path.resolve() == self.path
              and point.parent == self.path.parent, "Image or fixture directory changed")
        point.mkdir(mode=0o700, exist_ok=True)
        check(not point.is_symlink() and not point.is_mount() and not any(point.iterdir()),
              f"Occupied mount point: {point}")
        flags = ["--readOnly"] if read_only else []
        data = subprocess.check_output([DISK, "image", "attach", "--plist", "--mountOptions",
                                        self.options, "--mountPoint", point,
                                        *flags, self.path])
        device = attached_device(plistlib.loads(data), point)
        number = self.verify(point, device)
        print("LAB", self.kind, self.size >> 20, "MiB", self.name, flush=True)
        try:
            yield point
        finally:
            # Never force ejection or act on an unrelated volume after a failed check.
            check(self.verify(point, device) == number, f"Device changed at {point}")
            subprocess.run([DISK, "eject", point], check=True)
            check(not point.is_mount(), f"Still mounted: {point}")


def capacity():
    root = Path(tempfile.mkdtemp(prefix="mountly-capacity-")).resolve()
    image = LabImage(root / "Test.dmg", 48, "MountlySpaceTest")
    point = root / "volume"
    with image.attached(point):
        env = dict(os.environ, MOUNTLY_TINY_VOLUME=str(point))
        result = subprocess.run(["swift", "test", "--filter", "tinyVolume"], env=env)
    if point.exists():
        point.rmdir()
    check(identity(image.path) == image.file_id, "Lab image changed before cleanup")
    image.path.unlink()
    root.rmdir()
    result.check_returncode()


if __name__ == "__main__":
    from test_resources import watching
    with watching():
        capacity()
