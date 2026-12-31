"""Verify a reviewed COPY on a disposable WsgiDAV server, including late writers."""
import argparse
from collections import Counter
from contextlib import nullcontext
from http.client import HTTPConnection
from http.server import BaseHTTPRequestHandler
from loopback_server import ThreadingHTTPServer
import os
from pathlib import Path
import subprocess
import sys
import tempfile
from threading import Thread
from urllib.parse import unquote, urlsplit
from uuid import uuid4

from dav_lock_lab import lock_from_peer
from dav_write_lab import running, WsgiDAVApp
from fixture_protocols import quoted_validators

MODES = ("good", "lost", "occupied", "swapped", "corrupt", "changed", "alias",
         "early", "multistatus", "empty", "locked", "same", "cancel")
NAMES = ("A.bin", "B.txt", "C.dat")
PEER = b"Written independently by the other client"
PAYLOAD = {"A.bin": b"first payload", "B.txt": b"second payload", "C.dat": b""}
LARGE = bytes(range(256)) * 16384 + b"tail"


def peer_write(lab, port, path):
    program = """
import sys
from http.client import HTTPConnection
host, port, path = sys.argv[1:]
body = sys.stdin.buffer.read()
client = HTTPConnection(host, int(port), timeout=8)
client.request("PUT", path, body)
reply = client.getresponse()
reply.read()
assert reply.status in (201, 204), reply.status
client.request("GET", path)
read = client.getresponse()
assert read.status == 200 and read.read() == body
client.close()
"""
    if lab:
        from docker_lab import DOCKER, PYTHON, limits
        command = [*DOCKER, "run", "-i", *limits(), "--label", lab.label, "--network", lab.name,
                   "--entrypoint", "python", PYTHON, "-I", "-c", program, "host.docker.internal"]
    else:
        command = [sys.executable, "-I", "-c", program, "127.0.0.1"]
    subprocess.run([*command, str(port), path], input=PEER, timeout=18, check=True)
    print("PASS independent", "Alpine" if lab else "process", "write", path, flush=True)


def server(root):
    dav = WsgiDAVApp({
        "provider_mapping": {"/": str(root)}, "simple_dc": {"user_mapping": {"*": True}},
        "http_authenticator": {"domain_controller": None}, "verbose": 0})

    def service(env, respond):
        if env["REQUEST_METHOD"] == "PROPFIND":
            return quoted_validators(dav, env, respond)
        return dav(env, respond)

    return running(service)


