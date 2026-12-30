"""Check copies, protected moves and competing writers on a disposable DAV volume."""

import argparse
from collections import Counter
import errno
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import tempfile
import time
import threading
from urllib.parse import unquote, urlsplit

from dav_write_lab import running, WsgiDAVApp
from fixture_protocols import quoted_validators
from finder_failures import entries
from large_copy import BLOCK, block, verify

NAME = "sample.bin"
LENGTH = 8 * BLOCK + 113
GUARD = "Reference.txt"
TAG = b"Other writer's new bytes"
RETAINED = re.compile(r"Mountly-Trash-[0-9A-F-]{36}-sample\.bin")
CASES = ("copy", "option", "move", "delete", "race", "same", "lost")


def change(item, same):
    before = item.stat()
    with item.open("r+b") as f:
        f.seek(3 * BLOCK + 151)
        f.write(TAG)
        f.flush()
        os.fsync(f.fileno())
    if same:
        os.utime(item, ns=(before.st_atime_ns, before.st_mtime_ns))
    else:
        os.utime(item, ns=(before.st_atime_ns, before.st_mtime_ns + 5_000_000_000))


def fresh_copy(source, destination):
    with source.open("rb") as reader, destination.open("xb") as writer:
        shutil.copyfileobj(reader, writer, length=BLOCK)
    received = destination.stat().st_size
    if received != LENGTH:
        raise RuntimeError(f"Native read returned {received} bytes, expected {LENGTH}")
    verify(destination, LENGTH)


def probe(root, point, case):
    if (
        point.parent != root
        or not re.fullmatch("Review-[A-F0-9]{8}", point.name)
        or point.is_symlink()
        or not point.is_mount()
    ):
        raise RuntimeError("Not the disposable network volume")
    item = point / NAME
    if not stat.S_ISREG(item.lstat().st_mode) or item.stat().st_size != LENGTH:
        raise RuntimeError("Missing generated file")
    if case != "delete":
        fresh_copy(item, root / "Cold" / NAME)
    if case in ("race", "same"):
        change(root / "server" / NAME, case == "same")
    if case in ("copy", "option"):
        return
    try:
        item.unlink()
    except OSError as error:
        if case not in ("race", "same", "lost") or error.errno not in (
            errno.EACCES,
            errno.EPERM,
            errno.EIO,
            errno.ENOENT,
            errno.ESTALE,
            errno.EBUSY,
            errno.EINVAL,
        ):
            raise
        print("Source removal refused or uncertain", errno.errorcode[error.errno], flush=True)
    else:
        if case in ("race", "same"):
            raise RuntimeError("The newer remote version was removed")


