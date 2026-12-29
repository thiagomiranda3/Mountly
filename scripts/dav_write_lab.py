"""Measure actual DAV reads during a mounted edit, including a reused validator."""
import os
import re
import subprocess
import tempfile
import threading
import time
from contextlib import contextmanager
from pathlib import Path
from cheroot.wsgi import Server
from wsgidav.wsgidav_app import WsgiDAVApp


@contextmanager
def running(app):
    server = Server(("127.0.0.1", 0), app)
    server.prepare()
    worker = threading.Thread(target=server.serve, daemon=True)
    worker.start()
    try:
        yield server.bind_addr[1]
    finally:
        server.stop()
        worker.join(5)


def exercise(root):
    remote = root / "server"
    remote.mkdir()
    item = remote / "Proof.bin"
    size = (4 << 20) - 127
    item.write_bytes(b"A" * size)
    app = WsgiDAVApp({
        "provider_mapping": {"/": str(remote)},
        "simple_dc": {"user_mapping": {"*": True}},
        "http_authenticator": {"domain_controller": None},
        "verbose": 0,
    })
    changed = set()
    events = {s: [] for s in ["replace", "again", "changed", "stale", "network"]}
    changes = {"changed": b"Z", "stale": b"Y", "network": b"X"}
    lock = threading.Lock()
    transferred = dict.fromkeys(events, 0)

    def observed(response, phase):
        try:
            for data in response:
                with lock:
                    transferred[phase] += len(data)
                yield data
        finally:
            if hasattr(response, "close"):
                response.close()

    def service(environ, respond):
        method, name = environ["REQUEST_METHOD"], environ["PATH_INFO"]
        try:
            phase = (root / "phase").read_text()
        except FileNotFoundError:
            phase = None
        if phase:
            with lock:
                if phase in changes and phase not in changed:
                    # A second client overwrites one byte without changing mtime,
                    # length or inode. WsgiDAV still advertises the previous ETag.
                    before = item.stat()
                    with item.open("r+b") as stream:
                        stream.write(changes[phase])
                    os.utime(item, ns=(before.st_atime_ns, before.st_mtime_ns))
                    changed.add(phase)
                events[phase].append((method, name))
            if method == "GET":
                time.sleep(0.08)
                return observed(app(environ, respond), phase)
        if method != "PROPFIND":
            return app(environ, respond)

        # Present quoted validators as a strong-ETag DAV server would.
        response = []

        def collect(status, headers, exc_info=None):
            response[:] = [status, headers]

        result = app(environ, collect)
        try:
            body = b"".join(result)
        finally:
            if hasattr(result, "close"):
                result.close()
        body = re.sub(rb'(<[\w:]*getetag>)([^<"]+)(</[\w:]*getetag>)', rb'\1"\2"\3', body)
        status, headers = response
        headers = [(k, v) for k, v in headers if k.lower() != "content-length"]
        respond(status, headers + [("Content-Length", str(len(body)))])
        return [body]

    with running(service) as port:
        env = dict(os.environ, MOUNTLY_DAV_WRITE_LAB=str(port), MOUNTLY_DAV_WRITE_ROOT=str(root))
        result = subprocess.run(["swift", "test", "--filter", "davWriteProofAndTraffic"],
                                timeout=300, env=env)
    for phase, actions in events.items():
        reads = [name for method, name in actions if method == "GET"]
        print("DAV requests", phase, "total", len(actions), "GET", len(reads),
              "data", transferred[phase], "moves", sum(m == "MOVE" for m, _ in actions),
              "reads", [n.split("-")[0] for n in reads], flush=True)
    result.check_returncode()
    assert changed == set(changes) and item.read_bytes() == b"X" + b"C" * (size - 1)
    for phase in ["replace", "again"]:
        reads = [name for method, name in events[phase] if method == "GET"]
        # One extra stage verification after checking the backup. Servers
        # may recycle the same validator for two distinct 4 MiB objects.
        assert len(reads) == 5 and reads.count("/Proof.bin") == 2
        assert transferred[phase] == size * 5
        assert reads[0].startswith("/Mountly-upload-") and reads[2].startswith("/Mountly-backup-")
        assert reads[3] == reads[0] and reads[-1] == "/Proof.bin"
    for phase in changes:
        assert not any(m == "MOVE" for m, _ in events[phase])
    backups = sorted(p.read_bytes() for p in remote.glob("Mountly-backup-*"))
    assert backups == [b"A" * size, b"B" * size]
    assert not any(m == "PUT" for m, _ in events["stale"])
    print("PASS original and second revision retained, silent change blocked before MOVE")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="mountly-dav-write-") as base:
        exercise(Path(base))
