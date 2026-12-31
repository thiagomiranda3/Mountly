"""Measure the automatic-preparation transfer in isolated Swift processes."""

from itertools import product
from http.server import BaseHTTPRequestHandler
from loopback_server import ThreadingHTTPServer
import os
from pathlib import Path
import subprocess
from threading import Thread


class Original(BaseHTTPRequestHandler):
    def do_GET(self):
        path = self.path.removeprefix("/mountly-test").lstrip("/")
        size = {"warm": 1 << 20, "maximum": 64 << 20, "incoming": 32 << 20}.get(path)
        if (
            not size
            or self.headers.get("Range") != f"bytes=0-{size - 1}"
            or self.headers.get("If-Match") != '"original"'
        ):
            self.send_error(412)
            return
        self.server.paths.append(self.path)
        self.send_response(206)
        self.send_header("Content-Length", str(size))
        self.send_header("Content-Range", f"bytes 0-{size - 1}/{size}")
        self.send_header("ETag", '"original"')
        self.end_headers()
        block = b"5" * (64 << 10)
        for _ in range(size // len(block)):
            self.wfile.write(block)


def main():
    os.chdir(Path(__file__).resolve().parents[1])
    subprocess.run(["swift", "build", "--build-tests"], check=True)
    with ThreadingHTTPServer(("127.0.0.1", 0), Original) as server:
        server.paths = []
        Thread(target=server.serve_forever, daemon=True).start()
        try:
            for incoming, s3 in product(("0", "1"), repeat=2):
                env = dict(os.environ, MOUNTLY_PRELOAD_PORT=str(server.server_port),
                           MOUNTLY_PRELOAD_S3=s3, MOUNTLY_PRELOAD_INCOMING=incoming)
                subprocess.run(
                    ["swift", "test", "--skip-build", "--filter", "measureAutomaticOriginal"],
                    env=env, check=True,
                )
                prefix = "/mountly-test" if s3 == "1" else ""
                expected = (
                    [prefix + "/warm"] * 2 + [prefix + "/incoming"] * 2 if incoming == "1"
                    else [prefix + "/warm", prefix + "/maximum"]
                )
                if server.paths != expected:
                    raise RuntimeError(f"Unexpected GET sequence {server.paths}")
                server.paths.clear()
        finally:
            server.shutdown()


if __name__ == "__main__":
    main()
