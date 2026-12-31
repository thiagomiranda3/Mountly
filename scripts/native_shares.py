"""Mount native disposable loopback shares and cut one connection during a write."""
import argparse
import asyncio
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import uuid


class Interruption:
    """Forward only this lab's own stream. Let the OS retry on a fresh connection."""
    def __init__(self, root, port, drop_after):
        self.drop_after = drop_after
        self.root = root
        self.port = port
        self.links = set()
        self.connections = 0
        self.armed = 0
        self.blocked_until = 0
        self.reconnections = 0

    async def receive(self, incoming, outgoing):
        if time.monotonic() < self.blocked_until:
            outgoing.close()
            return
        try:
            source, sink = await asyncio.open_connection("127.0.0.1", self.port)
        except OSError:
            outgoing.close()
            return
        self.connections += 1
        if self.blocked_until:
            self.reconnections += 1
        self.links.update([sink, outgoing])

        async def pump(reader, writer, upload):
            while data := await reader.read(32768):
                if upload and not self.blocked_until and (self.root / "armed").exists():
                    self.armed += len(data)
                    if self.armed > self.drop_after:
                        (self.root / "dropped").touch(exist_ok=False)
                        self.blocked_until = time.monotonic() + 1.25
                        print("Disconnecting after", self.armed, "client bytes", flush=True)
                        for stream in self.links:
                            stream.transport.abort()
                        return
                writer.write(data)
                await writer.drain()

        workers = [asyncio.create_task(pump(incoming, sink, True)),
                   asyncio.create_task(pump(source, outgoing, False))]
        try:
            await asyncio.wait(workers, return_when=asyncio.FIRST_COMPLETED)
        finally:
            self.links.difference_update([sink, outgoing])
            outgoing.close()
            sink.close()
            for task in workers:
                task.cancel()
            await asyncio.gather(*workers, return_exceptions=True)


def on_disk(root):
    return [s for s in subprocess.check_output(["/sbin/mount"], text=True).splitlines()
            if f" on {root}/" in s]


async def run_client(root, kind, share, port, drop_after, size, read, missing, skip_build):
    # The server oracle must never read through the macOS mount/cache.
    command = ["swift", "test"]
    if skip_build:
        command.append("--skip-build")
    lab = Interruption(root, port, drop_after)
    async with await asyncio.start_server(lab.receive, "127.0.0.1", 0) as listener:
        # For NFSv3 the mount service uses the original port and all
        # file I/O goes through a separate, interruptible port.
        env = dict(os.environ, MOUNTLY_NATIVE_PORT=str(listener.sockets[0].getsockname()[1]),
                   MOUNTLY_NATIVE_MOUNT_PORT=str(port), MOUNTLY_NATIVE_KIND=kind,
                   MOUNTLY_NATIVE_ROOT=str(root), MOUNTLY_NATIVE_SHARE=share)
        env.pop("MOUNTLY_NATIVE_ACTION", None)
        env["TMPDIR"] = str(root) + "/"
        try:
            proc = await asyncio.create_subprocess_exec(
                *command, "--filter", "nativeShareVolume", env=env)
            status = await proc.wait()
            actual = read("Target.bin")
            print("Native server", kind, "A", actual.count(b"A"), "B", actual.count(b"B"),
                  "connections", lab.connections, "reopened", lab.reconnections, flush=True)
            assert status == 0
            assert lab.blocked_until and lab.reconnections > 0
            assert not on_disk(root)
            assert read("Original.txt") == b"keep"
            assert missing("Denied.txt")
            for _ in range(60):
                if read("Target.bin") == b"B" * size:
                    break
                await asyncio.sleep(.1)
            else:
                raise AssertionError("Authoritative contents differ after native remount")
            print("PASS", kind, "server independently verified", size, "bytes after reconnect", flush=True)
            for action in ("exit", "recover"):
                proc = await asyncio.create_subprocess_exec(
                    "swift", "test", "--skip-build", "--filter", "nativeShareVolume",
                    env=dict(env, MOUNTLY_NATIVE_ACTION=action))
                status = await proc.wait()
                if action == "exit":
                    assert status != 0 and (root / "crash.ready").is_file()
                    assert len(on_disk(root)) == 1
                else:
                    assert status == 0 and not on_disk(root)
            assert read("Original.txt") == b"keep"
            assert read("Target.bin") == b"B" * size
        finally:
            for line in on_disk(root):
                if "127.0.0.1" in line and share in line:
                    path = line.split(" on ", 1)[1].rsplit(" (", 1)[0]
                    proc = await asyncio.create_subprocess_exec(
                        "/usr/sbin/diskutil", "unmount", path)
                    await proc.wait()
            assert not on_disk(root), f"Mount still active in {root}"


