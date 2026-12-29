"""Use an isolated loopback SFTP service and count requests during the idle test."""

import asyncio, hashlib, os, sys, tempfile, time
from pathlib import Path
import asyncssh


class SSH(asyncssh.SSHServer):
    # Independent evidence from the loopback server. Keep only the
    # monotonic lifetime of each transport, never paths or credentials.
    spans = []

    def connection_made(self, conn):
        self.span = [time.clock_gettime_ns(time.CLOCK_MONOTONIC_RAW), None]
        SSH.spans.append(self.span)

    def connection_lost(self, exc):
        self.span[1] = time.clock_gettime_ns(time.CLOCK_MONOTONIC_RAW)

    def password_auth_supported(self):
        return True

    def validate_password(self, user, password):
        return user == "fixture" and password == "fixture-only"


class SFTP(asyncssh.SFTPServer):
    opens = 0
    delay = 0
    tracing = False
    traces = []

    async def open(self, path, pflags, attrs):
        SFTP.opens += 1
        if self.tracing:
            started = time.clock_gettime_ns(time.CLOCK_MONOTONIC_RAW)
        if SFTP.delay:
            await asyncio.sleep(SFTP.delay)
        handle = super().open(path, pflags, attrs)
        if self.tracing and path.rsplit(b"/", 1)[-1] == b"Fixture.bin":
            if not hasattr(self, "ranges"):
                self.ranges = {}
            self.ranges[handle] = spans = []
            SFTP.traces.append((started, spans))
        return handle

    def close(self, file_obj):
        if self.tracing and hasattr(self, "ranges"):
            self.ranges.pop(file_obj, None)
        return super().close(file_obj)

    def read(self, file_obj, offset, size):
        data = super().read(file_obj, offset, size)
        if not self.tracing:
            print(time.strftime("%H:%M:%S"), "file read", offset, size, flush=True)
        elif data and hasattr(self, "ranges") and file_obj in self.ranges:
            # Retain contiguous intervals, never payloads or filenames.
            spans = self.ranges[file_obj]
            end = offset + len(data)
            if spans and spans[-1][1] == offset:
                spans[-1] = (spans[-1][0], end)
            else:
                spans.append((offset, end))
        return data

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
            env.pop("MOUNTLY_BENCH_S3_PORT", None)
            env.pop("MOUNTLY_BENCH_DIGEST", None)
            editing = os.environ.get("MOUNTLY_EDIT_SMOKE") == "1"
            delay = int(env.get("MOUNTLY_BENCH_OPEN_MS", "0"))
            if not 0 <= delay <= 1000 or (delay and not env.get("MOUNTLY_BENCH_READ_MIB")):
                raise ValueError("Use 0...1000 ms with a read fixture")
            SFTP.delay = delay / 1000
            if mib := os.environ.get("MOUNTLY_BENCH_READ_MIB"):
                if (not 1 <= int(mib) <= 1024 or editing or env.get("MOUNTLY_BENCH_EDIT") == "1"
                        or any(n != "1" for n in env["MOUNTLY_BENCH_COUNTS"].split(","))):
                    raise ValueError("Use 1...1024 MiB with one read-only volume per cycle")
                SFTP.tracing = True
                digest = hashlib.sha256()
                with (root / "Fixture.bin").open("xb") as f:
                    for i in range(int(mib)):
                        chunk = i.to_bytes(4, "little") * (1 << 18)
                        digest.update(chunk)
                        f.write(chunk)
                env["MOUNTLY_BENCH_DIGEST"] = digest.hexdigest()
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
            if not result and not editing and env.get("MOUNTLY_BENCH_REQUIRE_RELEASED") == "1":
                from idle_report import require_released
                require_released("SSH", env, SSH.spans)
            if not result and mib:
                from idle_report import bench_log, read_coverage
                rows = read_coverage(bench_log(env), SFTP.traces, int(mib) << 20)
                if len(rows) != len(env["MOUNTLY_BENCH_COUNTS"].split(",")) or len(SFTP.traces) != SFTP.opens:
                    raise RuntimeError("Unexpected SFTP open or missing trial")
                for i, (opens, served, repeated, delivered) in enumerate(rows, 1):
                    print("SSH_READ", i, "opens", opens, "served", served,
                          "repeated", repeated, "received", delivered, flush=True)
                print("SSH_TOTAL", "opens", SFTP.opens, "delay_ms", delay,
                      "connections", len(SSH.spans), flush=True)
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
