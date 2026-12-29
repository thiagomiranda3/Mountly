"""Rename a file or its parent during a transfer without changing its bytes."""

import asyncio
import unicodedata

from fixture_protocols import DIRECT


def paths(number):
    if number >= 10:
        return "café/proof.txt" if number % 2 == 0 else "café/inner/proof.txt"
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
    folders = env.get("MOUNTLY_NAME_RACE") == "folder"
    copying = folders or env.get("MOUNTLY_NAME_RACE") == "copy"
    cases = []
    for kind in DIRECT:
        indices = list(range(8 if copying and kind in ("S3", "WebDAV") else 4))
        if folders:
            indices = [10, 11, 12, 13, 14, 15, 20, 21]
            if kind != "S3":
                indices += [16, 17, 18, 19, 22, 23]
        elif copying:
            indices += [8, 9]
        cases.extend((kind, i) for i in indices)
    for kind, number in cases:
        relative = f"Spelling-{kind}/run-{number}/{paths(number)}"
        data = f"same content {number}".encode()
        if kind == "S3":
            if copying:
                s3.put_object(Bucket="mountly-test", Key="prefix/" + relative, Body=data)
        else:
            file = root / relative
            file.parent.mkdir(parents=True)
            if copying:
                file.write_bytes(data)
    command += ["--filter", "remoteSpellingDuringTransfer"]
    proc = await asyncio.create_subprocess_exec(*command, env=dict(env, MOUNTLY_SPELLING_GATE=str(gate)))
    pending = {f"{kind}-{i}": (kind, i) for kind, i in cases}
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
    for kind, number in cases:
        verify(root, s3, kind, number)
    if folders:
        published = s3.list_objects_v2(Bucket="mountly-test", Prefix="folder-out/")
        assert not published.get("Contents"), published.get("Contents")
        print("PASS folder spelling, pause, reopen, selection and S3 delivery", len(cases), flush=True)
        return 0
    print("PASS independent filename and parent changes during",
          "copy" if copying else "confirmation", len(cases), flush=True)
    return 0
