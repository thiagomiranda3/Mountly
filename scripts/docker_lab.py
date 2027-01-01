#!/usr/bin/env python3
"""Real local Linux peers on a private Docker network. No host mounts."""

import argparse
from contextlib import ExitStack, closing, contextmanager
import os
import shlex
from pathlib import Path
import plistlib
import re
import secrets
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import uuid

from docker_faults import interruptions

ALPINE = "docker.io/rclone/rclone:1.76.1@sha256:62dae32d3bf7a5d665b6bdb184ae8a154f94a4ef3481de0172d9f25768166134"
PYTHON = "docker.io/library/python:3.13-alpine3.25@sha256:2dafa4c95926379dcc636436837cce19e084c7c42cf65f141e011529febca06e"
RUSTFS = "docker.io/rustfs/rustfs@sha256:2b7ab5b97481d4670de29826b09999ec809ad94e1825cec39642023477742620"
PROVIDERS = ["WebDAV", "S3", "SFTP", "FTP", "FTPS", "FTPS-Implicit"]
SIZE = 262_147
DOCKER = ["docker", "--context", "desktop-linux"]
LABEL = "io.mountly.disposable"
ROOT = Path(__file__).resolve().parent.parent


def docker(*args, data=None, timeout=45):
    return subprocess.run(
        [*DOCKER, *args], input=data, capture_output=True, check=True, timeout=timeout,
        stdin=subprocess.DEVNULL if data is None else None,
    ).stdout.decode().strip()


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def limits(memory=192):
    return [
        "--pull", "never", "--rm", "--cap-drop", "ALL", "--security-opt", "no-new-privileges",
        "--pids-limit", "64", "--read-only", "--user", "65534:65534", "--cpus", "1",
        "--memory", f"{memory}m", "--memory-swap", f"{memory}m",
        "--tmpfs", "/work:rw,noexec,nodev,nosuid,size=32m,uid=65534,gid=65534,mode=0700",
        "--workdir", "/work", "--env", "HOME=/work",
    ]


def pull_if_missing(image):
    try:
        docker("image", "inspect", image, "--format", "{{.Id}}")
    except subprocess.CalledProcessError:
        docker("pull", image, timeout=240)


def passive_ports():
    # The client on macOS follows the server's passive port selection.
    # Publish the exact same small range exclusively on loopback.
    for _ in range(32):
        first = 20000 + secrets.randbelow(24000)
        try:
            with ExitStack() as sockets:
                for port in range(first, first + 12):
                    listener = sockets.enter_context(socket.socket())
                    listener.bind(("127.0.0.1", port))
                return first, first + 11
        except OSError:
            continue
    raise RuntimeError("No contiguous free ports on loopback")


class Lab:
    def __init__(self, *, ftp_server="fixture"):
        self.ftp_server = ftp_server
        self.name = "mountly-alpine-" + str(uuid.uuid4())
        self.ids = []
        self.files = None
        self.label = LABEL + "=" + self.name

    @contextmanager
    def network(self):
        require(docker("context", "inspect", "desktop-linux", "--format",
                       "{{.Endpoints.docker.Host}}").startswith("unix://"), "Expected local Docker Desktop")
        pull_if_missing(ALPINE)
        result = docker("run", *limits(), "--network", "none", "--entrypoint", "/bin/sh",
                        ALPINE, "-ec", "cat /etc/alpine-release; id -u; rclone version")
        lines = result.splitlines()
        require(lines[1:3] == ["65534", "rclone v1.76.1"], "Wrong Linux peer")
        print("Alpine", lines[0], lines[2], "uid", lines[1], flush=True)
        network = docker("network", "create", "--driver", "bridge", "--label", self.label, self.name)
        try:
            yield
        finally:
            # Include a timed-out docker run even if it never returned its ID.
            for cid in docker("ps", "-aq", "--filter", "label=" + self.label).splitlines():
                try:
                    docker("container", "rm", "-f", "-v", cid)
                except subprocess.CalledProcessError:
                    if cid in docker("ps", "-aq", "--filter", "label=" + self.label).splitlines():
                        raise
            docker("network", "rm", network)
            require(not docker("ps", "-aq", "--filter", "label=" + self.label), "Container remained")
            print("PASS removed containers and network", flush=True)

    def server(self, alias, service, image, flags, command, *, memory=192):
        if not image.startswith("sha256:"):
            pull_if_missing(image)
        cid = docker("run", "-d", *limits(memory), "--label", self.label,
                     "--network", self.name, "--network-alias", alias,
                     "-p", f"127.0.0.1::{service}", *flags, image, *command)
        self.ids.append(cid)
        address = docker("port", cid, f"{service}/tcp")
        host, sep, raw = address.partition(":")
        require(sep and host == "127.0.0.1" and raw.isdecimal(), "Server must listen on loopback only")
        return int(raw)

    def peer(self, action, *, payload=None, trust=None):
        options = []
        before = []
        if trust:
            options = ["-e", "PUBLIC_ID=" + trust, "--entrypoint", "/bin/sh"]
            before = ["-ec", 'printf "%s" "$PUBLIC_ID" >/work/public; exec rclone "$@"', "peer"]
        return subprocess.run(
            [*DOCKER, "run", "-i", *limits(), "--network", self.name, "--label", self.label,
             *options, ALPINE, *before, "--config", "/dev/null", "--ask-password=false", "--retries", "1",
             "--low-level-retries", "1", "--timeout", "10s", "--contimeout", "3s", *action],
            input=payload if payload is not None else b"", capture_output=True, check=True,
            timeout=25,
        ).stdout


