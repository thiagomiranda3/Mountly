"""Stop a disposable Swift sender after commit. Compare again in new processes."""
import argparse
import errno
import os
from pathlib import Path
import subprocess
import tempfile
import threading
import uuid

import dropbox_copy_lab as box
import google_drive_copy_lab as drive
import onedrive_copy_lab as graph
from cloud_copy_lab import CALLS, ERRORS, CopyServer


def trial(service, blocked, cmd, full=None):
    google = service == "drive"
    parts = service == "dropbox-session"
    dropbox = service == "dropbox" or parts
    if dropbox:
        protocol, handler, mode = box, box.CopyService, "partreopen" if parts else "relaunch"
        server_type, local, counts, errors, last = box.Server, box.DATA, box.COUNTS, box.ERRORS, "upload"
    else:
        protocol, handler, mode = (drive, drive.Drive, "pending") if google else (graph, graph.Graph, "corrupt")
        server_type, local, counts, errors, last = CopyServer, protocol.LOCAL, CALLS, ERRORS, "last"
    counts.clear()
    errors.clear()
    protocol.CREATED.clear()
    if google:
        drive.DIGESTS.clear()
        drive.PENDING.clear()

    with tempfile.TemporaryDirectory() as temp, server_type(("127.0.0.1", 0), handler) as server:
        root = Path(temp)
        original = root / "original"
        if parts:
            assert not blocked and not full
            session = box.SessionFile(mode, 151 << 20)
            server.sessions = {mode: session}
            session.make_original(original)
        else:
            original.write_bytes(local)
        connection = str(uuid.uuid4()).upper()
        records = root / "records"
        server.connection_ms = 0
        server.signals = root
        server.lab = None
        server.stop_after_commit = mode
        server_thread = threading.Thread(target=server.serve_forever, daemon=True)
        server_thread.start()

        def run(stage, message, *, crash=False):
            env = dict(os.environ, MOUNTLY_CLOUD_ATTEMPT_RESTART="1", MOUNTLY_CLOUD_ATTEMPT_STAGE=stage,
                       MOUNTLY_CLOUD_ATTEMPT_SERVICE=service, MOUNTLY_CLOUD_ATTEMPT_PORT=str(server.server_port),
                       MOUNTLY_CLOUD_ATTEMPT_CONNECTION=connection, MOUNTLY_CLOUD_ATTEMPT_ROOT=temp)
            env.pop("MOUNTLY_CLOUD_ATTEMPT_FULL_VOLUME", None)
            if full:
                env["MOUNTLY_CLOUD_ATTEMPT_FULL_VOLUME"] = str(full)
            result = subprocess.run(cmd, env=env, timeout=90, text=True, stdout=subprocess.PIPE,
                                    stderr=subprocess.STDOUT)
            if (result.returncode != 0) != crash or message not in result.stdout:
                raise RuntimeError((service, stage, result.returncode, result.stdout[-2200:]))
            assert not errors, errors[:2]

        try:
            if blocked:
                records.write_bytes(b"preserve")
                run("blocked", "PASS cloud record unavailable before final request")
                assert records.read_bytes() == b"preserve"
                assert not protocol.CREATED and counts[mode, last] == 0
                if not dropbox:
                    assert counts[mode, "accepted"] == protocol.PART
                assert original.read_bytes() == local
                print("PASS", service, "refused final request", "full image" if full else "occupied path")
                return
            run("send", "CLOUD_COPY_COMMITTED_EXIT", crash=True)
            assert counts[mode, "cancelled"] == 1 and counts[mode, last] == 1
            if parts:
                session.check_original(original)
                assert session.offset == session.count
            else:
                assert protocol.CREATED == {mode: local}
                assert original.read_bytes() == local
            [folder] = (records / connection).iterdir()
            receipt = folder / "attempt.plist"
            saved = receipt.read_bytes()
            assert 0 < len(saved) <= 16 << 10
            assert {p.name for p in folder.iterdir()} == {"writer.lock", "attempt.plist"}
            if parts:
                assert session.session.encode() not in saved and b"sample-partreopen" not in saved
            changed = b"Z" if parts else b"Z" * len(local)
            original.write_bytes(changed)
            for case in ("matching", "different"):
                if parts and case == "different":
                    session.change_first_byte()
                elif dropbox and case == "different":
                    box.CREATED[mode] = bytes([local[0] ^ 1]) + local[1:]
                    box.READ_REVS[mode] += "e"
                run(case, "PASS recovered cloud attempt " + case)
                assert receipt.read_bytes() == saved
                assert original.read_bytes() == changed
            assert sum(n for (_, key), n in counts.items() if key == last) == 1
            if dropbox:
                assert counts[mode, "grant"] == 1 and counts["reader", "renew"] == 2
                if parts:
                    assert counts[mode, "start"] == 1 and counts[mode, "append"] == 9
                    assert counts[mode, "metadata"] == 5 and counts[mode, "readback"] == 1
                else:
                    assert counts[mode, "compareMeta"] == 3 and counts[mode, "compareRead"] == 1
                    assert protocol.CREATED[mode] != local
            else:
                assert counts["check-same", "read"] == 1
                assert counts["check-different" if google else "check-other", "read"] == 1
                assert sum(n for (_, key), n in counts.items() if key == "create") == 1
                assert sum(n for (_, key), n in counts.items() if key == "reserve") == int(google)
                assert protocol.CREATED[mode] == local

            with receipt.open("r+b") as output:
                output.write(bytes([saved[0] ^ 1]))
            before = counts.copy()
            run("damaged", "PASS damaged cloud attempt refused")
            assert counts == before
            print("PASS", service, "exit after commit, changed source, match, mismatch,",
                  "corruption without traffic, one final request,", len(saved), "bytes in record")
        finally:
            server.shutdown()
            server_thread.join()
            if errors:
                raise RuntimeError(errors[:2])


