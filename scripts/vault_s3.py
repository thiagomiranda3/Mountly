"""Two clients, disposable S3, encrypted copies and read-only recovery after restart."""

import argparse
from collections import Counter
import io
import os
from pathlib import Path
import secrets
import subprocess
import tarfile
import tempfile
import time
from urllib.parse import unquote, urlsplit
import uuid

from docker_faults import interruptions
from docker_lab import ALPINE, DOCKER, Lab, Remote, limits, swift_env
from vault_collection import check, linux_decrypt, receipt, tree
from verify_vault import verify_id
from vault_download import DownloadFaults


class LocalPeer:
    """An SDK client independent of the Swift implementation and its loopback relay."""
    kind = "S3"
    mac_trust = None

    def __init__(self, s3, port):
        self.store = s3
        self.port = port
        self.prefix = str(uuid.uuid4())

    def write(self, path, data):
        self.store.put_object(Bucket="mountly-test", Key=f"{self.prefix}/{path}", Body=data)
        check(self.read(path) == data, "Peer write failed")

    def read(self, path):
        return self.store.get_object(Bucket="mountly-test", Key=f"{self.prefix}/{path}")["Body"].read()


class Audit:
    def __init__(self, remote, base):
        self.remote, self.base = remote, base
        self.traffic = Counter()
        self.list_bytes = Counter()
        self.delay = int(os.environ.get("MOUNTLY_VAULT_LATENCY_MS", "0"))
        check(0 <= self.delay <= 100, "Invalid vault delay")
        self.calls = {}
        self.writes = {}
        self.errors = []
        self.late = None
        self.downloading = DownloadFaults(base, remote)
        self.first = {}
        self.phase = "build"

    def key(self, url):
        root = "/mountly-test/" + self.remote.prefix + "/"
        path = unquote(urlsplit(url).path)
        check(path.startswith(root), "Outside test prefix")
        relative = path[len(root):]
        prefix, child = relative.split("/", 1)
        names = [f.stem for f in self.base.glob("*.prefix") if f.read_text() == prefix]
        check(len(names) == 1, "Unknown approval")
        return names[0], relative, child

    def allow(self, method, path, headers, data):
        try:
            kind = ("LIST" if "delimiter=" in path else "probe" if "list-type=2" in path else method)
            self.traffic[(self.phase, kind)] += 1
            if self.delay:
                time.sleep(self.delay / 1000)
            if method in ("GET", "HEAD"):
                saving = self.phase.startswith("save-")
                if saving:
                    self.downloading.inject(self.phase, kind, self.traffic[self.phase, "GET"])
                if (saving or self.phase in ("confirm", "download", "late", "corrupt")) and kind == "GET":
                    self.key(path)
                    tags = headers.get_all("If-Match", [])
                    check(len(tags) == 1 and tags[0].startswith('"') and tags[0].endswith('"'),
                          "Remote vault verification needs a strong validator on every read")
                return True
            check(self.phase in ("send", "scale") and method == "PUT", "Unexpected mutation")
            name, relative, child = self.key(path)
            check(headers.get_all("If-None-Match") == ["*"], "Missing create condition")
            check(relative not in self.writes, "A key was retried")
            source = self.base / ("one" if name == "one" else "many")
            expected = tree(source)
            if child.endswith("/"):
                check(child[:-1] == (self.base / "empty").read_text() and data == b"", "Marker mismatch")
            else:
                check(child != ".DS_Store" and expected.get(child) == data, "Unexpected bytes")
            self.writes[relative] = data
            self.calls.setdefault(name, []).append(child)
            self.first.setdefault(name, relative)
            if name == "race":
                self.remote.write(relative, b"Independent writer")
            return True
        except Exception as error:
            self.errors.append(error)
            return False

    def hide(self, method, path, status, length):
        if method == "GET" and "list-type=" in path:
            self.list_bytes[self.phase] += length
        if method == "GET" and self.phase == "save-late" and "list-type=" not in path:
            try:
                name, relative, _ = self.key(path)
                check(name == "one" and status in (200, 206), "Unexpected download target")
                self.downloading.edit_after_read(relative, len(self.writes[relative]))
            except Exception as error:
                self.errors.append(error)
        if method == "GET" and self.phase == "late" and "list-type=" not in path and not self.late:
            try:
                name, relative, child = self.key(path)
                check(name == "last" and status in (200, 206), "Unexpected verification target")
                self.late = relative
                self.remote.write(relative, b"Z" * len(self.writes[relative]))
            except Exception as error:
                self.errors.append(error)
        if method != "PUT":
            return False
        try:
            name, relative, child = self.key(path)
            if name == "race":
                check(status in (409, 412), "S3 accepted an existing key")
                return False
            check(200 <= status < 300, f"Unexpected {status} for {name}")
            if child.endswith("/"):
                if name == "extra":
                    self.remote.write(relative + "unknown", b"Another client")
                elif name == "tamper":
                    first = self.first[name]
                    self.remote.write(first, b"X" * len(self.writes[first]))
            if name == "lost" and len(self.calls[name]) == 2:
                return True
            if name == "last" and child == (self.base / "receipt").read_text():
                return True
            return False
        except Exception as error:
            self.errors.append(error)
            return True

    def verify(self):
        check(not self.errors, self.errors)
        sizes = {"one": 2, "many": 5, "race": 1, "lost": 2, "extra": 4, "pause": 4,
                 "tamper": 4, "last": 5}
        counts = {name: len(items) for name, items in self.calls.items()}
        check(counts == sizes, counts)
        stamp = (self.base / "receipt").read_text()
        for name, items in self.calls.items():
            check((stamp in items) == (name in ("many", "last")), "Premature receipt")
            if stamp in items:
                check(items[-1] == stamp, "Receipt out of order")
        check(self.remote.read(self.first["race"]) == b"Independent writer", "Peer overwritten")
        first = self.first["tamper"]
        check(self.remote.read(first) == b"X" * len(self.writes[first]), "Peer edit overwritten")
        check(self.remote.read("keep") == b"Unrelated", "Sibling changed")
        print("PASS conditional PUTs, exact ciphertext, no replay, no rollback", counts, flush=True)