class Remote:
    size = SIZE

    def __init__(self, lab, kind, *, no_replace=False, dav_cache="0s"):
        self.lab = lab
        self.kind = kind
        self.races = {}
        self.prefix = str(uuid.uuid4())
        self.mac_trust = self.peer_trust = None
        if kind == "WebDAV":
            self.port = lab.server("dav", 8080, ALPINE, [], [
                "--config", "/dev/null", "serve", "webdav", "/work", "--addr", ":8080",
                "--etag-hash", "SHA-256", "--dir-cache-time", dav_cache, "--vfs-cache-mode", "off",
            ])
            self.args = ["--webdav-vendor", "other", "--webdav-url", "http://dav:8080/"]
            self.root = ":webdav:" + self.prefix
        elif kind == "S3":
            self.port = lab.server("s3", 9000, RUSTFS, [
                "--entrypoint", "/usr/bin/rustfs",
                "--tmpfs", "/data:rw,noexec,nodev,nosuid,size=2g,uid=65534,gid=65534,mode=0700",
                "--tmpfs", "/tmp:rw,noexec,nodev,nosuid,size=16m,mode=1777",
                "-e", "RUSTFS_CONSOLE_ENABLE=false", "-e", "RUSTFS_ACCESS_KEY=fixture",
                "-e", "RUSTFS_SECRET_KEY=test-only", "-e", "RUSTFS_ADDRESS=0.0.0.0:9000",
            ], ["/data"], memory=384)
            self.args = ["--s3-provider", "Other", "--s3-access-key-id", "fixture",
                         "--s3-secret-access-key", "test-only", "--s3-region", "us-east-1",
                         "--s3-endpoint", "http://s3:9000", "--s3-force-path-style"]
            self.root = ":s3:mountly-test/" + self.prefix
        elif kind in PROVIDERS:
            self.start_files(no_replace)
        else:
            raise ValueError(kind)

        if lab.ftp_server == "rclone" and kind == "FTPS-Implicit":
            # This server accepts the TLS control session but rejects the
            # protected data channel. Seed the disposable directory locally.
            root = "/work/files/" + self.prefix
            docker("exec", lab.ids[-1], "mkdir", root)
            docker("exec", lab.ids[-1], "touch", root + "/fixture.bin")
            return

        error = None
        for _ in range(12):
            try:
                self.command("mkdir", ":s3:mountly-test" if kind == "S3" else self.root)
                break
            except subprocess.CalledProcessError as problem:
                error = problem
                if docker("inspect", "--format", "{{.State.Running}}", self.lab.ids[-1]) != "true":
                    raise RuntimeError("Fixture exited during startup") from problem
                time.sleep(.25)
        else:
            raise error
        print("Started", kind, "on Mac loopback", self.port, flush=True)

    def start_files(self, no_replace):
        ssh = self.kind == "SFTP"
        host = self.kind.replace("-", "").lower()
        command = [self.kind]
        flags = []
        if not ssh:
            first, last = passive_ports()
            flags = ["-p", f"127.0.0.1:{first}-{last}:{first}-{last}"]
            if no_replace:
                flags += ["-e", "NO_REPLACE=1"]
            command += [host, str(first), str(last)]
        target = "fixtures"
        if self.lab.ftp_server == "rclone":
            require(self.kind in ("FTP", "FTPS-Implicit") and not no_replace, "Wrong rclone server mode")
            flags += ["-e", "SERVER=rclone"]
            target = "rclone-ftp"
        elif self.lab.ftp_server == "proftpd":
            require(self.kind.startswith("FTP"), "Expected FTP or FTPS")
            flags += ["-e", "SERVER=proftpd"]
            target = "proftpd"
        if self.lab.files is None:
            self.lab.files = docker("build", "--quiet", "--target", target,
                                    str(ROOT / "scripts/docker"), timeout=300)
        self.port = self.lab.server(host, 2022 if ssh else 2121, self.lab.files, flags, command)
        # The VM sees only the fixture password and its server's public identity.
        password = self.lab.peer(["obscure", "-"], payload=b"test-only").decode().strip()
        if self.kind != "FTP":
            for _ in range(40):
                try:
                    identity = docker("exec", self.lab.ids[-1], "cat", "/work/trust") + "\n"
                    break
                except subprocess.CalledProcessError:
                    time.sleep(.1)
            else:
                raise RuntimeError("Missing temporary server identity")
            if ssh:
                require(identity.startswith("ssh-ed25519 "), "Unexpected test host key")
                self.mac_trust = f"[127.0.0.1]:{self.port} " + identity
                self.peer_trust = f"[{host}]:2022 " + identity
            else:
                require(identity.startswith("-----BEGIN CERTIFICATE-----"), "Missing certificate")
                self.mac_trust = self.peer_trust = identity
        if ssh:
            self.args = ["--sftp-host", host, "--sftp-port", "2022", "--sftp-user", "fixture",
                         "--sftp-pass", password, "--sftp-disable-hashcheck", "--sftp-shell-type", "none",
                         "--sftp-known-hosts-file", "/work/public"]
            self.root = ":sftp:" + self.prefix
        else:
            self.args = ["--ftp-host", host, "--ftp-port", "2121", "--ftp-user", "fixture",
                         "--ftp-pass", password]
            if self.kind != "FTP":
                flag = "--ftp-tls" if self.kind == "FTPS-Implicit" else "--ftp-explicit-tls"
                self.args += [flag, "--ca-cert", "/work/public"]
            self.root = ":ftp:" + self.prefix

    def command(self, *args, payload=None):
        return self.lab.peer([*self.args, *args], payload=payload, trust=self.peer_trust)

    def read(self, name):
        return self.command("cat", self.root + "/" + name)

    def write(self, name, data):
        if self.kind in {"FTPS", "FTPS-Implicit"}:
            # rclone can abort a TLS data socket early. Use FTP_TLS for
            # writing, and a fresh Alpine rclone container for confirmation.
            docker("run", "-i", *limits(), "--network", self.lab.name, "--label", self.lab.label,
                   "-e", "PUBLIC_ID=" + self.peer_trust, "--entrypoint", "python", self.lab.files,
                   "-B", "/app/tls_peer.py", self.kind, self.prefix, name, data=data)
        else:
            self.command("rcat", "--size", str(len(data)), self.root + "/" + name, payload=data)
        require(self.read(name) == data, f"Linux could not confirm {name}")


