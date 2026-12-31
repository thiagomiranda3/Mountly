#!/usr/bin/env python3
"""Real local Linux peers on a private Docker network. No host mounts."""

import argparse
from contextlib import ExitStack, contextmanager
import os
from pathlib import Path
import secrets
import socket
import subprocess
import sys
import tempfile
import time
import uuid

from docker_faults import interruptions

ALPINE = "docker.io/rclone/rclone:1.76.1@sha256:62dae32d3bf7a5d665b6bdb184ae8a154f94a4ef3481de0172d9f25768166134"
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
    def __init__(self):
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
    def __init__(self, lab, kind):
        self.lab = lab
        self.kind = kind
        self.races = {}
        self.prefix = str(uuid.uuid4())
        self.mac_trust = self.peer_trust = None
        if kind == "WebDAV":
            self.port = lab.server("dav", 8080, ALPINE, [], [
                "--config", "/dev/null", "serve", "webdav", "/work", "--addr", ":8080",
                "--etag-hash", "SHA-256", "--dir-cache-time", "0s", "--vfs-cache-mode", "off",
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
            self.start_files()
        else:
            raise ValueError(kind)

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

    def start_files(self):
        ssh = self.kind == "SFTP"
        host = self.kind.replace("-", "").lower()
        command = [self.kind]
        flags = []
        if not ssh:
            first, last = passive_ports()
            flags = ["-p", f"127.0.0.1:{first}-{last}:{first}-{last}"]
            command += [host, str(first), str(last)]
        if self.lab.files is None:
            self.lab.files = docker("build", "--quiet", str(ROOT / "scripts/docker"), timeout=300)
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


def run_swift(remote, base, port):
    for name in ("replace.bin", "stale.bin", "update.bin", "drop.bin", "short.bin"):
        remote.write(name, b"A" * SIZE)
    env = dict(os.environ, MOUNTLY_DOCKER_PEER=str(base), MOUNTLY_DOCKER_PROVIDER=remote.kind,
               MOUNTLY_DOCKER_PYTHON=sys.executable, MOUNTLY_DOCKER_PAUSE=str(ROOT / "scripts/two_macs.py"),
               MOUNTLY_DOCKER_PREFIX=remote.prefix, MOUNTLY_DOCKER_PORT=str(port))
    env.pop("MOUNTLY_DOCKER_REOPEN", None)
    if remote.mac_trust:
        trust = base / "public"
        trust.write_text(remote.mac_trust, encoding="ascii")
        env["MOUNTLY_TEST_HOSTS" if remote.kind == "SFTP" else "MOUNTLY_TEST_CA"] = str(trust)
    cmd = ["swift", "test", "--skip-build", "--filter", "dockerPeerPublication"]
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
    parser.add_argument("--rclone-checks", action="store_true", help="also characterize generic rclone writes")
    args = parser.parse_args()
    if not args.skip_build:
        subprocess.run(["swift", "test", "--filter", "dockerPeerPublication"], cwd=ROOT, check=True)
    lab = Lab()
    with lab.network():
        for kind in args.provider or PROVIDERS:
            with tempfile.TemporaryDirectory(prefix="mountly-alpine-") as workspace:
                remote = Remote(lab, kind)
                with interruptions(remote) as port:
                    if args.rclone_checks:
                        if kind == "WebDAV":
                            rclone_races(remote, Path(workspace).resolve(), port)
                        elif kind.startswith("FTPS"):
                            observe_tls(remote)
                    run_swift(remote, Path(workspace).resolve(), port)


if __name__ == "__main__":
    try:
        main()
    except subprocess.CalledProcessError as error:
        # This harness never receives a real account or a host configuration.
        print("Docker lab failure:", (error.stderr or b"")[-600:].decode(errors="replace"))
        raise SystemExit(error.returncode) from None
