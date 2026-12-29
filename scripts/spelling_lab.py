"""Rename a published file or its parent without changing the approved bytes."""

import asyncio
import unicodedata

from fixture_protocols import DIRECT


def paths(number):
    return "café.txt" if number % 2 == 0 else "café/proof.txt"


def change(root, s3, kind, number):
    source = paths(number)
    result = unicodedata.normalize("NFD", source)
    folder = f"Spelling-{kind}/run-{number}"
    data = f"same content {number}".encode()
    if kind == "S3":
        bucket = "mountly-test"
        old = f"prefix/{folder}/{source}"
        new = f"prefix/{folder}/{result}"
        assert s3.get_object(Bucket=bucket, Key=old)["Body"].read() == data
        # APFS can map the two spellings to the same inode in a local S3
        # server. Stage a verified third name before moving the object back.
        temp = f"prefix/{folder}/moving"
        s3.copy_object(Bucket=bucket, Key=temp, CopySource={"Bucket": bucket, "Key": old})
        assert s3.get_object(Bucket=bucket, Key=temp)["Body"].read() == data
        s3.delete_object(Bucket=bucket, Key=old)
        s3.copy_object(Bucket=bucket, Key=new, CopySource={"Bucket": bucket, "Key": temp})
        assert s3.get_object(Bucket=bucket, Key=new)["Body"].read() == data
        s3.delete_object(Bucket=bucket, Key=temp)
    else:
        local = root / folder
        assert (local / source).read_bytes() == data
        temp = local / "moving"
        assert not temp.exists()
        (local / source.split("/")[0]).rename(temp)
        temp.rename(local / result.split("/")[0])


def verify(root, s3, kind, number):
    name = unicodedata.normalize("NFD", paths(number))
    folder = f"Spelling-{kind}/run-{number}"
    data = f"same content {number}".encode()
    if kind == "S3":
        prefix = f"prefix/{folder}/"
        response = s3.list_objects_v2(Bucket="mountly-test", Prefix=prefix)
        assert not response.get("IsTruncated")
        keys = [x["Key"] for x in response.get("Contents", [])]
        assert keys == [prefix + name], (keys, prefix + name)
        assert s3.get_object(Bucket="mountly-test", Key=prefix + name)["Body"].read() == data
    else:
        base = root / folder
        files = {str(p.relative_to(base)): p.read_bytes() for p in base.rglob("*") if p.is_file()}
        assert files == {name: data}, (kind, number, files)


async def run(base, root, s3, env, command):
    gate = base / "spelling-events"
    gate.mkdir()
    total = 4
    for kind in DIRECT:
        if kind == "S3":
            continue
        for number in range(total):
            parent = root / f"Spelling-{kind}" / f"run-{number}"
            (parent / paths(number)).parent.mkdir(parents=True)
    command += ["--filter", "remoteSpellingAfterPublication"]
    proc = await asyncio.create_subprocess_exec(*command, env=dict(env, MOUNTLY_SPELLING_GATE=str(gate)))
    pending = {f"{kind}-{i}": (kind, i) for kind in DIRECT for i in range(total)}
    try:
        while proc.returncode is None:
            for event in gate.iterdir():
                if event.name not in pending:
                    continue
                kind, number = pending.pop(event.name)
                change(root, s3, kind, number)
                verify(root, s3, kind, number)
                event.with_suffix(".ready").touch(exist_ok=False)
            await asyncio.sleep(0.015)
    finally:
        if proc.returncode is None:
            proc.terminate()
        await proc.wait()
    if proc.returncode:
        return proc.returncode
    assert not pending
    for kind in DIRECT:
        for number in range(total):
            verify(root, s3, kind, number)
    print("PASS independent filename and parent changes during confirmation", len(DIRECT) * total, flush=True)
    return 0