MAC_TEST = ["swift", "test", "--skip-build", "--filter", "dockerPeerPublication"]


def swift_env(remote, base, port):
    env = dict(os.environ, MOUNTLY_DOCKER_PEER=str(base), MOUNTLY_DOCKER_PROVIDER=remote.kind,
               MOUNTLY_DOCKER_PYTHON=sys.executable, MOUNTLY_DOCKER_PAUSE=str(ROOT / "scripts/two_macs.py"),
               MOUNTLY_DOCKER_PREFIX=remote.prefix, MOUNTLY_DOCKER_PORT=str(port))
    env.pop("MOUNTLY_DOCKER_REOPEN", None)
    env.pop("MOUNTLY_DOCKER_LATE", None)
    env.pop("MOUNTLY_DOCKER_CLIENT_BARRIER", None)
    env.pop("MOUNTLY_DOCKER_FTPS_REFUSAL", None)
    env.pop("MOUNTLY_DOCKER_DOCS", None)
    env.pop("MOUNTLY_DOCKER_DISK", None)
    if remote.mac_trust:
        trust = base / "public"
        trust.write_text(remote.mac_trust, encoding="ascii")
        env["MOUNTLY_TEST_HOSTS" if remote.kind == "SFTP" else "MOUNTLY_TEST_CA"] = str(trust)
    return env


def check_ftps_refusal(remote, base):
    env = dict(swift_env(remote, base, remote.port), MOUNTLY_DOCKER_FTPS_REFUSAL="1")
    result = subprocess.run(MAC_TEST, env=env, cwd=ROOT, text=True, capture_output=True, timeout=40)
    print((result.stdout + result.stderr)[-1200:], flush=True)
    require(result.returncode == 0 and "PASS FTPS refused" in result.stdout,
            "Expected one FTPS refusal without downgrade")


