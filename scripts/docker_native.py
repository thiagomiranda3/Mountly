"""Disposable, unprivileged Docker services for the macOS native share tests."""

import subprocess
import time

from docker_lab import ALPINE, DOCKER, ROOT, docker, require


class NativeFiles:
    """Read the Linux backing store directly, independent of the mounted client."""

    def __init__(self, lab, kind, share, size):
        base = "/work/export"
        self.directory = base + "/" + share
        if kind == "smb":
            image = docker("build", "--quiet", "-", timeout=240,
                           data=(ROOT / "scripts/docker/Native.Dockerfile").read_bytes())
            port = 1445
            start = ["/usr/bin/portable-smb-server", "-guest", "-ip", "0.0.0.0",
                     "-port", str(port), "-folder", self.directory, "-share", share]
        else:
            image = ALPINE
            port = 2049
            start = ["rclone", "serve", "nfs", "--config", "/dev/null", "--addr", "0.0.0.0:2049",
                     "--vfs-cache-mode", "full", "--vfs-write-back", "0s",
                     "--cache-dir", "/work/cache", base]
        # Prepare the data before starting either service. No host paths or
        # privileges are passed through to the guest.
        setup = """
            d=$1
            count=$2
            shift 2
            umask 077
            mkdir -p "$d"
            printf "keep" >"$d/Original.txt"
            head -c "$count" /dev/zero | tr '\\000' 'A' >"$d/Target.bin"
            exec "$@"
        """
        self.port = lab.server(
            kind, port, image, ["--entrypoint", "/bin/sh"],
            ["-ec", setup, "start", self.directory, str(size), *start])
        self.cid = lab.ids[-1]
        for _ in range(60):
            log = self.log()
            if f":{port}" in log:
                break
            time.sleep(.1)
        else:
            raise RuntimeError(f"{kind} did not report a listening address: {self.log()[-300:]}")
        require(self.read("Original.txt") == b"keep", "Invalid original")
        require(self.read("Target.bin") == b"A" * size, "Invalid test target")
        print(f"Ready {kind} in Docker on loopback port {self.port}", flush=True)

    def log(self):
        return subprocess.run([*DOCKER, "logs", self.cid], stdout=subprocess.PIPE,
                              stderr=subprocess.STDOUT, text=True, timeout=10, check=True).stdout

    def read(self, name):
        return subprocess.run([*DOCKER, "exec", self.cid, "cat", self.directory + "/" + name],
                              capture_output=True, timeout=20, check=True).stdout

    def missing(self, name):
        docker("exec", self.cid, "/bin/sh", "-ec", 'test ! -e "$1" && test ! -L "$1"',
               "exists", self.directory + "/" + name)
        return True
