"""Common loopback server, test pattern and Alpine peer for cloud copies."""
from collections import Counter
from http.server import BaseHTTPRequestHandler
from loopback_server import ThreadingHTTPServer
import json
from pathlib import Path
import socket
import subprocess
import time
import traceback

CALLS = Counter()
ERRORS = []


class CopyServer(ThreadingHTTPServer):
    request_queue_size = 32

    def handle_error(self, request, address):
        ERRORS.append(traceback.format_exc())


BLOCK = 64 << 10


def sample(index):
    # Mark each position independently, including offsets beyond 16 MiB.
    return index.to_bytes(8, "little") + bytes([index % 256]) * (BLOCK - 8)


def payload(index, mode):
    return sample(index + (65537 if mode == "together" else 0))


def owner(mode):
    if mode in ("smallcopy", "together", "queued"):
        return "test_" + mode
    return "test"


def before_receipt(server, mode):
    if not getattr(server, "hold_receipts", False):
        return
    # The upload has committed. A missing cancellation or a serialized
    # second connection must fail the test, never release the first by time.
    (server.signals / mode).touch(exist_ok=False)
    deadline = time.monotonic() + 40
    release = server.signals / (mode + ".reply")
    while not release.exists():
        assert time.monotonic() < deadline, ("response still blocked", mode)
        time.sleep(0.005)


class CopyService(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    disable_nagle_algorithm = True

    force_close = False

    def setup(self):
        super().setup()
        self.connection.settimeout(15)
        self.owner = None
        if self.server.connection_ms:
            time.sleep(self.server.connection_ms / 1000)

    def log_message(self, *args):
        pass

    def response(self, status, body=b"", headers=()):
        self.send_response(status)
        self.send_header("Content-Length", str(len(body)))
        if self.force_close:
            self.send_header("Connection", "close")
        for key, value in headers:
            self.send_header(key, value)
        self.end_headers()
        self.wfile.write(body)

    def json(self, body, status=200):
        self.response(status, json.dumps(body).encode(), [("Content-Type", "application/json")])

    def body(self, maximum):
        length = int(self.headers["Content-Length"])
        assert 0 < length <= maximum and not self.headers.get("Transfer-Encoding")
        data = self.rfile.read(length)
        assert len(data) == length
        return data

    def stall(self, mode):
        (self.server.signals / mode).touch(exist_ok=False)
        self.connection.settimeout(4)
        try:
            assert self.connection.recv(1) == b""
        except ConnectionResetError:
            pass
        CALLS[mode, "cancelled"] += 1

    def cut(self):
        self.close_connection = True
        self.connection.shutdown(socket.SHUT_RDWR)

    def alpine_writer(self, mode, script):
        from docker_lab import DOCKER, PYTHON, limits
        lab = self.server.lab
        peer = Path(__file__).with_name(script).read_bytes()
        result = subprocess.run([*DOCKER, "run", "-i", *limits(), "--label", lab.label,
                                 "--network", lab.name, "--entrypoint", "python", PYTHON,
                                 "-I", "-", str(self.server.server_port), mode],
                                input=peer, stdout=subprocess.PIPE, check=True, timeout=30)
        return result.stdout.decode().strip()
