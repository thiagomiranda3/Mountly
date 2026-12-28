"""Two independent macOS clients using only the disposable fixtures."""

import asyncio
import os
from pathlib import Path
import shutil
import signal
import sys
import tempfile
import time

control = None


def wait_for(path, timeout):
    deadline = time.monotonic() + timeout
    while not path.exists():
        if time.monotonic() > deadline:
            raise TimeoutError(path.name)
        time.sleep(0.01)


def interrupt(kind, abort):
    if control is None:
        abort()
        return
    (control / (kind + "-inflight")).touch()
    wait_for(control / (kind + "-stopped"), 10)
    abort()
    (control / (kind + "-disconnected")).touch()
    print("PASS interrupted during suspension", kind, flush=True)


async def proxy(reader, writer, port, kind):
    # Forward raw HTTP, interrupt only a PUT carrying our synthetic body.
    upstream, server = await asyncio.open_connection("127.0.0.1", port)

    async def pump(source, dest, upload):
        try:
            tail = b""
            while data := await source.read(65536):
                if upload:
                    chunk = tail + data
                    if b"fixture-interrupt-upload" in chunk:
                        dest.write(data[:32])
                        await dest.drain()
                        interrupt(kind, writer.transport.abort)
                        break
                    tail = chunk[-32:]
                dest.write(data)
                await dest.drain()
        except ConnectionError:
            pass
        finally:
            writer.close()
            server.close()

    await asyncio.gather(pump(reader, server, True), pump(upstream, writer, False))


async def run_peers(root, s3, env):
    for kind in ["SFTP", "FTP", "FTPS", "WebDAV", "S3"]:
        folder = root / ("Peers-" + kind)
        folder.mkdir()
        names = ["edit.txt", "reset.txt", "cut.txt", "late.txt"]
        if kind == "S3":
            names += ["multipart.txt"]
        if kind == "SFTP":
            names += ["backup-drop.txt", "lost-reply.txt"]
        for name in names:
            (folder / name).write_bytes(b"baseline")
            if kind == "S3":
                s3.put_object(
                    Bucket="mountly-test",
                    Key="prefix/Peers-S3/" + name,
                    Body=b"baseline",
                )
    ports = env["MOUNTLY_TEST_PORTS"].split(",")
    proxies = []
    for i, kind in [(2, "WebDAV"), (3, "S3")]:
        relay = await asyncio.start_server(
            lambda r, w, p=int(ports[i]), k=kind: proxy(r, w, p, k), "127.0.0.1", 0
        )
        proxies.append(relay)
        ports[i] = str(relay.sockets[0].getsockname()[1])
    env["MOUNTLY_TEST_PORTS"] = ",".join(ports)
    global control
    work = Path(tempfile.mkdtemp(prefix="mountly-peers-")).resolve()
    control = work
    env.update(
        MOUNTLY_PEERS=str(work),
        MOUNTLY_PAUSE=str(Path(__file__).resolve()),
        MOUNTLY_PYTHON=sys.executable,
    )

    async def worker(role):
        p = await asyncio.create_subprocess_exec(
            "swift",
            "test",
            "--scratch-path",
            ".build/peer-" + role,
            "--filter",
            "twoMacs",
            env=dict(env, MOUNTLY_PEER=role),
        )
        return await p.wait()

    results = await asyncio.gather(worker("A"), worker("B"))
    if not any(results):
        env["MOUNTLY_REOPEN"] = "1"
        results = await asyncio.gather(worker("A"), worker("B"))
    for relay in proxies:
        relay.close()
        await relay.wait_closed()
    if any(os.path.ismount(p) for p in work.glob("*/mnt/*")):
        print("A test disk is still mounted in", work)
        return 1
    control = None
    complete = all(
        (work / (kind + "-" + role + "-reopened")).exists()
        for kind in ["SFTP", "FTP", "FTPS", "WebDAV", "S3"]
        for role in "AB"
    )
    shutil.rmtree(work)
    return int(any(results) or not complete)


if __name__ == "__main__":
    # Only the Swift test process that spawned this watchdog may be paused.
    parent = os.getppid()
    if (
        parent <= 1
        or parent != int(sys.argv[1])
        or os.environ.get("MOUNTLY_PEER") != "A"
    ):
        raise SystemExit(2)
    if len(sys.argv) == 5:
        wait_for(Path(sys.argv[4]), 20)
        if os.getppid() != parent:
            raise SystemExit(2)
    try:
        os.kill(parent, signal.SIGSTOP)
        Path(sys.argv[2]).touch()
        wait_for(Path(sys.argv[3]), 20)
    finally:
        if os.getppid() == parent:
            os.kill(parent, signal.SIGCONT)