def run_swift(remote, base, port):
    for name in ("replace.bin", "stale.bin", "update.bin", "drop.bin", "short.bin"):
        remote.write(name, b"A" * SIZE)
    env = swift_env(remote, base, port)
    cmd = MAC_TEST
    seen = set()
    deadline = time.monotonic() + 150
    log = base / "mac.log"
    with log.open("wb") as output:
        mac = subprocess.Popen(cmd, cwd=ROOT, env=env, stdout=output, stderr=subprocess.STDOUT)
        try:
            while mac.poll() is None:
                require(time.monotonic() < deadline, "Mountly test timed out")
                for ready in base.glob("*.ready"):
                    name = ready.stem
                    require(name in {"create", "replace", "stale", "sleep"}, "Unexpected signal")
                    if name not in seen:
                        remote.write(name + ".bin", b"L" * SIZE)
                        seen.add(name)
                        (base / (name + ".done")).touch(exist_ok=False)
                time.sleep(.02)
        finally:
            if mac.poll() is None:
                mac.terminate()
                mac.wait(timeout=10)
            print(log.read_text(errors="replace")[-1600:], flush=True)
    require(mac.returncode == 0 and seen == {"create", "replace", "stale", "sleep"},
            f"Mountly {remote.kind} did not finish the full set")
    for name in ["single", "update", "create", "replace", "stale", "sleep", "drop", "short", "lost"]:
        if name in ("single", "update", "lost"):
            marker = f"MOUNTLY-TEST-{name}\n".encode()
            expected = marker + b"M" * (SIZE - len(marker))
        elif name in ("short", "drop"):
            expected = b"A" * SIZE
        else:
            expected = b"L" * SIZE
        require(remote.read(name + ".bin") == expected,
                f"Wrong live content after {remote.kind}/{name}")
    if remote.kind not in ("S3", "WebDAV"):
        events = docker("exec", remote.lab.ids[-1], "cat", "/work/events").splitlines()
        require(events == ["drop", "short", "lost"], f"Unexpected server events: {events}")
    docker("container", "rm", "-f", "-v", remote.lab.ids.pop())
    result = subprocess.run(cmd, env=dict(env, MOUNTLY_DOCKER_REOPEN="1"), cwd=ROOT,
                            capture_output=True, text=True, timeout=60)
    print((result.stdout + result.stderr)[-1200:], flush=True)
    require(result.returncode == 0 and "PASS Alpine recovery" in result.stdout,
            "Failure after re-opening journals offline")
    for name in ["create", "replace", "stale", "sleep", "drop", "short", "lost"]:
        marker = f"MOUNTLY-TEST-{name}\n".encode()
        require((base / (name + ".bin")).read_bytes() == marker + b"M" * (SIZE - len(marker)),
                f"Recovered file mismatch for {name}")
    print(f"PASS {remote.kind} macOS + Linux. 9 live and 7 recovered files checked", flush=True)


@contextmanager
def lab_workspace():
    base = Path(tempfile.mkdtemp(prefix="mountly-alpine-")).resolve()
    try:
        yield base
    finally:
        # Never remove the backing store of an outstanding disk. The
        # app test clears this marker after ejection and sealing the session.
        if any((base / marker).exists() for marker in ("mount.in-progress", "client.in-progress")):
            print("Retained workspace for disk inspection", base, flush=True)
        else:
            shutil.rmtree(base)


