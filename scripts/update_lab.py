"""Verify the updater on two disposable bundles. Never launch a downloaded app."""
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile


def run(*args, **kwargs):
    subprocess.run(args, check=True, **kwargs)


def main():
    base = Path(__file__).resolve().parents[1] / "dist" / ".build.noindex" / "Mountly.app"
    if not base.is_dir():
        raise SystemExit("Build the release package first.")
    run("/usr/bin/codesign", "--verify", "--deep", "--strict", base)
    work = Path(tempfile.mkdtemp(prefix="mountly-update-lab-", suffix=".noindex"))
    try:
        app = work / "Mountly.app"
        folder = work / "New"
        new = folder / "Mountly.app"
        folder.mkdir()
        run("/usr/bin/ditto", base, app)
        run("/usr/bin/ditto", base, new)
        source_info = base / "Contents/Info.plist"
        filename = new / "Contents/Info.plist"
        header = plistlib.loads(filename.read_bytes())
        major, minor, _ = map(int, header["CFBundleShortVersionString"].split("."))
        version = f"{major}.{minor + 1}.0"
        header["CFBundleShortVersionString"] = version
        header["CFBundleVersion"] = str(int(header["CFBundleVersion"]) + 1)
        header.pop("MountlyChannel", None)
        filename.write_bytes(plistlib.dumps(header))
        run("/usr/bin/codesign", "--force", "--sign", "-", new)
        run("/usr/sbin/diskutil", "image", "create", "from", "--volumeName", "Mountly Lab",
            "--format", "UDZO", folder, work / "New.dmg")
        run("swift", "test", "--filter", "installationWithRollback",
            env=dict(os.environ, MOUNTLY_UPDATE_LAB=str(work), MOUNTLY_UPDATE_VERSION=version))
        assert filename.read_bytes() == (app / "Contents/Info.plist").read_bytes()
        assert filename.read_bytes() != source_info.read_bytes()
        assert not list(work.glob(".mountly-*"))
        run("/usr/bin/codesign", "--verify", "--deep", "--strict", app)
        run("/usr/bin/codesign", "--verify", "--deep", "--strict", base)
        print("PASS verified replacement, untouched source and no leftover application backups")
    finally:
        if all(not os.path.ismount(path) for path in work.glob(".mountly-*/Read")):
            shutil.rmtree(work)
        else:
            print("Preserved mounted test workspace:", work)


if __name__ == "__main__":
    main()
