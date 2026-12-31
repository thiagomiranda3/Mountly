"""Recover a disposable multi-file Mountly vault with independent rclone clients."""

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
import unicodedata

from vault_fixture import check
from verify_vault import verify, verify_id


def tree(directory):
    entries = {}
    for item in directory.rglob("*"):
        name = unicodedata.normalize("NFC", item.relative_to(directory).as_posix())
        check(not item.is_symlink() and name not in entries, "Unexpected name or link")
        entries[name] = None if item.is_dir() else item.read_bytes()
    return entries


def receipt(entries):
    digest = sha256()
    total = 0
    for name, data in sorted(entries.items()):
        if data is None:
            record = f"D {name}\n"
        else:
            total += len(data)
            record = f"F {len(data)} {sha256(data).hexdigest()} {name}\n"
        digest.update(record.encode("utf8"))
    return f"Mountly collection 1\n{len(entries)} {total}\n{digest.hexdigest()}\n".encode()


def mac_recovery(root, binary, expected):
    config = root / "independent.conf"
    config.touch(mode=0o600, exist_ok=False)

    def run(*args, data=None):
        return subprocess.run(
            [binary, "--config", config, "--ask-password=false", "--retries", "1", *args],
            cwd=root, env={"HOME": str(root), "PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"},
            input=data, stdout=subprocess.PIPE, check=True, timeout=60).stdout

    token = run("obscure", "-", data=(root / "secret").read_bytes()).decode().strip()
    config.write_text(f"[read]\ntype = crypt\nremote = ./sealed\npassword = {token}\n")
    run("copy", "read:", "mac", "--immutable", "--create-empty-src-dirs")
    check(tree(root / "mac") == expected, "Independent Mac inventory or content mismatch")
    folder = root / "mac"
    check(verify(folder) == (len(expected) - 1, sum(len(v) for k, v in expected.items()
          if k != "Mountly.collection" and v is not None)), "Wrong verified totals")

    def refuse():
        try:
            verify(folder)
        except ValueError:
            return
        raise RuntimeError("Unexpectedly accepted a changed restore")

    a = folder / "Café/.oculto"
    b = folder / "Café/Notas/Relatório 1.bin"
    first, second = a.read_bytes(), b.read_bytes()
    a.write_bytes(second)
    b.write_bytes(first)
    refuse()
    a.write_bytes(first)
    b.write_bytes(second)
    empty = folder / "Café/Notas/Pasta vazia"
    empty.rmdir()
    refuse()
    empty.mkdir()
    extra = folder / "foreign"
    extra.symlink_to(a)
    refuse()
    extra.unlink()
    os.link(a, extra)
    refuse()
    extra.unlink()
    verify(folder)
    print("PASS independent verifier refused same-size swaps, omitted folder, links and extras")
    print("PASS macOS rclone recovered nested paths, empty directory and exact receipt")


def linux_decrypt(root, encrypted, expected):
    from docker_lab import ALPINE, DOCKER, Lab, limits

    stream = io.BytesIO()
    with tarfile.open(fileobj=stream, mode="w") as tar:
        for name, data in {"secret": (root / "secret").read_bytes(), **encrypted}.items():
            info = tarfile.TarInfo(name)
            if data is None:
                info.type = tarfile.DIRTYPE
                info.mode = 0o700
                tar.addfile(info)
            else:
                info.size = len(data)
                info.mode = 0o600
                tar.addfile(info, io.BytesIO(data))

    command = r"""
        umask 077
        tar -xf -
        token="$(rclone --config /dev/null obscure - < secret)"
        rm secret
        printf '[read]\ntype = crypt\nremote = ./sealed\npassword = %s\n' "$token" > read.conf
        unset token
        rclone --config read.conf copy read: output --immutable --create-empty-src-dirs --retries 1
        tar -C output -cf - .
    """
    lab = Lab()
    with lab.network():
        result = subprocess.run(
            [*DOCKER, "run", "-i", *limits(), "--network", "none", "--label", lab.label,
             "--entrypoint", "/bin/sh", ALPINE, "-ec", command],
            input=stream.getvalue(), stdout=subprocess.PIPE, check=True, timeout=90)
    # Compare bytes in memory. Never extract a path from the returned archive.
    recovered = {}
    with tarfile.open(fileobj=io.BytesIO(result.stdout), mode="r:") as tar:
        for member in tar:
            if member.isdir() and member.name in (".", "./"):
                continue
            name = member.name.removeprefix("./").removesuffix("/")
            check(name in expected and name not in recovered, "Unexpected returned path")
            check(member.isdir() or member.isfile(), "Unexpected returned entry type")
            recovered[name] = None if member.isdir() else tar.extractfile(member).read()
    check(recovered == expected, "Alpine tree or data mismatch")
    return recovered


