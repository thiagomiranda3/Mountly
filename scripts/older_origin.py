"""A published edit loses its confirmation, then an older origin returns."""

import asyncio
import os
import uuid

from fixture_protocols import DIRECT


async def run(base, root, s3, env, command):
    work = base / "prior-origin"
    work.mkdir()
    original = b"prior-v1" * 8192
    saved = b"saved-v2" * 8192
    (work / "input").write_bytes(saved)
    (work / "prior").write_bytes(original)
    bucket = "mountly-return"
    s3.create_bucket(Bucket=bucket)
    s3.put_bucket_versioning(Bucket=bucket, VersioningConfiguration={"Status": "Enabled"})
    target = dict(Bucket=bucket, Key="Return-S3/shared.txt")
    first = s3.put_object(**target, Body=original)["VersionId"]
    files = {}
    for kind in DIRECT:
        local = work / kind
        local.mkdir()
        (local / "profile").write_text(str(uuid.uuid4()))
        if kind != "S3":
            folder = root / ("Return-" + kind)
            folder.mkdir()
            path = folder / "shared.txt"
            path.write_bytes(original)
            files[kind] = path

    async def user(phase):
        args = command + ["--filter", "olderOriginReturns"]
        if phase != "publish":
            args += ["--skip-build"]
        task = await asyncio.create_subprocess_exec(
            *args, env=dict(env, MOUNTLY_RETURN_DIR=str(work), MOUNTLY_RETURN_PHASE=phase))
        return await task.wait()

    def versions():
        listing = s3.list_object_versions(Bucket=bucket)
        assert not listing.get("DeleteMarkers") and not listing["IsTruncated"]
        return {row["VersionId"]: row["Key"] for row in listing["Versions"]}

    result = await user("publish")
    if result:
        return result
    published = s3.get_object(**target)
    second = published["VersionId"]
    assert published["Body"].read() == saved and first != second
    assert versions() == {first: target["Key"], second: target["Key"]}
    for kind, path in files.items():
        assert path.read_bytes() == saved, kind
        # The old content returns with the size and timestamp of the
        # acknowledged server write. Keep it outside Mountly's control.
        modified = path.stat().st_mtime_ns
        path.write_bytes(original)
        os.utime(path, ns=(modified, modified))
    third = s3.put_object(**target, Body=original)["VersionId"]
    assert third not in (first, second)
    prior = versions()
    assert len(prior) == 3

    def snapshot(path):
        return {p.name: (p.read_bytes() if p.is_file() else None) for p in path.parent.iterdir()}

    state = {kind: snapshot(path) for kind, path in files.items()}
    result = await user("offline")
    if result:
        return result
    for kind in DIRECT:
        assert (work / kind / "export").read_bytes() == saved, kind
    assert versions() == prior
    assert state == {kind: snapshot(path) for kind, path in files.items()}
    print("PASS all six offline exports match the interrupted edits", flush=True)

    result = await user("review")
    if result:
        return result
    for kind in DIRECT:
        local = work / kind
        copy = (local / "copy").read_text()
        assert copy.startswith("Mountly-recovered-") and "/" not in copy
        assert (local / "second-export").read_bytes() == saved, kind
        if kind == "S3":
            recovered = dict(Bucket=bucket, Key="Return-S3/" + copy)
            response = s3.get_object(**recovered)
            assert response["Body"].read() == saved
            assert versions() == {**prior, response["VersionId"]: recovered["Key"]}
            for version, data in [(first, original), (second, saved), (third, original)]:
                assert s3.get_object(**target, VersionId=version)["Body"].read() == data
            assert s3.get_object(**target)["VersionId"] == third
        else:
            current = snapshot(files[kind])
            assert current == {**state[kind], copy: saved}, kind
            assert current["shared.txt"] == original
        print("PASS retired approval, original untouched, pending export and one new copy", kind)
    return 0
