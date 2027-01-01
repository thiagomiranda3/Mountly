"""Exercise a disk expansion or exFAT upgrade in fresh processes with real volumes."""
import asyncio
import hashlib
import json
import shutil
import subprocess
import uuid
from pathlib import Path


def fingerprint(disk):
    result = {}
    for path in disk.rglob("*"):
        if path.is_file():
            with path.open("rb") as file:
                hasher = hashlib.sha256()
                for block in iter(lambda: file.read(1 << 20), b""):
                    hasher.update(block)
                digest = hasher.hexdigest()
            result[str(path.relative_to(disk))] = digest
    assert {"writes.shadow", "base.plist", "drafts.plist", "versions.plist"} <= result.keys()
    return result


async def run(base, s3, env):
    upgrade = env.get("MOUNTLY_FORMAT_UPGRADE") == "1"
    root = base / "expansion"
    root.mkdir(mode=0o700)
    identifier = str(uuid.uuid4()).upper()
    prefix = f"expand/{identifier}/"
    known = {
        "same.txt": b"12345678",
        "unchanged.bin": bytes(range(256)) * 8201,
        "left.txt": b"move me",
        "gone/bye.txt": b"deleted by Finder",
        "blank.txt": b"",
        "partial.bin": b"P" * ((2 << 20) + 37),
    }
    if upgrade:
        known["tick.txt"] = b"abcdefgh"
        known["steady.txt"] = b"original"
    bucket = "mountly-test"
    for key, value in known.items():
        s3.put_object(Bucket=bucket, Key=prefix + key, Body=value)
    disk = root / "disks" / identifier

    async def execute(phase):
        args = ["swift", "test", "--filter", "expansionLaboratory"]
        if phase != "prepare":
            args.append("--skip-build")
        process = await asyncio.create_subprocess_exec(
            *args,
            env=dict(env, MOUNTLY_EXPAND_ROOT=str(root), MOUNTLY_EXPAND_ID=identifier,
                     MOUNTLY_EXPAND_PHASE=phase),
        )
        status = await process.wait()
        if phase == "stop":
            assert status and (root / "stopped").read_bytes() == b"before exchange"
        else:
            assert status == 0 and (root / phase).read_bytes() == b"verified", phase

    await execute("prepare")
    dates = root / "Dates"
    stamps = json.loads((dates / "dates.json").read_text())
    assert len(stamps) == 24
    for index, (created, cnanos, modified, mnanos) in enumerate(stamps):
        target = dates / str(index)
        target.mkdir()
        subprocess.run(["/usr/bin/aa", "extract", "-i", dates / f"{index}.aar", "-d", target], check=True)
        file, = target.iterdir()
        assert file.name == "datas.txt" and file.read_bytes() == b"sample"
        data = file.stat()
        assert data.st_mtime_ns == modified * 1_000_000_000 + mnanos
        # The platform Python exposes birth time only as floating point.
        assert abs(data.st_birthtime - (created + cnanos / 1e9)) < 0.000001
        assert Path(str(file) + "/..namedfork/rsrc").read_bytes() == b"T" * 70001
    print("PASS aa verified 24 disk timestamp pairs and resource forks", flush=True)
    before = fingerprint(disk)
    selections = {k: v for k, v in before.items() if k.startswith("OfflineSelections/")}
    assert len(selections) == 2
    for phase in ("reject", "tamper", "pending", "stop"):
        await execute(phase)
        assert fingerprint(disk) == before
        print("PASS preserved full original workspace", phase, flush=True)
    await execute("commit")
    previous = (root / (root / "commit-retained").read_text()).resolve()
    assert previous.is_relative_to(root.resolve()) and previous != disk.resolve()
    assert fingerprint(previous) == before
    after = fingerprint(disk)
    assert after["base.plist"] != before["base.plist"]
    assert {k: v for k, v in after.items() if k.startswith("OfflineSelections/")} == selections
    await execute("reopen")
    extracted = root / "decoded"
    extracted.mkdir()
    subprocess.run(["/usr/bin/aa", "extract", "-i", root / "reopen-from-disk.aar", "-d", extracted], check=True)
    marked, = extracted.iterdir()
    assert marked.name == "Marcado.txt" and marked.read_bytes() == b"87654321"
    assert Path(str(marked) + "/..namedfork/rsrc").read_bytes() == b"T" * 70001
    assert subprocess.check_output(["/usr/bin/xattr", "-px", "org.mountly.example", marked]).split() == [b"07", b"2A", b"05"]
    print("PASS independent archive from remounted HFSX volume", flush=True)
    assert fingerprint(previous) == before
    if upgrade:
        print("PASS exFAT to HFSX at 32 GiB, no remote write", flush=True)
    elif shutil.disk_usage(root).free >= 257 << 30:
        middle = fingerprint(disk)
        await execute("larger")
        retained = (root / (root / "larger-retained").read_text()).resolve()
        assert retained.is_relative_to(root.resolve()) and retained not in (previous, disk.resolve())
        assert fingerprint(retained) == middle
        await execute("recheck")
        assert fingerprint(previous) == before and fingerprint(retained) == middle
        print("PASS second expansion 64 to 128 GiB, both earlier disks intact", flush=True)
    else:
        print("SKIP optional 128 GiB expansion needs 257 GiB free", flush=True)
    objects = s3.list_objects_v2(Bucket=bucket, Prefix=prefix)
    assert {entry["Key"] for entry in objects["Contents"]} == {prefix + k for k in known}
    for k, expected in known.items():
        assert s3.get_object(Bucket=bucket, Key=prefix + k)["Body"].read() == expected
    print("PASS old disk byte-identical, original S3 objects intact", flush=True)
    return 0
