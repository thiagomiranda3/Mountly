"""Measure a local vault round trip and four small reads via a disposable WebDAV server."""

import argparse
from hashlib import sha256
import os
from pathlib import Path
import secrets
import subprocess
import tempfile
from threading import Thread

from cheroot.wsgi import Server
from wsgidav.wsgidav_app import WsgiDAVApp


def serve(directory, reads, before=None):
    app = WsgiDAVApp({"provider_mapping": {"/": str(directory)},
                      "simple_dc": {"user_mapping": {"*": True}},
                      "http_authenticator": {"domain_controller": None}, "verbose": 0})

    def measure(environ, respond):
        method = environ["REQUEST_METHOD"]
        if method not in ("GET", "HEAD", "OPTIONS", "PROPFIND"):
            respond("405 Method Not Allowed", [("Content-Length", "0")])
            return
        if before is not None:
            before(method)
        body = app(environ, respond)
        stat = [environ.get("HTTP_RANGE", "all"), 0]
        if method == "GET":
            reads.append(stat)
        try:
            for part in body:
                stat[1] += len(part)
                yield part
        finally:
            if hasattr(body, "close"):
                body.close()

    server = Server(("127.0.0.1", 0), measure)
    server.prepare()
    worker = Thread(target=server.serve, daemon=True)
    worker.start()
    return server, worker


def digest(path):
    h = sha256()
    with path.open("rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            h.update(block)
    return h.hexdigest()


def reader_config(root, binary, password, port, *, local_writer=False):
    token = subprocess.run(
        [binary, "--config", "/dev/null", "obscure", "-"], cwd=root,
        env={"HOME": str(root), "PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"},
        input=password, stdout=subprocess.PIPE, timeout=15, check=True).stdout.decode().strip()
    config = root / "reader.conf"
    config.touch(mode=0o600, exist_ok=False)
    config.write_text(
        "[localdav]\ntype = webdav\nvendor = other\n"
        f"url = http://127.0.0.1:{port}/\n\n"
        "[reader]\ntype = crypt\nremote = localdav:sealed\n"
        f"filename_encryption = standard\ndirectory_name_encryption = true\npassword = {token}\n")
    if local_writer:
        with config.open("a", encoding="utf8") as out:
            out.write(f"\n[writer]\ntype = crypt\nremote = ./dav/sealed\npassword = {token}\n")
    return config


def run(root, args):
    binary = Path(os.environ.get("MOUNTLY_RCLONE", ".build/tools/rclone")).resolve(strict=True)
    dav = root / "dav"
    dav.mkdir(mode=0o700)
    original = root / "original"
    with original.open("xb") as f:
        for _ in range(args.mib):
            f.write(os.urandom(1 << 20))
        f.write(os.urandom(137))
    reference = digest(original)
    password = secrets.token_urlsafe(30).encode()
    (root / "secret").write_bytes(password)
    reads = []
    server, worker = serve(dav, reads)
    try:
        reader_config(root, binary, password, server.bind_addr[1])
        command = ["swift", "test", "-c", args.configuration]
        if args.skip_build:
            command.append("--skip-build")
        env = dict(os.environ, MOUNTLY_VAULT_COST=str(root), MOUNTLY_RCLONE=str(binary))
        subprocess.run([*command, "--filter", "vaultCostFixture"], check=True, env=env, timeout=900)
    finally:
        server.stop()
        worker.join(timeout=5)
    if worker.is_alive() or len(reads) < 4:
        raise RuntimeError("Incomplete WebDAV observations")
    if not all(digest(root / name) == reference for name in ("original", "restored")):
        raise RuntimeError("Original or restored bytes changed")
    total = sum(count for _, count in reads)
    print("VAULT_DAV", args.mib, "MiB", len(reads), "GETs", total, "body_bytes", reads)
    if not 4 * 8193 <= total < original.stat().st_size:
        raise RuntimeError("Unexpected traffic for four short ranges")
    print("PASS independent byte comparison and bounded partial reads")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--configuration", choices=["debug", "release"], default="release")
    parser.add_argument("--skip-build", action="store_true")
    parser.add_argument("--mib", type=int, default=128)
    args = parser.parse_args()
    if not 4 <= args.mib <= 1024:
        parser.error("--mib must be between 4 and 1024")
    with tempfile.TemporaryDirectory(prefix="mountly-vault-cost-") as temp:
        run(Path(temp).resolve(), args)


if __name__ == "__main__":
    main()