def exercise(base, command, lab):
    root = base / "server"
    for mode in MODES:
        path = root / mode
        path.mkdir(parents=True)
        for name, content in PAYLOAD.items():
            (path / name).write_bytes(LARGE if mode == "good" and name == "A.bin" else content)

    errors = []
    copies = Counter()
    reads = Counter()

    class Proxy(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *args):
            pass

        def handle_one_request(self):
            try:
                super().handle_one_request()
            except ConnectionResetError:
                self.close_connection = True

        def forward(self):
            client = HTTPConnection("127.0.0.1", upstream, timeout=15)
            try:
                method = self.command
                path = unquote(urlsplit(self.path).path)
                mode, name = path.split("/")[1], path.rsplit("/", 1)[-1]
                headers = {k: v for k, v in self.headers.items()
                           if k.lower() not in {"connection", "proxy-connection"}}
                request = self.rfile.read(int(self.headers.get("Content-Length", 0)))
                if method == "COPY":
                    assert not request and mode in MODES and name in NAMES
                    target = urlsplit(self.headers["Destination"])
                    assert target.scheme == "http" and target.hostname == "127.0.0.1"
                    assert target.port == self.server.server_port and not target.query
                    assert unquote(target.path) == f"/{mode}/copy-{name}"
                    assert self.headers["Overwrite"] == "F"
                    assert self.headers["If-Match"].startswith('"') and reads[mode, name] >= 2
                    copies[mode, name] += 1
                    assert copies[mode, name] == 1, ("replay", mode, name)
                    if name == "B.txt" and mode in ("occupied", "swapped"):
                        peer_write(lab, upstream, target.path if mode == "occupied" else path)
                    if name == "B.txt" and mode == "early":
                        self.send_response(201)
                        self.send_header("Content-Length", "0")
                        self.end_headers()
                        return
                elif method == "GET":
                    assert self.headers["If-Match"].startswith('"')
                    reads[mode, name] += 1
                else:
                    assert method == "PROPFIND", method

                client.request(method, self.path, body=request, headers=headers)
                response = client.getresponse()
                status = response.status
                body = response.read()
                if method == "COPY":
                    if name == "B.txt" and mode in ("occupied", "swapped"):
                        assert status == 412, (status, mode)
                    else:
                        assert status == 201, (status, mode, name)
                    if name == "B.txt":
                        target = root / mode / ("copy-" + name)
                        if mode == "lost":
                            self.close_connection = True
                            return
                        if mode == "corrupt":
                            target.write_bytes(b"X" * len(PAYLOAD[name]))
                        elif mode == "changed":
                            peer_write(lab, upstream, path)
                        elif mode == "alias":
                            target.rename(target.with_name("COPY-B.txt"))
                        elif mode == "empty":
                            target.write_bytes(b"")
                        elif mode == "multistatus":
                            status = 207
                if method == "GET" and mode == "same" and name == "A.bin" and reads[mode, name] == 2:
                    body = b"Y" * len(body)
                self.send_response(status)
                for key, value in response.getheaders():
                    if key.lower() not in {"transfer-encoding", "connection", "date", "server", "content-length"}:
                        self.send_header(key, value)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
            except Exception as error:
                errors.append(repr(error))
                self.close_connection = True
            finally:
                client.close()

        do_COPY = do_PROPFIND = do_GET = do_PUT = do_DELETE = do_MOVE = forward

    with server(root) as upstream, ThreadingHTTPServer(("127.0.0.1", 0), Proxy) as proxy:
        lock_from_peer(upstream, "/locked/A.bin")
        worker = Thread(target=proxy.serve_forever, daemon=True)
        worker.start()
        try:
            env = dict(os.environ, MOUNTLY_DAV_DUPLICATE_ROOT=str(base),
                       MOUNTLY_DAV_DUPLICATE_ID=str(uuid4()),
                       MOUNTLY_DAV_DUPLICATE_PORT=str(proxy.server_port))
            env.pop("MOUNTLY_DAV_DUPLICATE_REOPEN", None)
            subprocess.run(command, env=env, check=True, timeout=420)
            assert not errors, errors
            assert copies["lost", "C.dat"] == 0
            env["MOUNTLY_DAV_DUPLICATE_REOPEN"] = "1"
            subprocess.run(command, env=env, check=True, timeout=150)
        finally:
            proxy.shutdown()
            worker.join(5)
            if errors:
                print("DAV proxy failures:", errors, flush=True)
    assert not errors, errors
    for mode in MODES:
        expected = dict(PAYLOAD)
        if mode == "good":
            expected["A.bin"] = LARGE
        n = 3 if mode in ("good", "lost") else 2
        if mode in ("locked", "same", "cancel"):
            n = int(mode == "cancel")
        for i, name in enumerate(NAMES):
            assert copies[mode, name] == int(i < n), (mode, name, copies)
            if i < n:
                expected["copy-" + name] = expected[name]
        if mode in ("swapped", "early"):
            del expected["copy-B.txt"]
        if mode in ("swapped", "changed"):
            expected["B.txt"] = PEER
        if mode == "occupied":
            expected["copy-B.txt"] = PEER
        if mode == "alias":
            expected["COPY-B.txt"] = expected.pop("copy-B.txt")
        if mode == "corrupt":
            expected["copy-B.txt"] = b"X" * len(PAYLOAD["B.txt"])
        if mode == "empty":
            expected["copy-B.txt"] = b""
        found = {file.name: file.read_bytes() for file in (root / mode).iterdir()}
        assert found == expected, (mode, list(found))
    print("PASS 13 DAV batches,", sum(copies.values()), "conditional COPY requests, no replay or original removed")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--skip-build", action="store_true")
    parser.add_argument("--tsan", action="store_true")
    parser.add_argument("--docker", action="store_true")
    args = parser.parse_args()
    command = ["swift", "test"]
    if args.tsan:
        command += ["--scratch-path", ".build/tsan-rc", "--sanitize=thread"]
    if args.skip_build:
        command.append("--skip-build")
    command += ["--filter", "davDuplicateLaboratory"]
    lab = None
    if args.docker:
        from docker_lab import Lab, PYTHON, pull_if_missing
        lab = Lab()
        pull_if_missing(PYTHON)
    with (lab.network() if lab else nullcontext()), tempfile.TemporaryDirectory(prefix="mountly-dav-copy-") as temp:
        exercise(Path(temp), command, lab)