def run_documents(remote, base, *, appkit=False):
    """Intervene after the Mac sent the temporary and before the bridge's MOVE."""
    if remote.kind == "S3":
        import boto3
        from botocore.config import Config
        with closing(boto3.client("s3", endpoint_url=f"http://127.0.0.1:{remote.port}",
                          aws_access_key_id="fixture", aws_secret_access_key="test-only",
                          region_name="us-east-1", config=Config(
                              s3={"addressing_style": "path"}, retries={"total_max_attempts": 1}))) as client:
            client.put_bucket_versioning(Bucket="mountly-test",
                                         VersioningConfiguration={"Status": "Enabled"})
            require(client.get_bucket_versioning(Bucket="mountly-test").get("Status") == "Enabled",
                    "The test bucket must have versioning enabled")
    if appkit:
        from finder_roundtrip import EDITOR_CONFLICTS, editor_revision, prepare_editor, verify_recovered_tags
        prepare_editor(base)
        destinations = {key: key + "/" + leaf for key, leaf in EDITOR_CONFLICTS.items()}
        sources = {key: key + "/Report.txt" for key in destinations}
        drafts = {key: f"from editor {key}\n".encode() for key in destinations}
    else:
        destinations = {key: key for key in ("Atomic.txt", "Report.txt")}
        sources = destinations.copy()
        drafts = {key: f"My new edit of {key}\n".encode() for key in destinations}
    for key, path in sources.items():
        if appkit:
            remote.command("mkdir", remote.root + "/" + key)
        remote.write(path, b"base-value")
    env = dict(swift_env(remote, base, remote.port), MOUNTLY_DOCKER_DOCS="appkit" if appkit else "1")
    active = base / "client.in-progress"
    log = base / "documents.log"
    active.touch(exist_ok=False)
    staged = {}
    metadata = {}
    with log.open("wb") as output:
        mac = subprocess.Popen(MAC_TEST, cwd=ROOT, env=env, stdout=output, stderr=subprocess.STDOUT)
        try:
            deadline = time.monotonic() + 180
            for key, name in destinations.items():
                while not (base / (key + ".ready")).is_file():
                    require(mac.poll() is None and time.monotonic() < deadline,
                            f"Client did not stage {name} on {remote.kind}")
                    time.sleep(.03)
                entries = remote.command("lsf", "--files-only", "--recursive", remote.root).decode().splitlines()
                if appkit:
                    stage = key + "/(A Document Being Saved By Mountly Editor)/"
                    matches = [p for p in entries if p == stage + EDITOR_CONFLICTS[key]]
                    if sources[key] != name:
                        require(name not in entries, f"Destination {name} occupied before intervention")
                elif name == "Atomic.txt":
                    matches = [p for p in entries if re.fullmatch(
                        r"Atomic\.txt\.sb-[0-9A-Fa-f]{8}-[0-9A-Za-z]{6}", p)]
                else:
                    matches = [p for p in entries if re.fullmatch(
                        r"\(A Document Being Saved By [^/]+\)/Report\.txt", p)]
                require(len(matches) == 1, f"Expected one Mac stage for {name}, found {matches!r}")
                temp = matches[0]
                edit = drafts[key]
                require(remote.read(sources[key]) == b"base-value" and remote.read(temp) == edit,
                        "The Linux client did not observe both the old file and the editor's stage")
                staged[temp] = edit
                if appkit:
                    attributes = stage + "._" + EDITOR_CONFLICTS[key]
                    data = remote.read(attributes)
                    require(editor_revision(data) == edit, f"Missing staged metadata at {attributes}")
                    metadata[key] = data
                    staged[attributes] = data
                remote.write(name, b"peer-value")
                # The Mac may continue only after another container read the new bytes.
                ticket = base / (key + ".verified")
                ticket.write_bytes(b"peer-value")
                ticket.rename(base / (key + ".done"))
        finally:
            for key in destinations:
                (base / (key + ".done")).touch(exist_ok=True)
            # No forced termination during a mounted operation. A failure
            # leaves the workspace in place if Swift cannot finish ejection.
            mac.wait()
            active.unlink()
            report = log.read_text(errors="replace")
            print(report[-1700:], flush=True)
    require(mac.returncode == 0 and f"PASS mounted editor {remote.kind}" in report,
            f"The {remote.kind} editor or its recovery check failed")
    require(not (base / "mount.in-progress").exists(), "Editor test disk remained mounted")
    for key, name in destinations.items():
        require(remote.read(name) == b"peer-value", f"The Linux file changed at {name}")
        if sources[key] != name:
            require(remote.read(sources[key]) == b"base-value", f"Original changed at {sources[key]}")
        exported = base / f"Recovered-{remote.kind}-{key}"
        if appkit:
            require(exported.with_suffix(".appledouble").read_bytes() == metadata[key],
                    f"Wrong metadata exported for {name}")
            together = base / f"Together-{remote.kind}-{key}"
            leaf = EDITOR_CONFLICTS[key]
            require({p.name: p.read_bytes() for p in together.iterdir()} == {
                leaf: drafts[key], leaf + ".appledouble": metadata[key]},
                f"Unexpected grouped recovery for {name}")
            verify_recovered_tags(together / leaf, key)
            exported = exported.with_suffix(".txt")
        require(exported.read_bytes() == drafts[key], f"Wrong copy exported for {name}")
    for temp, expected in staged.items():
        require(remote.read(temp) == expected, f"Mac temporary changed at {temp}")
    print("PASS", remote.kind, len(destinations), "editor conflicts with Linux, originals and exports checked",
          flush=True)


def require_disk_receipt(remote, base, state):
    path = base / "disks" / remote.prefix.upper() / "mount-point.plist"
    receipt = plistlib.loads(path.read_bytes())
    expected = base / "Volumes" / ("MountlyLab-" + remote.prefix[:8])
    require(Path(receipt["path"]) == expected and set(receipt["shadow"]) == {state},
            f"Missing {state} receipt after {remote.kind} ejection")


