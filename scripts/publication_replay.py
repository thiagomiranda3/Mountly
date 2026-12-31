"""Detect implicit replay of a mutation which lost its reply on a reused connection."""

import argparse
from collections import Counter
from http.server import BaseHTTPRequestHandler
from loopback_server import ThreadingHTTPServer
import os
import subprocess
from threading import Thread

from test_resources import watching

CASES = {root + mode: "PUT" if mode in ("body", "empty", "part") else mode
         for root, modes in (("/mountly-test/", ["body", "part", "empty", "POST", "DELETE"]),
                             ("/", ["body", "empty", "COPY", "MOVE", "MKCOL", "DELETE"]))
         for mode in modes}
BODY = bytes(range(256)) * 512 + b"\0"


class ReplyLoss(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def send(self, status, data=b""):
        self.send_response(status)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_HEAD(self):
        self.server.opened[self.path] = self.client_address
        self.send(200)

    def change(self):
        server = self.server
        size = int(self.headers.get("Content-Length", 0))
        data = self.rfile.read(size)
        if "/next-" in self.path:
            root, index = self.path.rsplit("next-", 1)
            if self.command != "PUT" or data != BODY or self.headers.get("If-None-Match") != "*":
                server.invalid.add(self.path)
            server.series.setdefault(root, []).append((index, self.client_address))
            return self.send(201)
        server.attempts[self.path] += 1
        if server.attempts[self.path] != 1:
            # Even a valid refusal on the second attempt would misclassify
            # the unknown outcome of the first one.
            return self.send(412)
        mode = self.path.split("/")[-1]
        expected = BODY if mode in ("body", "POST") else BODY[127:65664] if mode == "part" else b""
        if (self.command != CASES.get(self.path) or data != expected
                or server.opened.get(self.path) != self.client_address):
            server.invalid.add(self.path)
        server.current[self.path] = b"other writer"
        self.close_connection = True

    do_DELETE = do_MOVE = do_COPY = do_POST = do_PUT = do_MKCOL = change

    def do_GET(self):
        self.server.reads[self.path] += 1
        self.send(200, self.server.current.get(self.path, b""))


def run(args):
    with ThreadingHTTPServer(("127.0.0.1", 0), ReplyLoss) as origin:
        origin.attempts = Counter()
        origin.reads = Counter()
        origin.invalid = set()
        origin.opened = {}
        origin.series = {}
        origin.current = {}
        worker = Thread(target=origin.serve_forever, daemon=True)
        worker.start()
        try:
            cmd = ["swift", "test", "--filter", "httpPublicationLosesReusedConnection"]
            if args.skip_build:
                cmd.append("--skip-build")
            result = subprocess.run(cmd, timeout=420, env=dict(
                os.environ, MOUNTLY_REPLAY_PORT=str(origin.server_port)))
        finally:
            origin.shutdown()
            worker.join()
        expected = Counter(CASES.keys())
        if origin.invalid or origin.attempts != expected or origin.reads != expected:
            raise RuntimeError(f"Wrong connection or body: {origin.invalid}, "
                               f"requests: {origin.attempts}, reads: {origin.reads}")
        for root in ("/", "/mountly-test/"):
            calls = origin.series.get(root, [])
            if [i for i, _ in calls] != ["0", "1", "2"] or len({addr for _, addr in calls}) != 1:
                raise RuntimeError(f"Healthy connection was not reused for {root}")
        result.check_returncode()
        print("PASS six independent PUTs on two healthy connections")
        print("PASS lost S3 and WebDAV replies on reused connections,", len(expected),
              "accepted requests, no repeated mutation, other writer visible")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--skip-build", action="store_true")
    with watching():
        run(parser.parse_args())
