"""An independent S3 client changes a reviewed delivery prefix on loopback."""

import asyncio
import unicodedata

from fixture_protocols import FILES

BUCKET = "mountly-test"
PARENT = "café/"
RENAMED = unicodedata.normalize("NFD", PARENT)
PAYLOAD = b"folder payload"


def read(s3, key):
    return s3.get_object(Bucket=BUCKET, Key=key)["Body"].read()


def contents(s3, prefix):
    page = s3.list_objects_v2(Bucket=BUCKET, Prefix=prefix)
    assert not page.get("IsTruncated")
    return {obj["Key"][len(prefix):]: read(s3, obj["Key"]) for obj in page.get("Contents", [])}


def move(s3, prefix, case):
    if case in (36, 41, 42):
        return
    if case == 38:
        s3.delete_object(Bucket=BUCKET, Key=prefix + PARENT + "sentinel")
        assert not contents(s3, prefix)
        return
    if case in (43, 44):
        marker = dict(Bucket=BUCKET, Key=prefix + PARENT + "inbox/")
        if case == 44:
            previous = s3.head_object(**marker)["VersionId"]
        current = s3.put_object(**marker, Body=b"")
        if case == 44:
            assert current["VersionId"] != previous
        return
    if case in (37, 39, 40):
        marker = prefix + PARENT + "inbox/"
        assert read(s3, marker) == b""
        s3.delete_object(Bucket=BUCKET, Key=marker)
        if case == 39:
            s3.put_object(Bucket=BUCKET, Key=marker + "peer", Body=b"external")
        if case == 40:
            s3.put_object(Bucket=BUCKET, Key=marker, Body=b"changed")
        return
    original = contents(s3, prefix + PARENT)
    expected = {"sentinel": b"keep"}
    if case == 35:
        expected["inbox/proof.txt"] = PAYLOAD
    assert original == expected, (prefix, original)
    # Staging under a third spelling also works on normalization-insensitive APFS.
    for name, body in original.items():
        key = prefix + "holding/" + name
        s3.put_object(Bucket=BUCKET, Key=key, Body=body)
        assert read(s3, key) == body
    for name in original:
        s3.delete_object(Bucket=BUCKET, Key=prefix + PARENT + name)
    for name, body in original.items():
        key = prefix + RENAMED + name
        s3.put_object(Bucket=BUCKET, Key=key, Body=body)
        assert read(s3, key) == body
        s3.delete_object(Bucket=BUCKET, Key=prefix + "holding/" + name)
    assert contents(s3, prefix + RENAMED) == original


async def run(base, root, s3, env, command):
    gate = base / "delivery-events"
    gate.mkdir()
    folder = root / "DeliveryChecks" / "source"
    (folder / "empty").mkdir(parents=True)
    (folder / "proof.txt").write_bytes(PAYLOAD)
    versioned = env.get("MOUNTLY_MARKER_VERSIONS") == "1"
    if versioned:
        s3.put_bucket_versioning(Bucket=BUCKET, VersioningConfiguration={"Status": "Enabled"})
    cases = {f"{kind}-{case}": (f"delivery-checks/{kind}/{case}/", case)
             for kind in FILES for case in range(30, 45 if versioned else 44)}
    for prefix, _ in cases.values():
        s3.put_object(Bucket=BUCKET, Key=prefix + PARENT + "sentinel", Body=b"keep")
    pending = dict(cases)
    proc = await asyncio.create_subprocess_exec(
        *command, "--filter", "deliveryPrefixChanges",
        env=dict(env, MOUNTLY_SPELLING_GATE=str(gate)))
    try:
        while proc.returncode is None:
            for event in gate.iterdir():
                if event.name in pending:
                    move(s3, *pending.pop(event.name))
                    event.with_suffix(".ready").touch(exist_ok=False)
            await asyncio.sleep(0.015)
    finally:
        if proc.returncode is None:
            proc.terminate()
        await proc.wait()
    if proc.returncode:
        return proc.returncode
    assert not pending, pending
    for prefix, case in cases.values():
        active = PARENT if case == 36 or case == 37 or case >= 39 else RENAMED
        expected = {} if case == 38 else {active + "sentinel": b"keep"}
        if case == 35:
            expected[active + "inbox/proof.txt"] = PAYLOAD
        if case == 36:
            expected[active + "inbox"] = PAYLOAD
        if case == 39:
            expected[active + "inbox/peer"] = b"external"
        if case in (40, 42, 43, 44):
            expected[active + "inbox/"] = b"changed" if case == 40 else b""
        actual = contents(s3, prefix)
        assert actual == expected, (prefix, actual, expected)
    assert (folder / "proof.txt").read_bytes() == PAYLOAD
    assert list((folder / "empty").iterdir()) == []
    print("PASS S3 prefix changes, interrupted delivery and empty folders", len(cases), flush=True)
    return 0