def seed_wide_directory(remote):
    """Seed only the isolated server. The Mac sees these through the real protocol."""
    # Long names exercise HFSX without provisioning hundreds of clients.
    names = [f"wide-{i:03}-" + "x" * 180 + ".txt" for i in range(128)]
    if remote.kind == "S3":
        script = ('mkdir /work/items; for f in "$@"; do : > "/work/items/$f"; done')
        options = ["--config", "/dev/null", "--ask-password=false", "--retries", "1",
                   "--low-level-retries", "1", "copy", "/work/items", remote.root, *remote.args]
        docker("run", *limits(), "--network", remote.lab.name, "--label", remote.lab.label,
               "--entrypoint", "/bin/sh", ALPINE, "-ec",
               script + "; exec rclone " + shlex.join(options), "fixture", *names)
    else:
        root = ("/work/" if remote.kind == "WebDAV" else "/work/files/") + remote.prefix
        docker("exec", "--workdir", root, remote.lab.ids[-1],
               "/bin/sh", "-ec", 'for f in "$@"; do : > "$f"; done', "fixture", *names)
    require(remote.read(names[-1]) == b"", "Wide seed was not visible")


def run_disks(remote, base, *, interrupted=False, wide=False):
    name = "overlap.bin"
    source = "Ação 1.bin"
    payload = bytes(range(256)) * 16384 + bytes(range(137))
    remote.write(name, b"A" * SIZE)
    remote.write(source, payload)
    if wide:
        seed_wide_directory(remote)
    env = dict(swift_env(remote, base, remote.port), MOUNTLY_DOCKER_DISK="interrupted" if interrupted else "1",
               MOUNTLY_DOCKER_WIDE="1" if wide else "0")
    log = base / "mounted.log"
    ready = base / "overlap.ready"
    # A timeout or interruption can occur before the Swift client creates
    # the mount marker. Do not delete a directory it may still be using.
    active = base / "client.in-progress"
    active.touch(exist_ok=False)
    seen = False
    with log.open("wb") as output:
        mac = subprocess.Popen(MAC_TEST, cwd=ROOT, env=env, stdout=output, stderr=subprocess.STDOUT)
        try:
            deadline = time.monotonic() + 180
            while mac.poll() is None:
                require(time.monotonic() < deadline, "Disk conflict took too long")
                if ready.is_file():
                    remote.write(name, b"L" * SIZE)
                    seen = True
                    break
                time.sleep(.03)
        finally:
            (base / "overlap.done").touch(exist_ok=False)
            try:
                mac.wait(timeout=180)
                active.unlink()
            finally:
                report = log.read_text(errors="replace")
                print(report[-1900:], flush=True)
    require(mac.returncode == 0, f"Mounted {remote.kind} client failed ({mac.returncode})")
    require(seen and f"workflow {remote.kind} online" in report, "Missing mounted conflict")
    require_disk_receipt(remote, base, "writing" if interrupted else "closed")
    require(remote.read(name) == b"L" * SIZE, "The Linux version changed")
    require(remote.read(source) == payload and remote.read("sent.bin") == payload,
            "A mounted transfer changed bytes")
    require((base / "saved.bin").read_bytes() == payload, "The local copy changed")
    docker("container", "rm", "-f", "-v", remote.lab.ids.pop())
    # No subprocess.run timeout here. Let the Mac eject its own test disk.
    active.touch(exist_ok=False)
    second = subprocess.run(MAC_TEST, env=dict(env, MOUNTLY_DOCKER_REOPEN="1"), cwd=ROOT,
                            capture_output=True, text=True)
    active.unlink()
    print((second.stdout + second.stderr)[-1600:], flush=True)
    require(second.returncode == 0 and f"workflow {remote.kind} offline" in second.stdout,
            "Missing offline reattachment")
    require(not (base / "mount.in-progress").exists(), "Incomplete ejection")
    require_disk_receipt(remote, base, "closed")
    if interrupted:
        require("PASS interrupted ejection" in second.stdout, "Missed unconfirmed ejection")
    require((base / "recovered.bin").read_bytes() == payload
            and (base / "reopened.bin").read_bytes() == payload, "Disk recovery bytes changed")
    print("PASS", remote.kind, "local copy, upload, conflict, both versions, offline reattachment",
          flush=True)