def linux_recovery(root, encrypted, expected):
    from docker_lab import DOCKER, PYTHON, Lab, limits, pull_if_missing

    recovered = linux_decrypt(root, encrypted, expected)
    lab = Lab()
    # Send only synthetic fixture bytes and the expected ID. No password or host mounts.
    pull_if_missing(PYTHON)
    request = io.BytesIO()
    with tarfile.open(fileobj=request, mode="w") as tar:
        tar.add(Path(__file__).with_name("verify_vault.py"), arcname="verify_vault.py")
        tar.add(root / "reference", arcname="reference")
        for path, data in sorted(encrypted.items()):
            info = tarfile.TarInfo(path)
            if data is None:
                info.type = tarfile.DIRTYPE
                info.mode = 0o700
                tar.addfile(info)
            else:
                info.size = len(data)
                tar.addfile(info, io.BytesIO(data))
        for path, data in sorted(recovered.items()):
            info = tarfile.TarInfo("tree/" + path)
            if data is None:
                info.type = tarfile.DIRTYPE
                info.mode = 0o700
                tar.addfile(info)
            else:
                info.size = len(data)
                tar.addfile(info, io.BytesIO(data))
    script = """
        umask 077
        tar -xf -
        python -I verify_vault.py sealed --id "$(cat reference)"
        first="$(find sealed -type f | head -n 1)"
        printf 0 >> "$first"
        python -I verify_vault.py sealed --id "$(cat reference)" && exit 2
        test "$?" -eq 1
        python -I verify_vault.py tree
        rmdir "tree/Café/Notas/Pasta vazia"
        python -I verify_vault.py tree && exit 2
        test "$?" -eq 1
    """
    with lab.network():
        subprocess.run([*DOCKER, "run", "-i", *limits(), "--network", "none", "--label", lab.label,
                        "--entrypoint", "/bin/sh", PYTHON, "-ec", script], input=request.getvalue(),
                       check=True, timeout=60)
    print("PASS Python on Linux checked the complete tree and rejected the missing folder")
    print("PASS Alpine rclone without Mountly, network or host mounts recovered all paths and bytes")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--skip-build", action="store_true")
    parser.add_argument("--docker", action="store_true")
    args = parser.parse_args()
    binary = Path(os.environ.get("MOUNTLY_RCLONE", ".build/tools/rclone")).resolve(strict=True)
    with tempfile.TemporaryDirectory(prefix="mountly-collection-") as path:
        root = Path(path).resolve()
        password = secrets.token_urlsafe(40).encode()
        (root / "secret").write_bytes(password)
        source = root / "input"
        (source / "Café/Notas/Pasta vazia").mkdir(parents=True)
        (source / "Relatório 1.bin").write_bytes(os.urandom((4 << 20) + 137))
        (source / "vazio.bin").touch()
        (source / "Café/Notas/Relatório 1.bin").write_bytes(os.urandom(8193))
        (source / "Café/.oculto").write_bytes(os.urandom(8193))
        expected = tree(source)
        (source / "fora.txt").write_bytes(b"never selected")
        before = tree(source)
        env = dict(os.environ, MOUNTLY_RCLONE=str(binary), MOUNTLY_VAULT_COLLECTION=str(root))
        cmd = ["swift", "test"] + (["--skip-build"] if args.skip_build else [])
        subprocess.run([*cmd, "--filter", "collectionVaultFixture"], env=env, check=True, timeout=360)
        check(tree(source) == before, "Source changed")
        reference = (root / "reference").read_text()
        verify_id(root / "sealed", reference)
        verify_id(root / "relocated", reference)
        for name in ("prior-vault", "swapped"):
            try:
                verify_id(root / name, reference)
            except ValueError:
                continue
            raise AssertionError("Another encrypted copy has the same ID")
        print("PASS independent ID of relocated vault, rejected another vault and swapped files")
        check(tree(root / "returned") == expected, "Restored selection mismatch")
        check(not any((root / "config").iterdir()), "Private configuration still exists")
        expected["Mountly.collection"] = receipt(expected)
        encrypted = {"sealed": None}
        for name, data in tree(root / "sealed").items():
            if name == ".DS_Store":
                continue
            check(all(re.fullmatch("[0-9a-v]{26,255}", n) for n in name.split("/")), "Visible name")
            if data is not None:
                check(password not in data and "Relatório 1.bin".encode() not in data, "Visible fixture data")
            encrypted["sealed/" + name] = data
        check(len(encrypted) == len(expected) + 1, "Unexpected encrypted inventory")
        mac_recovery(root, binary, expected)
        if args.docker:
            linux_recovery(root, encrypted, expected)


if __name__ == "__main__":
    main()
