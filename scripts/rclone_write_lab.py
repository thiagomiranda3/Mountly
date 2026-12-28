#!/usr/bin/env python3
"""Evaluate rclone's generic create flags against a second, local WebDAV writer."""
import os
from pathlib import Path
import subprocess
import tempfile
from threading import Thread
from urllib.parse import urlsplit

from cheroot.wsgi import Server
from wsgidav.wsgidav_app import WsgiDAVApp


def run(base):
    binary = Path(os.environ.get("MOUNTLY_RCLONE", ".build/tools/rclone")).resolve(strict=True)
    root = base / "dav"
    root.mkdir()
    app = WsgiDAVApp({"provider_mapping": {"/": str(root)},
                      "simple_dc": {"user_mapping": {"*": True}},
                      "http_authenticator": {"domain_controller": None}, "verbose": 0})
    peer = b"published by peer"
    observed = {}

    def concurrent(environ, respond):
        method = environ["REQUEST_METHOD"]
        target = (urlsplit(environ.get("HTTP_DESTINATION", "")).path
                  if method in ("COPY", "MOVE") else environ["PATH_INFO"])
        if method in ("PUT", "MOVE", "COPY") and target in ("/ignore-existing", "/immutable"):
            dest = root / target[1:]
            if not dest.exists():
                # Second writer publishes between the last check and the actual request.
                with dest.open("xb") as output:
                    output.write(peer)
                observed[dest.name] = method
        return app(environ, respond)

    server = Server(("127.0.0.1", 0), concurrent)
    server.prepare()
    thread = Thread(target=server.serve, daemon=True)
    thread.start()
    try:
        conf = base / "rclone.conf"
        conf.write_text(f"[localdav]\ntype = webdav\nvendor = other\n"
                        f"url = http://127.0.0.1:{server.bind_addr[1]}/\n", encoding="utf8")
        sample = base / "source"
        sample.write_bytes(b"different local file")
        for flag in ("ignore-existing", "immutable"):
            result = subprocess.run(
                [binary, "--config", conf, "--ask-password=false", "copyto", "--" + flag,
                 "--retries", "1", "--low-level-retries", "1", sample, "localdav:" + flag],
                env={"HOME": str(base), "PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"},
                stdin=subprocess.DEVNULL, capture_output=True, timeout=30)
            assert flag in observed, "Did not reach publication"
            after = (root / flag).read_bytes()
            assert after in (peer, sample.read_bytes())
            print(f"rclone --{flag} via {observed[flag]} peer-preserved={after == peer} "
                  f"exit={result.returncode}")
    finally:
        server.stop()
        thread.join(timeout=5)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="mountly-rclone-write-") as base:
        run(Path(base).resolve())
