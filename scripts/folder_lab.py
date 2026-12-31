"""Restart Swift after item 8000, independently audit all local bytes and GETs."""
from collections import Counter
from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler
from loopback_server import ThreadingHTTPServer
import argparse
import os
from pathlib import Path
import subprocess
import tempfile
import threading
import uuid

from fixture_protocols import read_propfind


def response(name, tag="v1", directory=False):
    kind = "<D:collection/>" if directory else ""
    validator = f'<D:getetag>"{tag}"</D:getetag>' if tag else ""
    return f"""<D:response><D:href>/{name}</D:href><D:propstat><D:prop>
      <D:resourcetype>{kind}</D:resourcetype><D:getcontentlength>8</D:getcontentlength>
      {validator}</D:prop>
      <D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>"""


class Batch(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def parse_request(self):
        if not super().parse_request():
            return False
        self.server.methods[self.command] += 1
        return True

    def do_PROPFIND(self):
        read_propfind(self)
        if self.path == "/":
            entries = response("Batch/", directory=True)
        elif self.path == "/Batch/":
            entries = "".join(
                response(f"Batch/{i:08d}", None if self.server.mode.startswith("weak")
                         else "v2" if i == 9 and self.server.changed else "v1")
                for i in range(self.server.size)
            )
        else:
            self.send_error(404)
            return
        body = ('<D:multistatus xmlns:D="DAV:">' + entries + "</D:multistatus>").encode()
        self.send_response(207)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        mode = self.server.mode
        weak = mode.startswith("weak")
        expected = None if weak else '"v1"'
        if self.headers.get("If-Match") != expected or self.headers.get("Range") != "bytes=0-7":
            self.send_error(412)
            return
        item = self.path.split("/")[-1]
        self.server.reads[item] += 1
        self.send_response(206)
        self.send_header("Content-Length", "8")
        self.send_header("Content-Range", "bytes 0-7/8")
        if not weak:
            self.send_header("ETag", '"v1"')
        self.end_headers()
        payload = item.encode()
        if (mode.startswith("recheck-") and mode != "recheck-stable"
                and item == "00000001" and self.server.reads[item] >= 2):
            payload = b"changed!"
        if item == "00000009":
            if mode == "changed-tag":
                self.server.changed = True
            if mode == "cut-wire":
                payload = payload[:4]
                self.close_connection = True
            if weak and self.server.reads[item] >= (2 if mode == "weak-copy" else 3):
                payload = b"changed!"
        self.wfile.write(payload)


def recheck_batches(server, env, run):
    # Every response keeps its strong-looking ETag and eight-byte length.
    # Verify the actual GET count independently from the client process.
    for mode in ("resume", "picked", "paused", "final", "stable"):
        with tempfile.TemporaryDirectory(dir=env["MOUNTLY_BATCH_LAB"]) as target:
            server.mode = "recheck-" + mode
            server.size = 4
            server.changed = False
            server.reads.clear()
            server.methods.clear()
            run(server.mode, target)
            assert set(server.methods) == {"PROPFIND", "GET"}, server.methods
            base = Path(target)
            assert server.reads["00000001"] == 2, server.reads
            if mode == "stable":
                assert server.reads == Counter(
                    {"00000000": 2, "00000001": 2, "00000002": 1, "00000003": 1}
                ), server.reads
                assert [p.name for p in base.iterdir()] == ["Recovered"]
                tree = base / "Recovered"
                assert len(list(tree.iterdir())) == 4
            else:
                assert not (base / "Recovered").exists()
                partial, = base.glob("*.batch")
                tree = partial / "contents"
            if mode == "picked":
                assert server.reads["00000003"] == 0
            for item in tree.iterdir():
                assert item.read_bytes() == item.name.encode()
            print("PASS WebDAV same ETag", mode, dict(server.reads), flush=True)


@contextmanager
def batch_service(folder, profile=None, port=0, skip_build=False):
    """A new loopback service and fresh read counters for every session."""
    with ThreadingHTTPServer(("127.0.0.1", port), Batch) as server:
        server.reads = Counter()
        server.methods = Counter()
        server.changed = False
        server.mode = ""
        server.size = 10_000
        threading.Thread(target=server.serve_forever, daemon=True).start()
        env = dict(os.environ, MOUNTLY_BATCH_ID=str(profile or uuid.uuid4()), MOUNTLY_BATCH_LAB=folder,
                   MOUNTLY_BATCH_PORT=str(server.server_port))

        def run(action, target=folder):
            command = ["swift", "test"]
            if skip_build:
                command.append("--skip-build")
            result = subprocess.run([*command, "--filter", "folderRestart"],
                                    env=dict(env, MOUNTLY_BATCH_LAB=target, MOUNTLY_BATCH_ACTION=action),
                                    stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
            print(result.stdout[-800:], flush=True)
            if action == "stop":
                if not result.returncode or "INTERRUPT after 8000" not in result.stdout:
                    raise RuntimeError("The copy did not stop at 8000 files")
            else:
                result.check_returncode()
                if "folderRestart() passed" not in result.stdout:
                    raise RuntimeError("The folder test did not run")

        try:
            yield server, env, run
        finally:
            server.shutdown()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--recheck-only", action="store_true")
    options = parser.parse_args()
    with tempfile.TemporaryDirectory() as folder:
        base = Path(folder)
        with batch_service(folder) as (server, env, run):
            recheck_batches(server, env, run)
            if options.recheck_only:
                return
            server.mode = ""
            server.size = 10_000
            server.reads.clear()
            server.methods.clear()
            run("preview")
            assert not list(base.iterdir())
            assert server.methods == Counter(PROPFIND=4), server.methods
            print("PASS preview + revalidation, 10000 names, 4 listings, 0 GETs and 0 writes", flush=True)
            for mode in ("changed-tag", "cut-wire", "weak-copy", "weak-final", "new-items"):
                server.mode = mode
                server.size = 10_000 if mode == "new-items" else 16
                server.changed = False
                server.reads.clear()
                server.methods.clear()
                run(mode)
                assert set(server.methods) <= {"PROPFIND", "GET"}, server.methods
                if mode == "new-items":
                    assert len(list(base.iterdir())) == server.size
                    assert server.methods == Counter(PROPFIND=8, GET=server.size), server.methods
                    for i in range(server.size):
                        item = f"{i:08d}"
                        assert (base / item).read_bytes() == item.encode()
                        assert server.reads[item] == 1
                        (base / item).unlink()
                else:
                    expected = {"weak-copy": 2, "weak-final": 3}.get(mode, 1)
                    assert server.reads["00000009"] >= expected, server.reads
                assert not list(base.iterdir())
                print("PASS reviewed copy", mode, dict(server.methods), flush=True)
            server.mode = ""
            server.reads.clear()
            run("stop")
            partial, = base.glob("*.batch")
            tree = partial / "contents"
            assert len(list(tree.iterdir())) == 8000 and not (base / "Recovered").exists()
            # A new directory or journal at the same path must not inherit
            # the interrupted transfer, even with a byte-for-byte receipt.
            original = base / "retained"
            tree.rename(original)
            tree.mkdir(mode=0o700)
            run("reject")
            assert not list(tree.iterdir()) and len(list(original.iterdir())) == 8000
            tree.rmdir()
            original.rename(tree)
            progress = partial / "progress"
            progress.rename(original)
            progress.write_bytes(original.read_bytes())
            run("reject")
            assert progress.read_bytes() == original.read_bytes()
            progress.unlink()
            original.rename(progress)
            assert sum(server.reads.values()) == 8000
            print("PASS replacement tree and duplicate journal, no extra GETs", flush=True)
            server.changed = True
            run("reject")
            server.changed = False
            sample = tree / "00000003"
            sample.write_bytes(b"modified")
            run("reject")
            assert sample.read_bytes() == b"modified"
            sample.write_bytes(b"00000003")
            assert sum(server.reads.values()) == 8000
            # Simulate a torn last receipt after an otherwise durable rename.
            with (partial / "progress").open("r+b") as file:
                file.truncate(file.seek(0, 2) - 7)
            run("resume")
            assert list(base.iterdir()) == [base / "Recovered"]
            assert len(list((base / "Recovered").iterdir())) == 10_000
            for i in range(10_000):
                item = f"{i:08d}"
                assert (base / "Recovered" / item).read_bytes() == item.encode()
                assert server.reads[item] == (2 if i < 8000 else 1)
            print("PASS 10000 files, restart at 8000, 7999 receipts and one torn record rechecked, 2000 pending, both edits preserved")


if __name__ == "__main__":
    main()
