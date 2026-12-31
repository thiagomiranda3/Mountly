"""Measure actual DAV reads during a mounted edit, including a reused validator."""
import argparse
import os
import subprocess
import tempfile
import threading
import time
from contextlib import contextmanager
from pathlib import Path
from cheroot.wsgi import Server
from wsgidav.wsgidav_app import WsgiDAVApp

from fixture_protocols import quoted_validators


@contextmanager
def running(app, *, keep_alive=True):
    server = Server(("127.0.0.1", 0), app)
    if not keep_alive:
        server.keep_alive_conn_limit = 0
    server.prepare()
    worker = threading.Thread(target=server.serve, daemon=True)
    worker.start()
    try:
        yield server.bind_addr[1]
    finally:
        server.stop()
        worker.join(5)


def exercise(root, large=False, neighbors=0):
    remote = root / "server"
    remote.mkdir()
    siblings = [remote / f"neighbor-{i:04d}.txt" for i in range(neighbors)]
    for path in siblings:
        path.touch(exist_ok=False)
    item = remote / "Proof.bin"
    size = (12 << 20) + 131 if large else (4 << 20) - 127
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
    metadata = {phase: [] for phase in events}
    points = {phase: [] for phase in events}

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

        payload = quoted_validators(app, environ, respond)
        if phase:
            with lock:
                if environ.get("HTTP_DEPTH") == "0":
                    points[phase].append((name, b"lockdiscovery" in b"".join(payload)))
                metadata[phase].append((environ.get("HTTP_DEPTH"),
                                        int(environ.get("CONTENT_LENGTH") or 0),
                                        sum(map(len, payload))))
        return payload

    with running(service) as port:
        env = dict(os.environ, MOUNTLY_DAV_WRITE_LAB=str(port), MOUNTLY_DAV_WRITE_ROOT=str(root),
                   MOUNTLY_DAV_WRITE_SIZE=str(size))
        result = subprocess.run(["swift", "test", "--filter", "davWriteProofAndTraffic"],
                                timeout=300, env=env)
    for phase, actions in events.items():
        reads = [name for method, name in actions if method == "GET"]
        print("DAV requests", phase, "total", len(actions), "GET", len(reads),
              "data", transferred[phase], "moves", sum(m == "MOVE" for m, _ in actions),
              "reads", [n.split("-")[0] for n in reads], flush=True)
        queries = metadata[phase]
        print("DAV metadata", phase, "siblings", len(siblings),
              "lists", sum(depth == "1" for depth, _, _ in queries),
              "point", sum(depth == "0" for depth, _, _ in queries),
              "sent", sum(size for _, size, _ in queries),
              "received", sum(size for _, _, size in queries), flush=True)
    result.check_returncode()
    assert all(path.read_bytes() == b"" for path in siblings)
    assert changed == set(changes) and item.read_bytes() == b"X" + b"C" * (size - 1)
    for phase in ["replace", "again"]:
        # Inspect this publication, never the final (network) phase of
        # the diagnostic loop above, which contains no successful PUT.
        actions = events[phase]
        reads = [name for method, name in actions if method == "GET"]
        assert all(0 < sent <= 256 for _, sent, _ in metadata[phase])
        # One lock check for the exact original and one verification of the moved backup.
        assert len(points[phase]) == 2, points[phase]
        before, after = points[phase]
        assert before == ("/Proof.bin", True)
        assert after[0].startswith("/Mountly-backup-") and not after[1]
        puts = [i for i, (method, _) in enumerate(actions) if method == "PUT"]
        moves = [i for i, (method, _) in enumerate(actions) if method == "MOVE"]
        assert len(puts) == 1 and len(moves) == 2, (phase, actions)
        assert actions.index(("PROPFIND", "/Proof.bin")) < puts[0] < moves[0], (phase, actions)
        assert actions[moves[-1]-1] == ("PROPFIND", "/"), (phase, actions)
        # One extra stage verification after checking the backup. Servers
        # may recycle the same validator for two distinct objects.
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
    parser = argparse.ArgumentParser()
    parser.add_argument("--large", action="store_true", help="Verify more than three 4 MiB blocks")
    parser.add_argument("--neighbors", type=int, default=0,
                        help="Add unchanged empty siblings and audit their content")
    args = parser.parse_args()
    if not 0 <= args.neighbors <= 2000:
        parser.error("--neighbors must be between 0 and 2000")
    with tempfile.TemporaryDirectory(prefix="mountly-dav-write-") as base:
        exercise(Path(base), args.large, args.neighbors)