def run_late(remote, base, port, observe):
    """Place a verified peer write after the last authoritative listing."""
    remote.write("late-update.bin", b"A" * SIZE)
    names = ("late-create.bin", "late-update.bin")
    env = dict(swift_env(remote, base, port), MOUNTLY_DOCKER_LATE="1")
    local_barrier = remote.lab.ftp_server != "fixture"
    if local_barrier:
        env["MOUNTLY_DOCKER_CLIENT_BARRIER"] = "1"
    log = base / "late.log"
    http = remote.kind in ("WebDAV", "S3")
    with log.open("wb") as output:
        mac = subprocess.Popen(MAC_TEST, cwd=ROOT, env=env, stdout=output, stderr=subprocess.STDOUT)
        try:
            if local_barrier:
                for name in names:
                    stem = name.removesuffix(".bin")
                    marker = base / (stem + ".ready")
                    deadline = time.monotonic() + 45
                    while not marker.exists() and mac.poll() is None and time.monotonic() < deadline:
                        time.sleep(.02)
                    require(marker.is_file(), f"Missing pre-command barrier for {name}")
                    try:
                        remote.write(name, b"L" * SIZE)
                    finally:
                        (base / (stem + ".done")).touch(exist_ok=False)
            elif not http:
                cid = remote.lab.ids[-1]
                for name in names:
                    docker("exec", cid, "/bin/sh", "-ec", """
                        i=0
                        while [ ! -f "/work/$1.ready" ] && [ "$i" -lt 400 ]; do
                            i=$((i+1))
                            sleep .04
                        done
                        test -f "/work/$1.ready"
                    """, "peer", name, timeout=25)
                    try:
                        remote.write(name, b"L" * SIZE)
                    finally:
                        docker("exec", cid, "touch", "/work/" + name + ".done")
            mac.wait(timeout=60)
        finally:
            if mac.poll() is None:
                mac.terminate()
                mac.wait(timeout=10)
            report = log.read_text(errors="replace")
            print(report[-1600:], flush=True)
    require(mac.returncode == 0, f"Missing {remote.kind} test results")
    if http:
        require(remote.races == {name: 1 for name in names}, f"Missing peer writes: {remote.races}")
    for name in names:
        outcome = remote.read(name)
        scenario = name.removesuffix(".bin")
        marker = f"MOUNTLY-TEST-{scenario}\n".encode()
        ours = marker + b"M" * (SIZE - len(marker))
        require(outcome in (ours, b"L" * SIZE), "Unknown final content")
        preserved = outcome != ours
        require(f"{scenario} peer-preserved={str(preserved).lower()}" in report,
                f"Clients disagree on {remote.kind}/{name}")
        if observe:
            print("OBSERVED", remote.kind, name, "peer preserved" if preserved else "PEER OVERWRITTEN",
                  flush=True)
        else:
            require(preserved, f"Linux data was overwritten in {remote.kind}/{name}")
            print("PASS", remote.kind, name, "peer preserved during final publication", flush=True)
    docker("container", "rm", "-f", "-v", remote.lab.ids.pop())


def rclone_races(remote, base, port):
    """Observe generic clients independently, never classify a lost peer as safe."""
    binary = Path(os.environ.get("MOUNTLY_RCLONE", ROOT / ".build/tools/rclone")).resolve(strict=True)
    source = base / "alpine-source"
    source.write_bytes(b"Mac rclone writer")
    for flag in ("immutable", "ignore-existing"):
        target = "generic-" + flag
        result = subprocess.run([
            binary, "--config", "/dev/null", "--webdav-vendor", "other",
            "--webdav-url", f"http://127.0.0.1:{port}/", "--retries", "1",
            "--low-level-retries", "1", "copyto", "--" + flag, source, remote.root + "/" + target,
        ], env={"HOME": str(base), "PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"},
           stdin=subprocess.DEVNULL, capture_output=True, timeout=40)
        require(remote.races.get(target) == 1, "Expected a single competing publication")
        after = remote.read(target)
        require(after in (b"Linux peer", source.read_bytes()), "Unexpected remote content")
        preserved = after == b"Linux peer"
        print(f"OBSERVED generic WebDAV rclone --{flag} peer-preserved={preserved} exit={result.returncode}",
              flush=True)


