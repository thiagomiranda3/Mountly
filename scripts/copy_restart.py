"""Reopen a real S3 download after an abrupt process exit. Loopback fixtures only."""

import asyncio
import hashlib
import plistlib
import random
import shutil
import uuid


async def run(base, s3, env):
    work = base / "restart"
    work.mkdir()
    settings = dict(env, MOUNTLY_COPY_ROOT=str(work), MOUNTLY_COPY_ID=str(uuid.uuid4()))
    target = dict(Bucket="mountly-test", Key="restart/input.bin")
    original = random.Random(271828).randbytes((20 << 20) + 123)
    s3.put_object(**target, Body=original)
    dest = work / "result.bin"

    async def execute(phase):
        args = ["swift", "test", "--filter", "verifiedCopyRestart"]
        if phase != "stop":
            args.append("--skip-build")
        process = await asyncio.create_subprocess_exec(
            *args, env=dict(settings, MOUNTLY_COPY_PHASE=phase),
            stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.STDOUT,
        )
        output, _ = await process.communicate()
        if (b"verifiedCopyRestart" not in output
                or (phase == "stop" and (not process.returncode or b"STOP before verification" not in output))
                or (phase != "stop" and process.returncode)):
            raise RuntimeError(output.decode(errors="replace")[-2400:])

    await execute("stop")
    partial, = work.glob(".Mountly-*.partial")
    content = partial / "content"
    metadata = partial / "progress.plist"
    saved = metadata.read_bytes()
    record = plistlib.loads(saved)
    offset = record["offset"]
    assert (16 << 20) <= offset < len(original)
    assert record["digest"] == hashlib.sha256(original[:offset]).digest()
    assert content.read_bytes() == original and not dest.exists()

    async def reject(expected):
        await execute("reject")
        assert metadata.read_bytes() == saved and content.read_bytes() == expected
        assert not dest.exists()

    # The exact same bytes in a different file or directory must not give
    # the next process permission to truncate the unsynchronized suffix.
    for item in (content, metadata, partial):
        backup = work / "retained"
        item.rename(backup)
        if backup.is_dir():
            shutil.copytree(backup, item)
        else:
            shutil.copy2(backup, item)
        await reject(original)
        if item.is_dir():
            shutil.rmtree(item)
        else:
            item.unlink()
        backup.rename(item)
    print("PASS restart refused replaced payload, progress file and folder", flush=True)
    # A second writer replaces the object with a same-length version.
    other = bytes([original[0] ^ 1]) + original[1:]
    s3.put_object(**target, Body=other)
    await reject(original)
    assert s3.get_object(**target)["Body"].read() == other
    await execute("alternate")
    fresh = work / "another.bin"
    assert fresh.read_bytes() == other and not dest.exists()
    assert metadata.read_bytes() == saved and content.read_bytes() == original
    s3.put_object(**target, Body=original)
    # Damaging the durable prefix must also refuse publication.
    content.write_bytes(other)
    await reject(other)
    # Only bytes beyond the last verified checkpoint may be discarded.
    content.write_bytes(original[:offset] + bytes(len(original) - offset))
    settings["MOUNTLY_COPY_REMAINING"] = str(len(original) - offset)
    await execute("race")
    assert dest.read_bytes() == b"other writer" and content.read_bytes() == original
    assert plistlib.loads(metadata.read_bytes())["offset"] == len(original)
    retained = work / "other.bin"
    dest.rename(retained)
    settings["MOUNTLY_COPY_REMAINING"] = "0"
    await execute("resume")
    assert set(work.iterdir()) == {dest, retained, fresh}
    assert fresh.read_bytes() == other
    assert dest.read_bytes() == original and retained.read_bytes() == b"other writer"
    assert s3.get_object(**target)["Body"].read() == original
    print("PASS restart, fresh destination, changed source, damaged prefix, tail and racing destination",
          offset, "reused,", len(original) - offset, "received", flush=True)
    return 0
