"""Kill a test writer at every publication boundary, reopen offline, inspect origin."""

import asyncio
import json
import uuid
import sys
from pathlib import Path
from fixture_protocols import DIRECT, RENAME


async def worker(env, *, build=False):
    # SwiftPM holds its scratch lock even when the test process is stopped.
    # A second client must not wait for that lock to be released.
    peer = env.get("MOUNTLY_CLAIM_CHECK") == "held"
    args = ["swift", "test", "--scratch-path", ".build/crash-peer" if peer else ".build/crash-lab"]
    if not build:
        args.append("--skip-build")
    process = await asyncio.create_subprocess_exec(
        *args, "--filter", "crashWrite", env=env,
        stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.STDOUT,
    )
    try:
        output, _ = await asyncio.wait_for(process.communicate(), 120)
    except asyncio.TimeoutError:
        process.kill()
        await process.wait()
        raise
    writing = "MOUNTLY_REOPEN_STATE" not in env
    if writing != (process.returncode != 0):
        raise RuntimeError(output.decode(errors="replace")[-1800:])


async def run(root, s3, env):
    bucket = "mountly-crash"
    s3.create_bucket(Bucket=bucket)
    s3.put_bucket_versioning(Bucket=bucket, VersioningConfiguration={"Status": "Enabled"})
    original = b"before\x00" * 8192
    edited = b"edited\x00" * 8192
    await worker(dict(env, MOUNTLY_CLAIM_CHECK="held", MOUNTLY_REOPEN_STATE="prepare"), build=True)
    build = True
    count = 0
    for kind in DIRECT:
        stages = ["before", "receiving", "durable", "uploading"]
        if kind != "S3":
            stages += ["staging", "staged", "moving", "moved"]
        stages += ["publishing", "published", "verifying", "verified", "confirmed", "cleaned"]
        for step in stages:
            name = f"Crash-{kind}-{step}"
            work = root.parent / name
            work.mkdir()
            (work / "input").write_bytes(edited)
            if kind == "S3":
                target = dict(Bucket=bucket, Key=name + "/shared.txt")
                version = s3.put_object(**target, Body=original)["VersionId"]
            else:
                server = root / name
                server.mkdir()
                path = server / "shared.txt"
                path.write_bytes(original)
            settings = dict(env, MOUNTLY_CRASH_DIR=str(work), MOUNTLY_CRASH_ID=str(uuid.uuid4()),
                            MOUNTLY_CRASH_KIND=kind, MOUNTLY_CRASH_POINT=step)
            if kind in RENAME and step == "staged":
                suspended = dict(settings, MOUNTLY_CLAIM_PYTHON=sys.executable,
                                 MOUNTLY_CLAIM_WATCH=str(Path(__file__).with_name("two_macs.py").resolve()))
                writing = asyncio.create_task(worker(suspended))
                try:
                    for _ in range(300):
                        if (work / "stopped").exists() or writing.done():
                            break
                        await asyncio.sleep(0.05)
                    assert (work / "stopped").exists(), "writer did not stop"
                    await worker(dict(settings, MOUNTLY_REOPEN_STATE="uploading", MOUNTLY_CLAIM_CHECK="held"))
                    assert not (work / "reached").exists() and not writing.done()
                    assert len(list(server.glob("Mountly-lock-*.lock"))) == 1
                    print("PASS suspended writer preserved", kind, flush=True)
                finally:
                    (work / "resume").touch()
                    await writing
            else:
                await worker(settings, build=build)
            build = False
            if not (work / "reached").exists() or (work / "reached").read_text() != step:
                raise RuntimeError(f"writer did not reach {name}")
            state = {"before": "absent", "receiving": "receiving", "durable": "receiving",
                     "confirmed": "confirmed", "cleaned": "absent"}.get(step, "uploading")
            await worker(dict(settings, MOUNTLY_REOPEN_STATE=state))
            assert (work / "input").read_bytes() == edited
            if state != "absent":
                assert (work / "export").read_bytes() == (b"" if step == "receiving" else edited)
            saved = work / "previous-version"
            if kind != "S3" and step in ("moved", "publishing", "published", "verifying", "verified"):
                assert saved.read_bytes() == original, name
                print("PASS previous bytes after crash", kind, step, flush=True)
            else:
                assert not saved.exists(), name
            published = stages.index(step) >= stages.index("published")
            expected = edited if published else original
            if kind == "S3":
                versions = s3.list_object_versions(Bucket=bucket, Prefix=target["Key"])
                assert not versions.get("DeleteMarkers") and len(versions["Versions"]) == 1 + published
                assert s3.get_object(**target, VersionId=version)["Body"].read() == original
                assert s3.get_object(**target)["Body"].read() == expected
            else:
                gap = step in ("moved", "publishing")
                if gap:
                    assert not path.exists(), name
                else:
                    assert path.read_bytes() == expected, name
                backups = [p.read_bytes() for p in server.glob("Mountly-backup-*")]
                assert backups == ([original] if gap or published else []), name
                staged = [p.read_bytes() for p in server.glob("Mountly-upload-*.partial")]
                assert staged == ([edited] if gap or step in ("staged", "moving") else []), name
                if state != "absent" and stages.index(step) >= stages.index("staging"):
                    backup, temporary, claim = json.loads((work / "locations").read_text())
                    if backups:
                        assert (server / backup).read_bytes() == original
                    if staged:
                        assert (server / temporary).read_bytes() == edited
                    if claim:
                        assert (server / claim).is_dir() == (step not in ("verifying", "verified", "confirmed"))
                if kind != "WebDAV":
                    reserved = step in ("staging", "staged", "moving", "moved", "publishing", "published")
                    assert len(list(server.glob("Mountly-lock-*.lock"))) == int(reserved), name
                    if reserved:
                        before = {p.name: p.read_bytes() for p in server.iterdir() if p.is_file()}
                        await worker(dict(settings, MOUNTLY_REOPEN_STATE=state, MOUNTLY_CLAIM_CHECK="release"))
                        assert not list(server.glob("Mountly-lock-*.lock")), name
                        assert before == {p.name: p.read_bytes() for p in server.iterdir() if p.is_file()}, name
                        print("PASS witnessed release", kind, step, flush=True)
            count += 1
            print("PASS crash", kind, step, state, flush=True)
    print("PASS interrupted writes", count, flush=True)
    return 0