def full_volume(cmd):
    from lab_image import LabImage, check, identity
    root = Path(tempfile.mkdtemp(prefix="mountly-cloud-full-")).resolve()
    image = LabImage(root / "test.dmg", 48, "MountlyCopySpace")
    point = root / "volume"
    try:
        with image.attached(point):
            device = point.stat().st_dev
            check(device != root.stat().st_dev and point.is_mount(), "Missing tiny test volume")
            stats = os.statvfs(point)
            check(stats.f_blocks * stats.f_frsize <= image.size, "Unexpected test capacity")
            with (point / "filler").open("xb", buffering=0) as output:
                check(os.fstat(output.fileno()).st_dev == device, "Wrong test volume")
                exhausted = False
                for size in (1 << 20, 1 << 15, 4096, 512):
                    data = b"X" * size
                    exhausted = False
                    while output.tell() < image.size:
                        try:
                            check(output.write(data) > 0, "No progress on tiny fixture")
                        except OSError as error:
                            if error.errno != errno.ENOSPC:
                                raise
                            exhausted = True
                            break
                check(exhausted, "Expected ENOSPC on tiny fixture")
                for service in ("drive", "onedrive", "dropbox"):
                    check(point.stat().st_dev == device and point.is_mount(), "Volume changed")
                    trial(service, True, cmd, full=point)
    finally:
        check(not point.is_mount() and identity(image.path) == image.file_id,
              "Preserve unexpected volume for inspection")
        if point.exists():
            point.rmdir()
        image.path.unlink()
        root.rmdir()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--skip-build", action="store_true")
    parser.add_argument("--full-volume", action="store_true")
    args = parser.parse_args()
    if not __debug__:
        raise RuntimeError("Use assertions in the test fixture")
    if not args.skip_build:
        subprocess.run(["swift", "test", "--filter", "cloudCopyRecord"], check=True)
    cmd = ["swift", "test", "--skip-build", "--filter", "cloudCopyRestartLab"]
    for service in ("drive", "onedrive", "dropbox"):
        trial(service, True, cmd)
        trial(service, False, cmd)
    trial("dropbox-session", False, cmd)
    if args.full_volume:
        from test_resources import watching
        with watching():
            full_volume(cmd)


if __name__ == "__main__":
    main()
