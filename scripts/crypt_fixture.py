#!/usr/bin/env python3
"""Exercise the rclone crypt reader using a private temporary local backend only."""
import argparse
from contextlib import nullcontext
import hashlib
import os
from pathlib import Path
import secrets
import shutil
import subprocess
import tempfile

from test_resources import watching


def digest(path):
    result = hashlib.sha256()
    with path.open("rb") as source:
        for block in iter(lambda: source.read(1 << 20), b""):
            result.update(block)
    return result.digest()


def exercise(base, mount, mib, window, method, skip_build):
    rclone = Path(os.environ.get("MOUNTLY_RCLONE", ".build/tools/rclone")).resolve(strict=True)
    config = base / "isolated.conf"
    config.touch(mode=0o600, exist_ok=False)
    remote = base / "encrypted"
    remote.mkdir(mode=0o700)

    def run(*args, data=None):
        return subprocess.run(
            [rclone, "--config", config, "--ask-password=false", *args],
            env={"HOME": str(base), "PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"},
            input=data, stdout=subprocess.PIPE, check=True, timeout=60).stdout

    token = run("obscure", "-", data=secrets.token_urlsafe(40).encode()).decode().strip()
    config.write_text(
        f"[vault]\ntype = crypt\nremote = {remote}\nfilename_encryption = standard\n"
        f"directory_name_encryption = true\npassword = {token}\n\n"
        "[wrong]\ntype = local\n", encoding="utf8")
    source = base / "source"
    with source.open("xb") as out:
        for _ in range(mib):
            out.write(os.urandom(1 << 20))
        out.write(os.urandom(137))
    expected = digest(source)
    target = "vault:Café/Água.bin"
    run("copyto", source, target)
    (base / "empty").touch()
    run("copyto", base / "empty", "vault:empty")

    def contents():
        return {p.relative_to(remote): digest(p)
                for p in remote.rglob("*") if p.is_file()}

    before = contents()
    assert len(before) == 2 and expected not in before.values()
    assert all("Água" not in str(p) and "empty" not in str(p) for p in before)
    env = dict(os.environ, MOUNTLY_CRYPT_FIXTURE=str(config), MOUNTLY_RCLONE=str(rclone),
               MOUNTLY_CRYPT_MOUNT=str(int(mount)), MOUNTLY_CRYPT_WINDOW=str(window),
               MOUNTLY_CRYPT_METHOD=method)
    flags = ["--skip-build"] if skip_build else []
    subprocess.run(["swift", "test", *flags, "--filter", "cryptFixture"], env=env, check=True, timeout=600)
    assert contents() == before
    run("copyto", target, base / "independent")
    assert digest(base / "independent") == expected == digest(source)
    if mount:
        assert digest(base / "mounted-copy") == expected
    print(f"PASS crypt interoperability, {source.stat().st_size} bytes, mounted={mount}, original preserved")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--mount", action="store_true")
    parser.add_argument("--skip-build", action="store_true")
    parser.add_argument("--mib", type=int, default=4)
    parser.add_argument("--window", type=int, choices=(0, 64, 128, 256, 512, 1024), default=0)
    parser.add_argument("--method", choices=("manager", "reader", "offline"), default="manager")
    args = parser.parse_args()
    if not args.mount and args.method != "manager":
        parser.error("--method requires --mount")
    if not 2 <= args.mib <= 512:
        parser.error("--mib must be between 2 and 512")
    root = Path(tempfile.mkdtemp(prefix="mountly-crypt-")).resolve()
    try:
        with watching() if args.mount else nullcontext():
            exercise(root, args.mount, args.mib, args.window, args.method, args.skip_build)
    finally:
        # Never walk into an attached volume if the test process unexpectedly exits.
        if any(p.is_mount() for p in (root / "volumes").glob("*")):
            raise RuntimeError(f"Test volume still attached under {root / 'volumes'}")
        shutil.rmtree(root)
