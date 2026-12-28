#!/usr/bin/env python3
"""Exercise the rclone crypt reader using a private temporary local backend only."""
import argparse
import hashlib
import os
from pathlib import Path
import secrets
import shutil
import subprocess
import tempfile


def exercise(base, mount):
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
    payload = os.urandom(4 * 1024 * 1024 + 137)
    source = base / "source"
    source.write_bytes(payload)
    target = "vault:Café/Água.bin"
    run("copyto", source, target)
    (base / "empty").touch()
    run("copyto", base / "empty", "vault:empty")

    def contents():
        return {p.relative_to(remote): hashlib.sha256(p.read_bytes()).digest()
                for p in remote.rglob("*") if p.is_file()}

    before = contents()
    assert len(before) == 2 and hashlib.sha256(payload).digest() not in before.values()
    assert all("Água" not in str(p) and "empty" not in str(p) for p in before)
    env = dict(os.environ, MOUNTLY_CRYPT_FIXTURE=str(config), MOUNTLY_RCLONE=str(rclone),
               MOUNTLY_CRYPT_MOUNT=str(int(mount)))
    subprocess.run(["swift", "test", "--filter", "cryptFixture"], env=env, check=True, timeout=300)
    assert contents() == before
    run("copyto", target, base / "independent")
    assert (base / "independent").read_bytes() == payload
    print(f"PASS crypt interoperability, {len(payload)} bytes, mounted={mount}, original preserved")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--mount", action="store_true")
    args = parser.parse_args()
    root = Path(tempfile.mkdtemp(prefix="mountly-crypt-")).resolve()
    try:
        exercise(root, args.mount)
    finally:
        # Never walk into an attached volume if the test process unexpectedly exits.
        if any(p.is_mount() for p in (root / "volumes").glob("*")):
            raise RuntimeError(f"Test volume still attached under {root / 'volumes'}")
        shutil.rmtree(root)
