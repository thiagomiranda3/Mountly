"""Replace the loopback server between reviewing an edit and sending it."""

import argparse
import asyncio
import os
from pathlib import Path
import shutil
import tempfile

import asyncssh
from test_resources import watching


class Peer(asyncssh.SSHServer):
    def __init__(self, endpoint):
        self.endpoint = endpoint

    def connection_made(self, conn):
        self.conn = conn
        self.endpoint.active.add(conn)
        self.endpoint.connections += 1

    def connection_lost(self, exc):
        self.endpoint.active.discard(self.conn)

    def begin_auth(self, username):
        self.endpoint.logins += 1
        return True

    def password_auth_supported(self):
        return True

    def validate_password(self, username, password):
        return username == "fixture" and password == "test-only"


class Endpoint:
    def __init__(self, folder, content):
        folder.mkdir()
        self.folder = folder
        self.content = content
        note = folder / "note.txt"
        note.write_bytes(content)
        os.utime(note, (1700000000, 1700000000))
        self.key = asyncssh.generate_private_key("ssh-ed25519")
        self.active = set()
        self.connections = self.logins = 0
        self.listener = None

    async def start(self, port=0):
        self.listener = await asyncssh.create_server(
            lambda: Peer(self),
            "127.0.0.1",
            port,
            server_host_keys=[self.key],
            sftp_factory=lambda channel: asyncssh.SFTPServer(channel, chroot=str(self.folder)),
            reuse_address=True,
        )
        return self.listener.get_port()

    async def stop(self):
        if self.listener:
            self.listener.close()
            for conn in tuple(self.active):
                conn.abort()
            await self.listener.wait_closed()
            self.listener = None

    def verify(self):
        assert [p.name for p in self.folder.iterdir()] == ["note.txt"]
        assert (self.folder / "note.txt").read_bytes() == self.content


async def exercise(base, args):
    first = Endpoint(base / "first", b"First server")
    second = Endpoint(base / "second", b"Other server")
    port = await first.start()
    trust = base / "known"
    trust.write_bytes(f"[127.0.0.1]:{port} ".encode() + first.key.export_public_key())
    expected = trust.read_bytes(), trust.stat().st_mtime_ns
    command = ["swift", "test", "--filter", "sshRotationDuringEdit"]
    if args.skip_build:
        command.append("--skip-build")
    if args.sanitize:
        command += ["--sanitize", args.sanitize]
        if args.sanitize == "thread":
            command += ["--scratch-path", ".build/tsan-rc"]
    env = dict(
        os.environ,
        MOUNTLY_SSH_ROTATION=str(base),
        MOUNTLY_SSH_PORT=str(port),
        MOUNTLY_SSH_ORIGINAL=first.key.get_fingerprint("sha256"),
        MOUNTLY_SSH_REPLACEMENT=second.key.get_fingerprint("sha256"),
    )
    completed = 0
    try:
        proc = await asyncio.create_subprocess_exec(*command, env=env)
        for state, old, new in (("replacement", first, second), ("original", second, first)):
            while proc.returncode is None and not (base / f"{state}.requested").exists():
                await asyncio.sleep(0.025)
            if proc.returncode is not None:
                break
            await old.stop()
            if await new.start(port) != port:
                raise RuntimeError("Could not reuse SFTP port")
            (base / f"{state}.ready").touch()
            completed += 1
        result = await proc.wait()
        if result:
            raise SystemExit(result)
    finally:
        await first.stop()
        await second.stop()
    assert completed == 2
    first.verify()
    second.verify()
    assert first.logins >= 2
    assert second.connections >= 2 and second.logins == 0, (second.connections, second.logins)
    assert (trust.read_bytes(), trust.stat().st_mtime_ns) == expected
    print("PASS both SFTP roots intact, replacement connections", second.connections, "logins 0")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--skip-build", action="store_true")
    parser.add_argument("--sanitize", choices=("thread", "address"))
    args = parser.parse_args()
    with watching():
        base = Path(tempfile.mkdtemp(prefix="mountly-ssh-rotation-"))
        try:
            asyncio.run(exercise(base, args))
        except BaseException:
            print("Kept isolated SFTP lab for diagnosis:", base, flush=True)
            raise
        else:
            for folder, children, _ in os.walk(base):
                if os.path.ismount(folder):
                    raise RuntimeError(f"Still mounted: {folder}")
            shutil.rmtree(base)
