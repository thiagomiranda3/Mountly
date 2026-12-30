"""Kill a test writer at every publication boundary, reopen offline, inspect origin."""

import asyncio
import json
import os
import signal
import tempfile
import uuid
import sys
from pathlib import Path
from fixture_protocols import DIRECT, RENAME


async def run_swift(env, args, *, label, seconds, expect_crash=False):
    # Preserve the end of the compiler output even when a timeout cancels
    # the wait. Keep the log and all children local to this test invocation.
    with tempfile.TemporaryFile() as log:
        process = await asyncio.create_subprocess_exec(
            "swift", *args, env=env, stdout=log, stderr=asyncio.subprocess.STDOUT,
            start_new_session=True,
        )

        def failure(reason):
            log.seek(max(0, os.fstat(log.fileno()).st_size - 1800))
            return RuntimeError(f"{label}: {reason}\n" + log.read().decode(errors="replace"))

        try:
            status = await asyncio.wait_for(process.wait(), seconds)
        except (asyncio.TimeoutError, asyncio.CancelledError) as exc:
            # A stopped writer or a compiler can outlive the SwiftPM
            # launcher. Only target the new process group created above.
            if process.returncode is None:
                try:
                    os.killpg(process.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
            await process.wait()
            if isinstance(exc, asyncio.CancelledError):
                raise
            raise failure(f"timeout after {seconds} s") from exc
        if expect_crash != (status != 0):
            raise failure(f"unexpected exit {status}")


async def prepare(env):
    # SwiftPM holds the scratch lock while a process is suspended.
    # Compile both clients before measuring any crash or recovery.
    for scratch in (".build/crash-peer", ".build/crash-lab"):
        print("Building crash fixture", scratch, flush=True)
        await run_swift(
            env, ["build", "--build-tests", "--scratch-path", scratch],
            label=f"build {scratch}", seconds=600,
        )


async def worker(env):
    peer = env.get("MOUNTLY_CLAIM_CHECK") == "held"
    scratch = ".build/crash-peer" if peer else ".build/crash-lab"
    phase = env.get("MOUNTLY_REOPEN_STATE", "write")
    await run_swift(
        env, ["test", "--skip-build", "--scratch-path", scratch, "--filter", "crashWrite"],
        label=f"{env['MOUNTLY_CRASH_KIND']} {env['MOUNTLY_CRASH_POINT']} {phase}",
        seconds=120, expect_crash="MOUNTLY_REOPEN_STATE" not in env,
    )


async def run(root, s3, env):
    await prepare(env)
    bucket = "mountly-crash"
    s3.create_bucket(Bucket=bucket)
    s3.put_bucket_versioning(Bucket=bucket, VersioningConfiguration={"Status": "Enabled"})
    original = b"before\x00" * 8192
    edited = b"edited\x00" * 8192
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
                await worker(settings)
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
