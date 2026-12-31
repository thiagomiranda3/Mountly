"""Interrupt a real SFTP read while four local-disk clients wait on the same batch."""
import argparse
import asyncio
import os
from pathlib import Path
import tempfile

import asyncssh

from network_benchmark import SSH
from test_resources import watching

MIB = 1 << 20
SMALL = (1, 1024, 2048, 4095, 4096, 4097, 8192, 16384, 16385, 29999, 30000, 30001,
         32767, 32768, 32769, 131072, 4096, 16384)
LIMITS = dict(empty=0, short=17, last=8 * MIB - 1, drop=3 * MIB, fragment=2 * MIB + 17,
              reset=2 * MIB, cancel=2 * MIB)


class Files(asyncssh.SFTPServer):
    def __init__(self, chan, base, events):
        super().__init__(chan, chroot=str(base / "root"))
        self.base, self.events = base, events
        self.opened = {}

    def open(self, path, pflags, attrs):
        if pflags != asyncssh.FXF_READ:
            raise asyncssh.SFTPPermissionDenied("Expected a read")
        file = super().open(path, pflags, attrs)
        case = Path(os.fsdecode(file.name)).stem
        if case in ("small", "dense"):
            record = dict(sent=0)
            self.events[case].append(record)
            self.opened[file] = (case, record)
        elif case in LIMITS:
            fresh = (self.base / f"{case}.fresh").exists()
            record = dict(fresh=fresh, fault=False, sent=0)
            self.events[case].append(record)
            self.opened[file] = (case, record)
        return file

    def close(self, file):
        self.opened.pop(file, None)
        return super().close(file)

    async def read(self, file, offset, size):
        if file not in self.opened:
            return super().read(file, offset, size)
        case, record = self.opened[file]
        if case in ("small", "dense"):
            record.setdefault("first", offset)
            data = super().read(file, offset, size)
            record["sent"] += len(data)
            return data
        if not record["fresh"]:
            limit = LIMITS[case]
            if case == "fragment":
                # Shorten a single intermediate reply. The file is still
                # complete and any subsequent offset can be read normally.
                if not record["fault"] and offset < limit < offset + size:
                    size = limit - offset
                    record["fault"] = True
            elif offset < limit:
                if case in ("short", "last", "drop"):
                    size = min(size, limit - offset)
            else:
                record["fault"] = True
                if case in ("empty", "short", "last"):
                    return b""
                if case == "drop":
                    self.connection.abort()
                    raise asyncssh.SFTPFailure("Interrupted read")
                release = self.base / f"{case}.release"
                if not release.exists():
                    (self.base / f"{case}.held").touch()
                    for _ in range(1500):
                        if release.exists():
                            break
                        await asyncio.sleep(.005)
                    else:
                        raise asyncssh.SFTPFailure("Timed out waiting for fixture control")
        data = super().read(file, offset, size)
        record["sent"] += len(data)
        return data


async def run(base, args):
    root = base / "root"
    root.mkdir()
    (root / "other.bin").write_bytes(bytes([254]) * MIB)
    for case in (*LIMITS, "dense"):
        with (root / f"{case}.bin").open("xb") as output:
            for index in range(16 if case == "dense" else 8):
                output.write(bytes([index]) * MIB)
    (root / "small.bin").write_bytes(bytes((i ^ (i >> 8) ^ (i >> 16)) & 255 for i in range(MIB)))
    events = {case: [] for case in (*LIMITS, "small", "dense")}
    key = asyncssh.generate_private_key("ssh-ed25519")
    host = "127.0.0.1"
    async with await asyncssh.create_server(
        SSH, host, 0, server_host_keys=[key],
        sftp_factory=lambda channel: Files(channel, base, events),
    ) as server:
        port = server.get_port()
        (base / "known").write_bytes(f"[{host}]:{port} ".encode() + key.export_public_key())
        env = dict(os.environ, MOUNTLY_SFTP_RANGES=str(base), MOUNTLY_SFTP_RANGE_PORT=str(port),
                   MOUNTLY_SFTP_RANGE_LENGTHS=",".join(map(str, SMALL)))
        command = ["swift", "test", "--filter", "sftpBatchFailures"]
        if args.skip_build:
            command.append("--skip-build")
        if args.sanitize:
            command += ["--sanitize", args.sanitize]
        proc = await asyncio.create_subprocess_exec(*command, env=env)
        result = await proc.wait()
        if result:
            for case, records in events.items():
                print("Observed SFTP opens", case, records, flush=True)
            raise SystemExit(result)
    dense = events.pop("dense")
    if [row.get("first") for row in dense] != [0, 8 * MIB] or any(row["sent"] < 8 * MIB for row in dense):
        raise RuntimeError(f"Expected two complete adjacent SFTP transfers, got {dense}")
    print("PASS SFTP origin dense, two opens", dense)
    reads = [row["sent"] for row in events.pop("small")]
    if len(reads) != len(SMALL) or any(n < expected for n, expected in zip(reads, SMALL)):
        raise RuntimeError(f"Unexpected short-read coverage {reads}")
    overhead = [n - expected for n, expected in zip(reads, SMALL)]
    print("SFTP small read excess", overhead)
    # The two probes after the larger ranges read the middle and the suffix.
    # Reject a regression to the default 60,000 extra bytes per 16 KiB read.
    if any(extra > 4096 for length, extra in zip(SMALL, overhead) if length <= 30000):
        raise RuntimeError("SFTP served too far past a small request")
    if overhead[-1] or any(excess > 16384 for size, excess in zip(SMALL, overhead)
                           if 30000 < size <= 32768):
        raise RuntimeError("Excess SFTP traffic near the range boundary")
    for case, records in events.items():
        if len(records) != 2:
            raise RuntimeError(f"{case}: expected one initial and one independent open, got {len(records)}")
        original, recovery = records
        if original["fresh"] or not original["fault"]:
            raise RuntimeError(f"{case}: fault missing")
        expected = 8 * MIB if case == "cancel" else LIMITS[case]
        if case not in ("reset", "fragment") and original["sent"] != expected:
            raise RuntimeError(f"{case}: expected {expected} bytes, got {original['sent']}")
        if recovery != dict(fresh=True, fault=False, sent=8 * MIB):
            raise RuntimeError(f"{case}: missing fresh, complete read")
        print("PASS SFTP origin", case, "first", original["sent"], "fresh", recovery["sent"])


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--skip-build", action="store_true")
    parser.add_argument("--sanitize", choices=["thread", "address"])
    args = parser.parse_args()
    with watching(), tempfile.TemporaryDirectory() as directory:
        asyncio.run(run(Path(directory), args))
