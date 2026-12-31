"""Test a real macOS reboot separately from an in-process rehearsal (M41)."""

import argparse
from collections import Counter
import hashlib
import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import tempfile
import uuid

from folder_lab import batch_service


BUILD = Path(__file__).resolve().parents[1] / ".build"
FIELD = BUILD / "folder-restart.noindex"


class SameBoot(RuntimeError):
    pass


def require(ok, reason):
    if not ok:
        raise RuntimeError(reason)


def boot():
    # Do not record the machine ID or display the boot UUID.
    value = subprocess.check_output(["/usr/sbin/sysctl", "-n", "kern.bootsessionuuid"], text=True)
    return hashlib.sha256(uuid.UUID(value.strip()).bytes).hexdigest()


def regular(path, limit):
    info = path.lstat()
    require(stat.S_ISREG(info.st_mode) and info.st_uid == os.geteuid() and info.st_nlink == 1
            and info.st_size <= limit, f"Unexpected lab file {path.name}")


def directory(path):
    info = path.lstat()
    require(stat.S_ISDIR(info.st_mode) and info.st_uid == os.geteuid(),
            f"Unexpected lab directory {path.name}")


def checked_contents(tree, count):
    directory(tree)
    require(len(list(tree.iterdir())) == count, "Unexpected file count")
    for i in range(count):
        name = f"{i:08d}"
        item = tree / name
        regular(item, 8)
        require(item.read_bytes() == name.encode(), f"Unexpected bytes in {name}")


def partial(base):
    directory(base)
    stage, = base.iterdir()
    directory(stage)
    require(stage.suffix == ".batch", "Expected an incomplete batch")
    checked_contents(stage / "contents", 8000)
    log = stage / "progress"
    regular(log, 4 << 20)
    return log


def prepare(lab, skip_build):
    lab.mkdir(mode=0o700)
    base = lab / "output"
    base.mkdir(mode=0o700)
    profile = uuid.uuid4()
    with batch_service(base, profile, skip_build=skip_build) as (server, _, run):
        run("stop")
        require(server.reads == Counter(f"{i:08d}" for i in range(8000)), "Unexpected first GETs")
        require(set(server.methods) == {"PROPFIND", "GET"}, "Unexpected HTTP methods")
        port = server.server_port

    # Only damage the synthetic receipt in the newly-created private lab.
    # No existing user-supplied path is accepted.
    receipt = partial(base)
    with os.fdopen(os.open(receipt, os.O_RDWR | os.O_NOFOLLOW), "r+b") as file:
        length = file.seek(0, 2)
        require(length > 7, "Missing receipt")
        file.truncate(length - 7)
        os.fsync(file.fileno())
    data = dict(boot=boot(), profile=str(profile), port=port,
                receipt=hashlib.sha256(receipt.read_bytes()).hexdigest())
    with (lab / "trial.json").open("x", encoding="utf-8") as f:
        json.dump(data, f)
        f.flush()
        os.fsync(f.fileno())
    print("PREPARED 8000 verified files, one torn receipt, service stopped", flush=True)


def resume(lab, skip_build, *, rehearsal=False):
    directory(lab)
    manifest = lab / "trial.json"
    regular(manifest, 1024)
    data = json.loads(manifest.read_text(encoding="utf-8"))
    profile = uuid.UUID(data["profile"])
    port = data["port"]
    require(type(port) is int and 1024 <= port < 65536, "Unexpected port")
    recorded = data["boot"]
    require(isinstance(recorded, str) and len(recorded) == 64
            and set(recorded) <= set("0123456789abcdef"), "Invalid trial record")
    if not rehearsal and boot() == recorded:
        raise SameBoot("Same macOS boot. Trial remains staged for the next normal restart.")

    base = lab / "output"
    receipt = partial(base)
    previous = hashlib.sha256(receipt.read_bytes()).hexdigest()
    require(previous == data["receipt"], "The partial receipt changed")
    with batch_service(base, profile, port, skip_build) as (server, _, run):
        # A new peer changed one of the completed files. A restart cannot
        # authorize replacing it. Restore only the synthetic server state.
        server.changed = True
        run("reject")
        require(not server.reads, "Unexpected GET before accepting the resumed copy")
        require(hashlib.sha256(partial(base).read_bytes()).hexdigest() == previous,
                "A rejected revision modified the receipt")
        server.changed = False
        run("resume")
        require(server.reads == Counter(f"{i:08d}" for i in range(10000)), "Unexpected recovery GETs")
        require(set(server.methods) == {"PROPFIND", "GET"}, "Unexpected HTTP methods")
    require(list(base.iterdir()) == [base / "Recovered"], "Extra output")
    checked_contents(base / "Recovered", 10000)
    label = "REHEARSAL (same boot)" if rehearsal else "AFTER MACOS RESTART"
    print(f"PASS {label} 7999 receipts, 1 incomplete, 2000 pending, 10000 files verified")


def remount(skip_build):
    """Keep the path but change the device. Reject matching bytes on a second APFS."""
    from copy_volume import mounted
    from test_resources import watching

    with watching():
        root = Path(tempfile.mkdtemp(prefix="mountly-resume-")).resolve()
        point, other = root / "active", root / "other"
        images = [root / f"disk-{i}.dmg" for i in range(2)]
        try:
            for i, image in enumerate(images):
                subprocess.run(["diskutil", "image", "create", "blank", "--fs", "APFS",
                                "--size", str(256 << 20), "--volumeName", f"MountlyFolder{i}",
                                image], check=True, timeout=90)
            with mounted(images[0], point):
                device = point.stat().st_dev
                prepare(point / "trial", skip_build)
            if point.is_dir():
                require(not point.is_mount(), "Original disk still mounted")
                point.rmdir()
            with mounted(images[1], other), mounted(images[0], point):
                require(point.stat().st_dev != device, "Original device number did not change")
                # These inputs are all synthetic, created in this invocation.
                lab = point / "trial"
                clone = other / "trial"
                shutil.copytree(lab, clone)
                data = json.loads((lab / "trial.json").read_text(encoding="utf-8"))
                with batch_service(clone / "output", uuid.UUID(data["profile"]),
                                   data["port"], True) as (server, _, run):
                    run("reject")
                    require(not server.reads, "Wrong volume received payload")

                def untouched():
                    receipt = partial(clone / "output")
                    require(hashlib.sha256(receipt.read_bytes()).hexdigest() == data["receipt"],
                            "Changed receipt on another APFS")

                untouched()
                resume(lab, True, rehearsal=True)
                untouched()
                print("PASS APFS reassigned device, duplicate batch rejected and left intact")
        finally:
            if not any(p.is_mount() for p in (point, other)):
                shutil.rmtree(root)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("phase", choices=("prepare", "resume", "rehearse", "remount"))
    parser.add_argument("--skip-build", action="store_true")
    options = parser.parse_args()
    os.chdir(BUILD.parent)
    os.umask(0o077)
    BUILD.mkdir(exist_ok=True)
    directory(BUILD)
    if options.phase == "remount":
        remount(options.skip_build)
    elif options.phase == "prepare":
        prepare(FIELD, options.skip_build)
    elif options.phase == "resume":
        resume(FIELD, options.skip_build)
    else:
        with tempfile.TemporaryDirectory(dir=BUILD) as scratch:
            lab = Path(scratch) / "trial"
            prepare(lab, options.skip_build)
            try:
                resume(lab, True)
            except SameBoot:
                print("PASS refused same-boot validation", flush=True)
            else:
                raise RuntimeError("A process-only restart passed the reboot check")
            resume(lab, True, rehearsal=True)


if __name__ == "__main__":
    main()
