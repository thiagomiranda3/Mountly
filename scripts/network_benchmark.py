"""Use an isolated loopback SFTP service and count requests during the idle test."""

import asyncio, os, sys, tempfile, time
from pathlib import Path
import asyncssh


class SSH(asyncssh.SSHServer):
    def password_auth_supported(self):
        return True

    def validate_password(self, user, password):
        return user == "fixture" and password == "fixture-only"


class SFTP(asyncssh.SFTPServer):
    def read(self, file_obj, offset, size):
        print(time.strftime("%H:%M:%S"), "file read", offset, size, flush=True)
        return super().read(file_obj, offset, size)

    def scandir(self, path):
        print(time.strftime("%H:%M:%S"), "scandir", flush=True)
        return super().scandir(path)


async def main():
    with tempfile.TemporaryDirectory() as folder:
        base = Path(folder)
        root = base / "root"
        root.mkdir()
        (root / "Hello.txt").write_text("Mountly network test")
        key = asyncssh.generate_private_key("ssh-ed25519")
        host = "127.0.0.1"
        async with await asyncssh.create_server(
            SSH,
            host,
            0,
            server_host_keys=[key],
            sftp_factory=lambda chan: SFTP(chan, chroot=str(root)),
        ) as server:
            port = server.get_port()
            known = base / "known"
            known.write_text(f"[{host}]:{port} " + key.export_public_key().decode())
            env = dict(
                os.environ, MOUNTLY_BENCH_SFTP=str(port), MOUNTLY_TEST_HOSTS=str(known)
            )
            env.setdefault("MOUNTLY_BENCH_COUNTS", "1")
            editing = os.environ.get("MOUNTLY_EDIT_SMOKE") == "1"
            editor = os.environ.get("MOUNTLY_EDITOR_SMOKE") == "1"
            flag = base / "disconnect"
            trigger = base / "editor"
            if editor:
                assert editing
                env["MOUNTLY_EDITOR_TRIGGER"] = str(trigger)
                (root / "Document.docx").write_bytes(b"original")
            if editing:
                (root / "Untouched.bin").write_bytes(bytes([42]) * (1 << 20))
                env["MOUNTLY_STOP_TEST_SERVER"] = str(flag)
            proc = await asyncio.create_subprocess_exec(
                "scripts/smoke.sh" if editing else "scripts/benchmark.sh",
                *sys.argv[1:],
                env=env,
            )
            if editing:
                while proc.returncode is None and not flag.exists():
                    if editor and trigger.exists():
                        with (root / "~$cument.docx").open("xb") as stream:
                            stream.write(b"independent owner")
                        trigger.unlink()
                    await asyncio.sleep(0.05)
                if flag.exists():
                    server.close()
                    await server.wait_closed()
                    flag.unlink()
            result = await proc.wait()
            if editor and not result:
                assert (root / "Document.docx").read_bytes() == b"original"
                assert (root / "~$cument.docx").read_bytes() == b"independent owner"
                assert [f.read_bytes() for f in root.glob("Mountly-recovered-*.docx")] == [b"my edit!"]
                assert not list(root.glob("Mountly-backup-*"))
                print("PASS original, untouched editor marker and single independent copy", flush=True)
                return result
            if editing and not result:
                assert (root / "Hello.txt").read_bytes() == b"updated locally"
                assert not (root / "Draft.txt").exists()
                assert not (root / "Only-local.txt").exists()
                if os.environ.get("MOUNTLY_PROGRESS_TEST") == "1" and not os.environ.get("MOUNTLY_AUTO_SMOKE"):
                    assert (root / "Progress.bin").read_bytes() == bytes([74]) * (2 << 20)
                if os.environ.get("MOUNTLY_AUTO_SMOKE"):
                    assert not list(root.glob("Batch-*.txt"))
                    assert (root / "New.txt").read_bytes() == b"new file"
                    backups = sorted(
                        x.read_bytes() for x in root.glob("Mountly-backup-*")
                    )
                    assert backups == [
                        b"Mountly network test",
                        b"last version",
                    ], backups
                    for name in [
                        ".hidden",
                        "Paused.txt",
                        "Transient.txt",
                        "empty.txt",
                        "temporary.tmp",
                        "Disconnect.txt",
                    ]:
                        assert not (root / name).exists()
            return result


if __name__ == "__main__":
    from test_resources import watching

    with watching():
        raise SystemExit(asyncio.run(main()))
