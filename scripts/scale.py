"""SFTP fixture, isolated from existing accounts. No file data is allocated for the 100 GiB object."""

import asyncio, asyncssh, os, sys, tempfile, time
from pathlib import Path


class Server(asyncssh.SSHServer):
    def public_key_auth_supported(self):
        return True

    def validate_public_key(self, user, key):
        return user == "fixture" and key == self.test_key


class Dataset(asyncssh.SFTPServer):
    def read(self, file_obj, offset, size):
        if os.getenv("MOUNTLY_FAST_TEST") and "streaming" in str(file_obj.name):
            if not hasattr(self, "reads"):
                self.reads = {}
            original = self.reads.get(file_obj, (offset, 0))
            self.reads[file_obj] = (original[0], original[1] + size)
        return super().read(file_obj, offset, size)

    def close(self, file_obj):
        entry = getattr(self, "reads", {}).pop(file_obj, None)
        if entry:
            print("server read", *entry, flush=True)
        return super().close(file_obj)

    # Avoid 200,000 calls to system account lookup services.
    def format_user(self, uid):
        return "fixture"

    def format_group(self, gid):
        return "fixture"

    async def open(self, path, pflags, attrs):
        delay = int(os.environ.get("MOUNTLY_OPEN_MS", "0"))
        if delay:
            await asyncio.sleep(delay / 1000)
        return super().open(path, pflags, attrs)

    async def scandir(self, path):
        if path.rstrip(b"/").endswith(b"many"):
            for i in range(100_000):
                yield asyncssh.SFTPName(
                    filename=f"file-{i:06d}.txt".encode(),
                    attrs=asyncssh.SFTPAttrs(
                        size=42,
                        uid=100,
                        gid=100,
                        permissions=0o100644,
                        atime=1730000000,
                        mtime=1730000000,
                    ),
                )
        else:
            async for item in super().scandir(path):
                yield item


async def main():
    with tempfile.TemporaryDirectory() as tmp:
        base = Path(tmp)
        root = base / "root"
        root.mkdir()
        (root / "many").mkdir()
        for name in ["file-000000.txt", "file-099999.txt"]:
            (root / "many" / name).write_bytes(b"x" * 42)
        with (root / "large").open("wb") as f:
            f.truncate(100 << 30)
            f.seek(50 << 30)
            f.write(b"X")
        with (root / "stream").open("wb") as f:
            f.truncate(128 << 20)
            for offset, marker in [
                (0, b"A"),
                (64 << 20, b"B"),
                ((128 << 20) - 1, b"C"),
            ]:
                f.seek(offset)
                f.write(marker)
        (root / "streaming").mkdir()
        (root / "streaming" / "stream").hardlink_to(root / "stream")
        (root / "streaming" / "large").hardlink_to(root / "large")
        host = "127.0.0.1"
        server_key = asyncssh.generate_private_key("ssh-ed25519")
        client_key = asyncssh.generate_private_key("ssh-ed25519")
        Server.test_key = client_key.convert_to_public()
        client = base / "testkey"
        client_key.write_private_key(client)
        client.chmod(0o600)
        async with await asyncssh.create_server(
            Server,
            host,
            0,
            server_host_keys=[server_key],
            sftp_factory=lambda chan: Dataset(chan, chroot=str(root)),
        ) as ssh:
            port = ssh.get_port()
            known = base / "known_hosts"
            known.write_text(
                f"[{host}]:{port} " + server_key.export_public_key().decode()
            )
            env = dict(
                os.environ,
                MOUNTLY_SCALE_PORT=str(port),
                MOUNTLY_TEST_HOSTS=str(known),
                MOUNTLY_TEST_KEY=str(client),
            )
            swift = await asyncio.create_subprocess_exec(
                "swift", "test", "-c", "release", "--filter", "scaleSFTP", env=env
            )
            if result := await swift.wait():
                return result
            if len(sys.argv) > 1:
                env = dict(
                    PATH=os.environ["PATH"],
                    HOME=str(base),
                    RCLONE_CONFIG="/dev/null",
                    RCLONE_SFTP_HOST=host,
                    RCLONE_SFTP_PORT=str(port),
                    RCLONE_SFTP_USER="fixture",
                    RCLONE_SFTP_KEY_FILE=str(client),
                    RCLONE_SFTP_KNOWN_HOSTS_FILE=str(known),
                    RCLONE_SFTP_DISABLE_HASHCHECK="true",
                    RCLONE_SFTP_SHELL_TYPE="none",
                )
                for args in [["cat", ":sftp:/stream"], ["lsf", ":sftp:/many"]]:
                    start = time.perf_counter()
                    p = await asyncio.create_subprocess_exec(
                        sys.argv[1], *args, env=env, stdout=asyncio.subprocess.DEVNULL
                    )
                    if result := await p.wait():
                        return result
                    print(
                        "rclone",
                        args[0],
                        round(time.perf_counter() - start, 3),
                        "seconds",
                    )
    return 0


raise SystemExit(asyncio.run(main()))