def observe_tls(remote):
    # A client failure is not a Mountly test success. Log the server's count
    # alongside the exit code so a failed setup cannot pass as a safe write.
    lengths = (32771, 65536, SIZE, SIZE, 262144, 1048579)
    for index, size in enumerate(lengths):
        name = f"alpine-probe-{index}.bin"
        payload = b"Q" * size
        try:
            remote.command("rcat", "--size", str(size), remote.root + "/" + name, payload=payload)
        except subprocess.CalledProcessError as error:
            if b"sizes differ" not in error.stderr:
                raise
            code = error.returncode
        else:
            require(remote.read(name) == payload, "rclone reported success with changed data")
            code = 0
        counts = docker("exec", remote.lab.ids[-1], "cat", "/work/received").splitlines()
        require(len(counts) == index + 1, "Wrong STOR count")
        actual = int(counts[-1])
        require((actual == size) == (code == 0), "Inconsistent rclone exit code")
        print(f"OBSERVED {remote.kind} rclone sent={size} received={actual} exit={code}", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--provider", choices=PROVIDERS, action="append")
    parser.add_argument("--skip-build", action="store_true")
    parser.add_argument("--ftp-server", choices=["fixture", "rclone", "proftpd"], default="fixture",
                        help="choose an independent FTP server for mounted transfers or rename races")
    exclusive = parser.add_mutually_exclusive_group()
    exclusive.add_argument("--ftps-refusal", action="store_true",
                           help="exercise a refused FTPS data channel on the rclone server")
    exclusive.add_argument("--documents", action="store_true",
                           help="let Alpine change a file after a live macOS editor uploaded its stage")
    exclusive.add_argument("--appkit", action="store_true",
                           help="intervene during Auto Save, Save, Export and Save As in an AppKit process")
    exclusive.add_argument("--mounted", action="store_true", help="use native macOS test disks")
    exclusive.add_argument("--last-write", action="store_true", help="characterize final server conflicts")
    exclusive.add_argument("--rclone-checks", action="store_true", help="also characterize generic rclone writes")
    exclusive.add_argument("--observe-overwrite", action="store_true",
                           help="observe unsafe RNTO with ordinary FTP servers on synthetic files")
    parser.add_argument("--wide", action="store_true", help="exercise a mounted HFSX root")
    parser.add_argument("--interrupt-after-eject", action="store_true",
                        help="with --mounted, reopen after a lost ejection receipt")
    args = parser.parse_args()
    if args.wide and not args.mounted:
        parser.error("--wide requires --mounted")
    if args.interrupt_after_eject and not args.mounted:
        parser.error("--interrupt-after-eject requires --mounted")
    if (args.mounted or args.documents or args.appkit) and not os.getenv("MOUNTLY_TEST_WATCH_ACTIVE"):
        os.execv(sys.executable, [sys.executable, str(ROOT / "scripts/test_resources.py"), "--",
                                  sys.executable, str(Path(__file__).resolve()), *sys.argv[1:]])
    kinds = args.provider or PROVIDERS
    if args.ftps_refusal:
        if args.provider or args.ftp_server != "fixture":
            parser.error("--ftps-refusal selects its own service and server")
        args.ftp_server = "rclone"
        kinds = ["FTPS-Implicit"]
    elif args.ftp_server == "rclone":
        if not (args.mounted or args.observe_overwrite):
            parser.error("rclone FTP needs --mounted or --observe-overwrite")
        kinds = args.provider or ["FTP"]
        if kinds != ["FTP"]:
            parser.error("Use --ftps-refusal to test the rclone FTPS data channel")
    if args.ftp_server == "proftpd":
        if not (args.mounted or args.observe_overwrite or args.last_write):
            parser.error("ProFTPD needs --mounted, --last-write or --observe-overwrite")
        kinds = args.provider or ["FTP", "FTPS", "FTPS-Implicit"]
        if any(not kind.startswith("FTP") for kind in kinds):
            parser.error("ProFTPD requires FTP or FTPS")
    if args.observe_overwrite:
        if any(not k.startswith("FTP") for k in (args.provider or [])):
            parser.error("--observe-overwrite is for FTP and FTPS")
        kinds = [k for k in kinds if k.startswith("FTP")]
    if not args.skip_build:
        subprocess.run(["swift", "test", "--filter", "dockerPeerPublication"], cwd=ROOT, check=True)
    lab = Lab(ftp_server=args.ftp_server)
    with lab.network():
        for kind in kinds:
            with lab_workspace() as workspace:
                # Consecutive file MOVEs with a zero VFS directory TTL
                # can saturate the single rclone 1.76.1 server CPU on Alpine.
                # Only this editor lab uses 1 ms. Both writers use HTTP,
                # and an independent reader checks every published body.
                remote = Remote(lab, kind, no_replace=args.last_write,
                                dav_cache="1ms" if args.appkit else "0s")
                if args.ftps_refusal:
                    check_ftps_refusal(remote, workspace)
                    continue
                if args.documents or args.appkit:
                    run_documents(remote, workspace, appkit=args.appkit)
                    continue
                if args.mounted:
                    run_disks(remote, workspace, interrupted=args.interrupt_after_eject, wide=args.wide)
                    continue
                with interruptions(remote, late=args.last_write or args.observe_overwrite) as port:
                    if args.last_write or args.observe_overwrite:
                        run_late(remote, workspace, port, args.observe_overwrite)
                        continue
                    if args.rclone_checks:
                        if kind == "WebDAV":
                            rclone_races(remote, workspace, port)
                        elif kind.startswith("FTPS"):
                            observe_tls(remote)
                    run_swift(remote, workspace, port)


if __name__ == "__main__":
    try:
        main()
    except subprocess.CalledProcessError as error:
        # This harness never receives a real account or a host configuration.
        print("Docker lab failure:", (error.stderr or b"")[-600:].decode(errors="replace"))
        raise SystemExit(error.returncode) from None
