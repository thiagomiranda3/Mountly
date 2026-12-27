"""Upgrade a synthetic 0.7 disk, terminate one test process and verify rollback."""

import asyncio
import os
import shutil
import subprocess
import tempfile
import uuid
from pathlib import Path

import asyncssh
from network_benchmark import SSH, SFTP


async def run_case(base):
    previous = base / "old"
    previous.mkdir()
    archive = base / "old.tar"
    subprocess.run(["git", "archive", "-o", str(archive), "d33cda4"], check=True)
    subprocess.run(["tar", "-xf", str(archive), "-C", str(previous)], check=True)
    name = Path("Tests/MountCoreTests/Lifecycle.swift")
    shutil.copyfile(name, previous / name)
    live = base / "state"
    live.mkdir()
    original = base / "preserved"
    root = base / "server"
    root.mkdir()
    (root / "Hello.txt").write_text("original")
    key = asyncssh.generate_private_key("ssh-ed25519")
    host = "127.0.0.1"
    async with await asyncssh.create_server(
        SSH,
        host,
        0,
        server_host_keys=[key],
        sftp_factory=lambda channel: SFTP(channel, chroot=str(root)),
    ) as server:
        port = server.get_port()
        known = base / "known"
        known.write_text(f"[{host}]:{port} " + key.export_public_key().decode())
        identity = str(uuid.uuid4()).upper()
        for step in ["create", "migrate", "crash", "reopen", "rollback"]:
            legacy = step in ("create", "rollback")
            env = dict(
                os.environ,
                MOUNTLY_LIFECYCLE=step,
                MOUNTLY_LIFECYCLE_ID=identity,
                MOUNTLY_LIFECYCLE_ROOT=str(original if step == "rollback" else live),
                MOUNTLY_BENCH_SFTP=str(port),
                MOUNTLY_TEST_HOSTS=str(known),
            )
            args = ["swift", "test", "--filter", "diskLifecycle"]
            if legacy:
                args.extend(["-Xswiftc", "-DLEGACY_DISK"])
            process = await asyncio.create_subprocess_exec(
                *args, env=env, cwd=previous if legacy else None
            )
            status = await process.wait()
            if step == "crash":
                assert status != 0
                point = live / "mnt" / ("Fixture-" + identity[:10])
                assert Path((live / "active").read_text()).resolve() == point.resolve()
                if os.path.ismount(point):
                    orphan = await asyncio.create_subprocess_exec(
                        *args, env=dict(env, MOUNTLY_LIFECYCLE="orphan")
                    )
                    rejected = await orphan.wait()
                    subprocess.run(
                        ["diskutil", "eject", str(point)], check=True, timeout=45
                    )
                    assert rejected == 0
                    print("PASS orphan guard", flush=True)
                # Leave the former mount point in place. Mountly must
                # identify its own empty directory on the next launch.
            else:
                assert status == 0, step
            if step == "create":
                shutil.copytree(live, original, copy_function=shutil.copy2)
                (root / "New.txt").write_text("from server")
            assert (root / "Hello.txt").read_bytes() == b"saved from 0.7"
            assert not (root / "Draft.txt").exists()
            assert not (root / "Crash.txt").exists()
            print("PASS", step, flush=True)


async def main():
    base = Path(tempfile.mkdtemp(prefix="mountly-lifecycle-")).resolve()
    try:
        await run_case(base)
    finally:
        if any(os.path.ismount(p) for p in base.glob("*/mnt/*")):
            print("Fixture still mounted, retained", base, flush=True)
        else:
            shutil.rmtree(base)


if __name__ == "__main__":
    asyncio.run(main())
