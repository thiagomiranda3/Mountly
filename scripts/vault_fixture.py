"""Verify a disposable Mountly vault with an independent local or Alpine rclone."""

import argparse
from hashlib import sha256
import io
import os
from pathlib import Path
import re
import secrets
import subprocess
import tarfile
import tempfile


NAME = "Relatório 1.bin"
RECEIPT = "Mountly.sha256"


def check(ok, message):
    if not ok:
        raise RuntimeError(message)


def linux_recovery(folder, encrypted, payload):
    from docker_lab import ALPINE, DOCKER, Lab, limits

    # Only two encrypted objects and a disposable test passphrase cross
    # this pipe. Nothing from the Mac is bind-mounted into the container.
    archive = io.BytesIO()
    with tarfile.open(fileobj=archive, mode="w") as out:
        for item in [folder / "secret", *encrypted]:
            entry = tarfile.TarInfo(item.relative_to(folder).as_posix())
            entry.size = item.stat().st_size
            entry.mode = 0o600
            with item.open("rb") as file:
                out.addfile(entry, file)

    command = r"""
        umask 077
        tar -xf -
        token="$(rclone --config /dev/null obscure - < secret)"
        rm secret
        printf '[vault]\ntype = crypt\nremote = ./sealed\npassword = %s\n' "$token" > one.conf
        unset token
        rclone --config one.conf copy vault: recovered --immutable --retries 1
        (cd recovered && sha256sum -c Mountly.sha256 >&2)
        sha256sum "recovered/$1" | cut -d' ' -f1
        rclone --config one.conf cat "vault:$1" --offset 65531 --count 8193 | sha256sum | cut -d' ' -f1
    """
    lab = Lab()
    with lab.network():
        result = subprocess.run(
            [*DOCKER, "run", "-i", *limits(), "--network", "none", "--label", lab.label,
             "--entrypoint", "/bin/sh", ALPINE, "-ec", command, "readback", NAME],
            input=archive.getvalue(), stdout=subprocess.PIPE, check=True, timeout=60)
        check(result.stdout.decode().splitlines() == [
            sha256(payload).hexdigest(), sha256(payload[65531:65531 + 8193]).hexdigest()
        ], "Independent full or range read failed")
    print("PASS Alpine recovered and checked the file and an 8193-byte range without Mountly")


def mac_recovery(folder, binary, payload):
    config = folder / "reader.conf"
    config.touch(mode=0o600, exist_ok=False)

    def run(*args, data=None):
        return subprocess.run(
            [binary, "--config", config, "--ask-password=false", "--retries", "1", *args],
            cwd=folder, env={"HOME": str(folder), "PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"},
            input=data, stdout=subprocess.PIPE, check=True, timeout=60).stdout

    token = run("obscure", "-", data=(folder / "secret").read_bytes()).decode().strip()
    config.write_text(f"[check]\ntype = crypt\nremote = ./sealed\npassword = {token}\n")
    run("copy", "check:", "recovered", "--immutable")
    restored = folder / "recovered"
    check(sorted(p.name for p in restored.iterdir()) == sorted([NAME, RECEIPT]), "Extra objects")
    check((restored / NAME).read_bytes() == payload, "Plaintext mismatch")
    checksum = sha256(payload).hexdigest() + "  " + NAME + "\n"
    check((restored / RECEIPT).read_bytes() == checksum.encode(), "Wrong checksum or name")
    check(run("cat", "check:" + NAME, "--offset", "65531", "--count", "8193")
          == payload[65531:65531 + 8193], "Range mismatch")
    from verify_vault import verify
    check(verify(restored) == (1, len(payload)), "Independent receipt verification failed")
    print("PASS separate Mac rclone recovered both entries and a partial read")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--docker", action="store_true")
    parser.add_argument("--skip-build", action="store_true")
    args = parser.parse_args()
    binary = Path(os.environ.get("MOUNTLY_RCLONE", ".build/tools/rclone")).resolve(strict=True)
    with tempfile.TemporaryDirectory(prefix="mountly-vault-") as temp:
        folder = Path(temp).resolve()
        password = (secrets.token_urlsafe(30) + " % #!$ é ç?\\u00e8 😀").encode().ljust(180, b"x")
        (folder / "secret").write_bytes(password)
        payload = os.urandom((4 << 20) + 137)
        (folder / NAME).write_bytes(payload)
        env = dict(os.environ, MOUNTLY_RCLONE=str(binary), MOUNTLY_VAULT_FIXTURE=str(folder))
        command = ["swift", "test"]
        if args.skip_build:
            command.append("--skip-build")
        subprocess.run([*command, "--filter", "localVaultFixture"], env=env, check=True, timeout=360)
        check((folder / NAME).read_bytes() == payload, "Original changed")
        from verify_vault import verify_id
        verify_id(folder / "sealed", (folder / "reference").read_text())
        print("PASS independent ID of the encrypted single-file vault")
        encrypted = list((folder / "sealed").iterdir())
        check(len(encrypted) == 2, "Expected two encrypted objects")
        for item in encrypted:
            check(re.fullmatch("[0-9a-v]{26,255}", item.name) and not item.is_symlink(), "Unexpected object")
            raw = item.read_bytes()
            check(password not in raw and payload[:64] not in raw and NAME.encode() not in raw,
                  "Unprotected fixture data")
        mac_recovery(folder, binary, payload)
        if args.docker:
            linux_recovery(folder, encrypted, payload)


if __name__ == "__main__":
    main()