async def exercise(root, kind, drop_after, use_docker, skip_build):
    share = "Mountly-" + uuid.uuid4().hex[:10]
    (root / "volume").mkdir()
    size = (8 << 20) + 313
    if use_docker:
        from docker_lab import Lab
        from docker_native import NativeFiles
        lab = Lab()
        with lab.network():
            server = NativeFiles(lab, kind, share, size)
            await run_client(root, kind, share, server.port, drop_after, size,
                             server.read, server.missing, skip_build)
        return
    data = root / "server" / share
    data.mkdir(parents=True)
    (data / "Original.txt").write_bytes(b"keep")
    (data / "Target.bin").write_bytes(b"A" * size)
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    log = root / "server.log"
    if kind == "smb":
        binary = Path(os.getenv("MOUNTLY_SMB_SERVER", ".build/tools/portable-smb-server")).resolve(strict=True)
        command = [binary, "-guest", "-ip", "127.0.0.1", "-port", str(port),
                   "-folder", data, "-share", share]
    else:
        binary = Path(os.getenv("MOUNTLY_RCLONE", ".build/tools/rclone")).resolve(strict=True)
        command = [binary, "serve", "nfs", "--config", os.devnull, "--addr", f"127.0.0.1:{port}",
                   "--vfs-cache-mode", "full", "--vfs-write-back", "0s",
                   "--cache-dir", root / "cache", data.parent]
    with log.open("wb") as output:
        server = await asyncio.create_subprocess_exec(*command, stdout=output, stderr=output)
    try:
        for _ in range(200):
            if server.returncode is not None:
                raise RuntimeError(log.read_text()[-600:])
            if f"127.0.0.1:{port}" in log.read_text():
                break
            await asyncio.sleep(.05)
        else:
            raise TimeoutError(f"{kind} server did not start")
        await run_client(root, kind, share, port, drop_after, size,
                         lambda name: (data / name).read_bytes(),
                         lambda name: not (data / name).exists(), skip_build)
    finally:
        if not on_disk(root) and server.returncode is None:
            server.terminate()
            await server.wait()


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--kind", choices=("smb", "nfs"), required=True)
    parser.add_argument("--drop-kib", type=int, default=256)
    parser.add_argument("--docker", action="store_true", help="run the isolated file server in Linux")
    parser.add_argument("--skip-build", action="store_true")
    options = parser.parse_args()
    if not os.getenv("MOUNTLY_TEST_WATCH_ACTIVE"):
        script = Path(__file__).resolve()
        os.execv(sys.executable, [sys.executable, str(script.with_name("test_resources.py")), "--",
                                  sys.executable, str(script), *sys.argv[1:]])
    if not 64 <= options.drop_kib <= 8000:
        parser.error("Choose a point between 64 and 8000 KiB")
    base = Path(tempfile.mkdtemp(prefix="mountly-native-")).resolve()
    try:
        asyncio.run(exercise(base, options.kind, options.drop_kib << 10,
                             options.docker, options.skip_build))
    finally:
        if not on_disk(base):
            shutil.rmtree(base)