def linux_read(peer, root, expected):
    """Read the new S3 prefix directly. Only a synthetic password enters stdin."""
    command = r"""
        umask 077
        token="$(rclone --config /dev/null obscure -)"
        printf '[read]\ntype = crypt\nremote = %s\npassword = %s\n' "$1" "$token" > read.conf
        unset token
        shift
        rclone --config read.conf --s3-directory-markers --retries 1 --low-level-retries 1 \
            "$@" copy read: output --immutable --create-empty-src-dirs
        tar -C output -cf - .
    """
    prefix = (root / "many.prefix").read_text()
    remote = peer.root + "/" + prefix
    result = subprocess.run(
        [*DOCKER, "run", "-i", *limits(), "--network", peer.lab.name, "--label", peer.lab.label,
         "--entrypoint", "/bin/sh", ALPINE, "-ec", command, "reader", remote, *peer.args],
        input=(root / "secret").read_bytes(), stdout=subprocess.PIPE, check=True, timeout=90)
    expected["Mountly.collection"] = receipt(expected)
    recovered = {}
    with tarfile.open(fileobj=io.BytesIO(result.stdout), mode="r:") as archive:
        for row in archive:
            name = row.name.removeprefix("./").removesuffix("/")
            if row.isdir() and name in (".", ""):
                continue
            check(name in expected and name not in recovered, "Unexpected decrypted path")
            check(row.isdir() or row.isfile(), "Unexpected type")
            recovered[name] = None if row.isdir() else archive.extractfile(row).read()
    check(recovered == expected, "Independent remote restore differed")
    print("PASS Linux read directly from S3 without Mountly or a host mount", flush=True)