def inspect(root, case, moves, errors):
    remote = root / "server"
    items = entries(root / "Cold")
    events = (root / "events").read_text()
    names = sorted(p.name for p in remote.iterdir())
    print("Observed", case, "target", items, "source", names, "events", events, "moves", len(moves))
    assert not errors, errors
    assert (remote / GUARD).read_bytes() == root.name.encode()
    if case == "delete":
        assert not items
    else:
        assert len(items) == 1 and items[0][:2] == (NAME, LENGTH)
        verify(root / "Cold" / NAME, LENGTH)
    if case in ("move", "delete", "lost"):
        assert len(moves) == 1 and names == sorted([GUARD, moves[0]])
        assert events == ("intent,review" if case == "lost" else "intent,retained"), events
        verify(remote / moves[0], LENGTH)
    else:
        assert not moves and names == sorted([GUARD, NAME])
        if case in ("race", "same"):
            assert events == "intent,review", events
            original = remote / NAME
            assert original.stat().st_size == LENGTH
            with original.open("rb") as f:
                for pos in range(0, LENGTH, BLOCK):
                    expected = bytearray(block(pos // BLOCK)[: LENGTH - pos])
                    if pos == 3 * BLOCK:
                        expected[151 : 151 + len(TAG)] = TAG
                    assert f.read(BLOCK) == expected, pos
        else:
            assert events == ""
            verify(remote / NAME, LENGTH)
    print("PASS independent network drag", case, flush=True)


def hold_download(response, paused):
    # Keep the initial GET in flight while the OS reads the first MiB.
    # A WebDAVFS fixed-width read of the final 113 bytes must not
    # become a full MiB. Other requests, including ranges, stay live.
    delivered = 0
    try:
        for chunk in response:
            yield chunk
            delivered += len(chunk)
            if not paused.is_set() and BLOCK <= delivered < LENGTH - BLOCK:
                paused.set()
                time.sleep(0.45)
    finally:
        if hasattr(response, "close"):
            response.close()


def exercise(root, case, automatic, skip, thread, slow=False):
    remote = root / "server"
    remote.mkdir(mode=0o700)
    (remote / GUARD).write_bytes(root.name.encode())
    with (remote / NAME).open("xb") as file:
        for pos in range(0, LENGTH, BLOCK):
            file.write(block(pos // BLOCK)[: LENGTH - pos])
    target = root / "Cold"
    target.mkdir(mode=0o700)
    app = WsgiDAVApp(
        {
            "provider_mapping": {"/": str(remote)},
            "simple_dc": {"user_mapping": {"*": True}},
            "http_authenticator": {"domain_controller": None},
            "verbose": 0,
        }
    )
    moves, errors = [], []
    calls = Counter()
    paused = threading.Event()

    def service(env, respond):
        method, path = env["REQUEST_METHOD"], env["PATH_INFO"]
        calls[method] += 1
        if method == "PROPFIND":
            return quoted_validators(app, env, respond)
        if method == "MOVE":
            destination = unquote(urlsplit(env.get("HTTP_DESTINATION", "")).path)
            if (
                path != "/" + NAME
                or not destination.startswith("/")
                or not RETAINED.fullmatch(destination[1:])
                or env.get("HTTP_OVERWRITE") != "F"
                or not env.get("HTTP_IF_MATCH", "").startswith('"')
                or moves
            ):
                errors.append((method, path, "invalid or repeated MOVE"))
            else:
                moves.append(destination[1:])
                if case == "lost":
                    # Simulate losing the acknowledgement after the origin
                    # has already committed the only permitted mutation.
                    result = app(env, lambda *_: None)
                    try:
                        list(result)
                    finally:
                        if hasattr(result, "close"):
                            result.close()
                    respond("502 Bad Gateway", [("Content-Length", "0")])
                    return [b""]
        elif method not in ("GET", "HEAD", "OPTIONS"):
            errors.append((method, path))
        if errors:
            respond("403 Forbidden", [("Content-Length", "0")])
            return [b""]
        response = app(env, respond)
        if (
            slow
            and method == "GET"
            and path == "/" + NAME
            and env.get("HTTP_RANGE") == f"bytes=65536-{LENGTH-1}"
            and not paused.is_set()
        ):
            return hold_download(response, paused)
        return response

    with running(service) as port:
        env = dict(os.environ, MOUNTLY_DRAG_ROOT=str(root), MOUNTLY_DRAG_PORT=str(port))
        command = ["swift", "test", "--filter", "finderMoveTrial"]
        if thread:
            command.extend(["--sanitize", "thread", "--scratch-path", ".build/tsan-rc"])
        if skip:
            command.append("--skip-build")
        process = subprocess.Popen(command, env=env)
        ready, finish = root / "source", root / "finish"
        started = time.monotonic()
        try:
            known = False
            while process.poll() is None:
                if ready.is_file() and not known:
                    known = True
                    point = Path(ready.read_text())
                    print("SOURCE", point, "TARGET", target, "STOP", finish, flush=True)
                    if automatic:
                        probe(root, point, case)
                        finish.touch(exist_ok=False)
                if time.monotonic() - started > 750:
                    raise RuntimeError("Timed out")
                time.sleep(0.2)
            if process.returncode or not known or not finish.is_file() or point.is_mount():
                raise RuntimeError("Volume did not complete its trial")
        finally:
            if process.poll() is None:
                finish.touch(exist_ok=True)
                process.wait(timeout=60)
            print("DAV", dict(calls), "moves", moves, "refused", errors, flush=True)
    if slow:
        assert paused.is_set(), "The initial transfer was not delayed"
        print("Verified delayed download", LENGTH, "bytes with a 113-byte tail", flush=True)
    inspect(root, case, moves, errors)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("case", choices=CASES)
    parser.add_argument(
        "--probe", action="store_true", help="use the filesystem API instead of Finder"
    )
    parser.add_argument("--skip-build", action="store_true")
    parser.add_argument("--thread", action="store_true")
    parser.add_argument("--slow", action="store_true", help="stall a full GET after its first MiB")
    args = parser.parse_args()
    if args.slow and (not args.probe or args.case == "delete"):
        parser.error("--slow requires an automated copy or move")
    if not args.probe and args.case in ("race", "same"):
        parser.error("the competing writer requires --probe")
    if args.probe and args.case == "option":
        parser.error("option requires an actual drag in Finder")
    root = Path(tempfile.mkdtemp(prefix="mountly-finder-", dir="/private/tmp"))
    print("FIXTURE", root, args.case, flush=True)
    try:
        exercise(root, args.case, args.probe, args.skip_build, args.thread, args.slow)
        known = {"Cold", "server", "source", "finish", "events", ".DS_Store"}
        if any(p.name not in known or p.is_mount() or p.is_symlink() for p in root.iterdir()):
            raise RuntimeError("Unexpected fixture entries")
        shutil.rmtree(root)
    except BaseException:
        print("Preserving trial for inspection", root, flush=True)
        raise


if __name__ == "__main__":
    main()
