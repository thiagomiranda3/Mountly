"""Stop after the second PUT. Reopen in two new read-only clients on loopback."""

import asyncio
import uuid


async def run(base, s3, env):
    work = base / "reviewed-restart"
    local = work / "Local"
    (local / "Empty").mkdir(parents=True)
    files = {"A-sent": b"first", "B-unknown": b"bytes", "C-third": b"third", "D-later": b"draft"}
    for name, payload in files.items():
        (local / name).write_bytes(payload)
    bucket = "mountly-batch"
    s3.create_bucket(Bucket=bucket)
    s3.put_bucket_versioning(Bucket=bucket, VersioningConfiguration={"Status": "Enabled"})
    settings = dict(env, MOUNTLY_BATCH_DIR=str(work), MOUNTLY_BATCH_PROFILE=str(uuid.uuid4()))

    def add(name, content):
        s3.put_object(Bucket=bucket, Key="review/" + name, Body=content)

    def snapshot():
        result = s3.list_object_versions(Bucket=bucket)
        assert not result.get("IsTruncated")
        contents = {}
        for row in result.get("Versions", []):
            name, version = row["Key"], row["VersionId"]
            obj = s3.get_object(Bucket=bucket, Key=name, VersionId=version)
            contents[name, version] = (row["IsLatest"], obj["Body"].read())
        removed = {(row["Key"], row["VersionId"]) for row in result.get("DeleteMarkers", [])}
        assert not s3.list_multipart_uploads(Bucket=bucket).get("Uploads")
        return contents, removed

    async def execute(phase):
        args = ["swift", "test", "-j", "4", "--filter", "reviewedBatchRestart"]
        if phase != "stop":
            args.append("--skip-build")
        process = await asyncio.create_subprocess_exec(
            *args, env=dict(settings, MOUNTLY_BATCH_PHASE=phase),
            stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.STDOUT,
        )
        output, _ = await process.communicate()
        if phase == "stop":
            passed = process.returncode and b"STOP before second receipt" in output
        else:
            passed = not process.returncode and b"PASS interrupted batch opened" in output
        if not passed:
            raise RuntimeError(phase + " " + output.decode(errors="replace")[-2400:])

    add("before", b"keep")
    await execute("stop")
    current, removed = snapshot()
    assert len(current) == 3 and not removed
    assert {name: data for (name, _), (latest, data) in current.items() if latest} == {
        "review/before": b"keep", "review/A-sent": b"first", "review/B-unknown": b"bytes"}
    # A new client does not need the original local folder. A peer can create
    # keys without proving that the interrupted writer was their author.
    retained = work / "Retained"
    local.rename(retained)
    add("C-third", b"other")
    add("Empty/", b"")
    for phase in ["inspect", "later"]:
        if phase == "later":
            add("A-sent", b"later")
            s3.delete_object(Bucket=bucket, Key="review/B-unknown")
        prior = snapshot()
        await execute(phase)
        assert snapshot() == prior, "Read-only inspection changed S3 version history"
        assert not local.exists()
        assert {f.name: f.read_bytes() for f in retained.iterdir() if f.is_file()} == files
        assert (retained / "Empty").is_dir()
    old_versions, old_removed = snapshot()
    await execute("race")
    new_versions, new_removed = snapshot()
    added, = new_versions.keys() - old_versions.keys()
    assert added[0] == "review/D-later"
    assert new_versions.pop(added) == (True, b"draft")
    assert old_versions == new_versions and new_removed == old_removed
    assert not local.exists() and (retained / "D-later").read_bytes() == b"draft"
    print("PASS process exit after second PUT, read-only reopens, cancellation, late writer and versions")
    return 0