def exercise(peer):
    peer.write("keep", b"Unrelated")
    with tempfile.TemporaryDirectory(prefix="mountly-alpine-vault-") as directory:
        base = Path(directory).resolve()
        (base / "secret").write_bytes(secrets.token_urlsafe(32).encode())
        source = base / "input"
        (source / "Photos/Empty").mkdir(parents=True)
        (source / "Photos/.metadata").write_bytes(os.urandom(4096))
        (source / "Photos/empty.bin").touch()
        (source / "Café.bin").write_bytes(os.urandom(262_147))
        groups = int(os.environ.get("MOUNTLY_VAULT_GROUPS", "0"))
        check(0 <= groups <= 128, "Invalid vault group count")
        for index in range(groups):
            album = source / "Photos" / str(index) / "Projects" / "2026" / "Current"
            album.mkdir(parents=True)
            (album / "Data").write_bytes(os.urandom(4096))
        expected = tree(source)
        audit = Audit(peer, base)
        with interruptions(peer, audit=audit) as port:
            env = swift_env(peer, base, port)
            env["MOUNTLY_VAULT_S3_ID"] = str(uuid.uuid4())
            env["MOUNTLY_RCLONE"] = str(Path(env.get("MOUNTLY_RCLONE", ".build/tools/rclone")).resolve(strict=True))
            env.pop("MOUNTLY_S3_VAULT", None)

            def test(phase):
                audit.phase = phase
                result = subprocess.run(["swift", "test", "--skip-build", "--filter", "s3EncryptedVaultFixture"],
                                        env=dict(env, MOUNTLY_VAULT_S3_PHASE=phase), timeout=240,
                                        stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
                print(result.stdout.decode(errors="replace")[-2200:], flush=True)
                traffic = {k: n for (p, k), n in audit.traffic.items() if p == phase}
                print("TRAFFIC", phase, traffic, "listing_bytes", audit.list_bytes[phase], flush=True)
                check(not audit.errors, audit.errors)
                if result.returncode:
                    print("Observed S3 writes", {k: len(v) for k, v in audit.calls.items()})
                result.check_returncode()
                check(b"s3EncryptedVaultFixture" in result.stdout, "Missing Swift test")

            test("build")
            copies = {name: tree(base / name) for name in ("one", "many")}
            check(not audit.calls, "Network write during preparation")
            if groups:
                test("scale")
                sent = audit.calls["many"]
                check(len(sent) == groups + 5 and sent[-1] == (base / "receipt").read_text(),
                      "Incomplete measured upload")
                check(audit.traffic["scale", "GET"] == len(sent) - 1, "Unexpected readback count")
                if groups == 16 and isinstance(peer, LocalPeer):
                    # Flat ListObjectsV2 covers recursive pages and exact-key probes.
                    total = sum(audit.traffic["scale", k] for k in ("LIST", "probe"))
                    check(0 < total <= 150, f"Vault list requests regressed: {total}")
                    size = audit.list_bytes["scale"]
                    check(0 < size <= 300_000, f"Vault listing bytes regressed: {size}")
                check(tree(source) == expected and tree(base / "many") == copies["many"], "Source changed")
                verify_id(base / "many", (base / "many.id").read_text())
                if isinstance(peer, Remote):
                    linux_read(peer, base, expected)
                return
            test("send")
            audit.verify()
            check(tree(source) == expected, "Plaintext source changed")
            for name, before in copies.items():
                check(tree(base / name) == before, "Local vault changed")
                verify_id(base / name, (base / (name + ".id")).read_text())
                if isinstance(peer, LocalPeer):
                    prefix = (base / (name + ".prefix")).read_text()
                    for key, data in before.items():
                        if data is not None and key != ".DS_Store":
                            check(peer.read(prefix + "/" + key) == data, "SDK readback mismatch")
                (base / name).rename(base / ("kept-" + name))
            (base / "secret").rename(base / "private")
            test("inspect")
            source.rename(base / "kept-input")
            (base / "History").rename(base / "kept-history")
            env.pop("MOUNTLY_RCLONE", None)
            test("preview")
            check(audit.traffic["preview", "GET"] == 0 and audit.traffic["preview", "HEAD"] == 1,
                  "Preview downloaded content or skipped the empty folder")
            test("confirm")
            test("download")
            check(audit.traffic["download", "GET"] == 6, "Unexpected payload count on download")
            for name, before in copies.items():
                saved = base / ("saved-" + name)
                verify_id(saved, (base / (name + ".id")).read_text())
                check(tree(saved) == {k: v for k, v in before.items() if k != ".DS_Store"},
                      "Downloaded ciphertext differed from the original")
            check(not list(base.glob(".Mountly-*.vault.noindex")), "Workspace left after success")
            print("PASS six objects read once, exact ciphertext and independent IDs", flush=True)
            audit.downloading.exercise(test, audit.traffic, audit.writes)
            test("late")
            check(audit.late and audit.traffic["late", "GET"] == 4, "Missing late edit")
            test("corrupt")
            check(audit.traffic["corrupt", "GET"] == 4, "Missing fresh ID comparison")
            check(peer.read(audit.late) == b"Z" * len(audit.writes[audit.late]), "Lost peer edit")
            check(not (base / "History").exists(), "Read-only workflow created a journal")
            check(not any((base / "config").iterdir()), "Unexpected key material")
            (base / "private").rename(base / "secret")
        if isinstance(peer, Remote):
            saved = {"sealed/" + k: v for k, v in tree(base / "saved-many").items()}
            linux_decrypt(base, saved, {**expected, "Mountly.collection": receipt(expected)})
            print("PASS offline Linux recovery from the downloaded ciphertext", flush=True)
            linux_read(peer, base, expected)


def local(s3, port):
    exercise(LocalPeer(s3, port))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--skip-build", action="store_true")
    if not parser.parse_args().skip_build:
        subprocess.run(["swift", "test", "-j", "3", "--filter", "vaultPublicationRequiresExplicit"],
                       check=True, timeout=420)
    lab = Lab()
    with lab.network():
        exercise(Remote(lab, "S3"))
