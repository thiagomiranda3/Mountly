"""Exercise reviewed WebDAV renames and the shared MOVE / COPY interface."""

import argparse
from collections import Counter
from http.client import HTTPConnection
from http.server import BaseHTTPRequestHandler
from loopback_server import ThreadingHTTPServer
import os
from pathlib import Path
import subprocess
import tempfile
from threading import Event, Thread
from urllib.parse import unquote, urlsplit
from uuid import uuid4

from batch_foreground import foreground_read
from dav_lock_lab import lock_from_peer
from dav_write_lab import running, WsgiDAVApp
from fixture_protocols import quoted_validators

SCENARIOS = (
    "good",
    "lost",
    "resume",
    "conflict",
    "same",
    "locked",
    "race",
    "swap",
    "corrupt",
    "session",
    "cancel",
    "double",
    "stale",
    "parent",
    "incomplete",
    "falseempty",
    "crash",
    "busy",
    "limited",
    "interrupted",
    "interfered",
)
NORMAL = ("A.bin", "B.txt", "C.dat")
ORIGINAL = b"unsafe to lose\n"
LARGE = bytes(range(256)) * (5 * 4096) + b"end"
RENAMED = "new-"


def follow(directory, command, env, peers):
    def phase(name):
        return dict(env, MOUNTLY_DAV_RENAME_FOLLOW=name)

    if not peers:
        subprocess.run(command, env=phase("one"), check=True, timeout=120)
    else:
        # Separate build directories avoid SwiftPM serializing the clients.
        from contextlib import ExitStack
        from two_macs import wait_for

        second = ["swift", "test", "--skip-build", "--scratch-path", ".build/peer-B",
                  "--filter", "davRenameLaboratory"]
        with ExitStack() as stack:
            workers = []
            try:
                for name, args in (("A", command), ("B", second)):
                    workers.append(stack.enter_context(subprocess.Popen(args, env=phase(name))))
                for name in ("A", "B"):
                    wait_for(directory / ("ready-" + name), 25)
                (directory / "start-both").touch(exist_ok=False)
                for proc in workers:
                    if proc.wait(timeout=120) != 0:
                        raise RuntimeError("Rename continuation worker failed")
            finally:
                for proc in workers:
                    if proc.poll() is None:
                        proc.terminate()
    assert len(list(directory.glob("winner-*"))) == 1
    subprocess.run(command, env=phase("check"), check=True, timeout=120)


def exercise(directory, skip_build, thread, peers=False):
    if peers:
        subprocess.run(["swift", "build", "--build-tests", "--scratch-path", ".build/peer-B"],
                       check=True, timeout=480)
    root = directory / "server"
    root.mkdir()
    for mode in SCENARIOS:
        folder = root / mode
        folder.mkdir()
        for name in NORMAL:
            data = ORIGINAL
            if mode == "good" or (mode in ("interrupted", "interfered") and name == "A.bin"):
                data = {"A.bin": LARGE, "B.txt": b"ordinary", "C.dat": b""}[name]
            (folder / name).write_bytes(data)
    app = WsgiDAVApp(
        {
            "provider_mapping": {"/": str(root)},
            "simple_dc": {"user_mapping": {"*": True}},
            "http_authenticator": {"domain_controller": None},
            "verbose": 0,
        }
    )
    moves, errors = [], []
    confirmations = Counter()
    browsing = {"GET": Event(), "MOVE": Event()}
    blocked = []
    for stage in browsing:
        sibling = root / ("browse-" + stage)
        sibling.mkdir()
        (sibling / "independent.txt").write_bytes(ORIGINAL)

    def service(env, respond):
        if env["REQUEST_METHOD"] == "PROPFIND":
            return quoted_validators(app, env, respond)
        return app(env, respond)

    class Client(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *args):
            pass

        def handle_one_request(self):
            try:
                super().handle_one_request()
            except ConnectionResetError:
                self.close_connection = True

        def forward(self):
            session = HTTPConnection("127.0.0.1", upstream, timeout=15)
            try:
                method = self.command
                path = unquote(urlsplit(self.path).path)
                mode = path.split("/")[1]
                key = path.rsplit("/", 1)[-1]
                data = self.rfile.read(int(self.headers.get("Content-Length", 0)))
                headers = {
                    name: value
                    for name, value in self.headers.items()
                    if name.lower() not in {"connection", "proxy-connection"}
                }
                if method == "MOVE":
                    moves.append((mode, key))
                    assert self.headers.get("Overwrite") == "F"
                    assert self.headers["If-Match"].startswith('"')
                    assert key in NORMAL
                    target = urlsplit(self.headers["Destination"])
                    assert target.hostname == "127.0.0.1" and target.port == self.server.server_port
                    assert unquote(target.path) == f"/{mode}/{RENAMED}{key}"
                    if mode == "race":
                        (root / mode / (RENAMED + key)).write_bytes(b"from second client")
                    if mode == "swap":
                        (root / mode / key).write_bytes(b"external new revision")
                if method == "GET":
                    assert self.headers.get("If-Match", "").startswith('"')
                    confirmations[mode, key] += 1
                if method == "PROPFIND" and mode.startswith("browse-"):
                    browsing[mode[7:]].set()
                if (
                    mode == "busy"
                    and key == "A.bin"
                    and (method == "MOVE" or (method == "GET" and confirmations[mode, key] == 2))
                ):
                    (directory / method).touch(exist_ok=False)
                    if not browsing[method].wait(timeout=2):
                        blocked.append(method)
                session.request(method, self.path, body=data, headers=headers)
                answer = session.getresponse()
                body = answer.read()
                if method == "MOVE" and mode not in ("race", "swap"):
                    assert answer.status == 201, (mode, key, answer.status)
                    if mode in ("lost", "resume") and key == "B.txt":
                        # The server has committed MOVE. Close the actual
                        # client socket without even sending a status line.
                        self.close_connection = True
                        return
                    if mode == "corrupt":
                        changed = root / mode / (RENAMED + key)
                        changed.write_bytes(b"X" * len(ORIGINAL))
                if mode == "falseempty" and method == "PROPFIND":
                    import re

                    body = re.sub(rb"(<[\w:]*getcontentlength>)[0-9]+", rb"\g<1>0", body)
                if mode == "incomplete" and method == "PROPFIND" and key == "A.bin":
                    body = body[: len(body) // 2]
                self.send_response(answer.status)
                for name, value in answer.getheaders():
                    if name.lower() not in {
                        "connection",
                        "date",
                        "server",
                        "content-length",
                        "transfer-encoding",
                    }:
                        self.send_header(name, value)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                if (
                    mode in ("interrupted", "interfered")
                    and method == "GET"
                    and key == "A.bin"
                    and confirmations[mode, key] == 2
                ):
                    if mode == "interfered":
                        # Preserve an unrelated edit to the draft, even if
                        # the network failed before the first MOVE.
                        drafts = [
                            p
                            for p in (directory / "history").glob("*/*/0/upload.data")
                            if p.stat().st_size == 0
                        ]
                        assert len(drafts) == 1
                        with drafts[0].open("r+b") as handle:
                            handle.seek(len(body) // 2)
                            handle.write(b"external edit")
                    self.wfile.write(body[: len(body) // 2])
                    self.close_connection = True
                    return
                self.wfile.write(body)
            except (BrokenPipeError, ConnectionResetError):
                self.close_connection = True
            except Exception as exc:
                self.close_connection = True
                errors.append((self.command, self.path, repr(exc)))
            finally:
                session.close()

        do_PROPFIND = do_GET = do_MOVE = forward

    with running(service) as upstream, ThreadingHTTPServer(("127.0.0.1", 0), Client) as proxy:
        lock_from_peer(upstream, "/locked/A.bin")
        worker = Thread(target=proxy.serve_forever, daemon=True)
        worker.start()
        try:
            env = dict(
                os.environ,
                MOUNTLY_DAV_RENAME_PORT=str(proxy.server_port),
                MOUNTLY_DAV_RENAME_ROOT=str(directory),
                MOUNTLY_DAV_RENAME_ID=str(uuid4()),
            )
            for name in ("MOUNTLY_DAV_RENAME_REOPEN", "MOUNTLY_DAV_RENAME_FOLLOW",
                         "MOUNTLY_DAV_RENAME_STOP"):
                env.pop(name, None)
            command = ["swift", "test", "--filter", "davRenameLaboratory"]
            if thread:
                command.extend(["--sanitize", "thread", "--scratch-path", ".build/tsan-rc"])
            replay = command + ["--skip-build"]
            if skip_build:
                command = replay
            subprocess.run(command, env=env, check=True, timeout=480)
            stopped = subprocess.run(
                replay,
                env=dict(env, MOUNTLY_DAV_RENAME_STOP="after-move"),
                capture_output=True,
                timeout=120,
            )
            assert stopped.returncode != 0 and moves[-1] == ("crash", "A.bin"), stopped.returncode
            # A new process may inspect a journal, never replay one.
            before = list(moves)
            env["MOUNTLY_DAV_RENAME_REOPEN"] = "1"
            subprocess.run(
                replay,
                env=env,
                check=True,
                timeout=150,
            )
            assert before == moves
            follow(directory, replay, env, peers)
            assert moves == before + [("resume", "C.dat")], moves
        finally:
            proxy.shutdown()
            worker.join(5)
            if errors:
                print("Fixture errors", errors)
            print("Observed MOVEs", moves)
    assert not errors
    assert Counter(moves) == Counter(
        [(mode, name) for mode in ("good", "double", "busy", "limited", "resume") for name in NORMAL]
        + [("lost", "A.bin"), ("lost", "B.txt")]
        + [(mode, "A.bin") for mode in ("race", "swap", "corrupt", "cancel", "crash")]
    )
    assert not blocked, ("Browsing blocked behind a batch request", blocked)
    assert all(ev.is_set() for ev in browsing.values())
    assert confirmations["falseempty", "A.bin"] == 1
    assert (root / "good" / "new-A.bin").read_bytes() == LARGE
    assert (root / "good" / "new-B.txt").read_bytes() == b"ordinary"
    assert (root / "good" / "new-C.dat").read_bytes() == b""
    assert confirmations["interfered", "A.bin"] == 2
    assert (root / "interfered" / "A.bin").read_bytes() == LARGE
    assert confirmations["interrupted", "A.bin"] == 2
    assert (root / "interrupted" / "A.bin").read_bytes() == LARGE
    assert (root / "crash" / "new-A.bin").read_bytes() == ORIGINAL
    assert (root / "crash" / "B.txt").read_bytes() == ORIGINAL
    assert (root / "lost" / "new-B.txt").read_bytes() == ORIGINAL
    assert (root / "lost" / "C.dat").read_bytes() == ORIGINAL
    assert (root / "race" / "new-A.bin").read_bytes() == b"from second client"
    assert (root / "race" / "A.bin").read_bytes() == ORIGINAL
    assert (root / "swap" / "A.bin").read_bytes() == b"external new revision"
    assert (root / "corrupt" / "new-A.bin").read_bytes() != ORIGINAL
    for mode in ("good", "double"):
        for key in NORMAL:
            assert not (root / mode / key).exists()
            assert confirmations[mode, RENAMED + key] >= 1, (mode, key, "destination not read")
            assert confirmations[mode, key] >= 2, (mode, key, "original not read twice")
    for mode in ("locked", "session", "incomplete", "conflict", "stale", "cancel"):
        for key in NORMAL[1:]:
            expected = b"modified by another Mac" if (mode, key) == ("stale", "C.dat") else ORIGINAL
            assert (root / mode / key).read_bytes() == expected, (mode, key)
    assert (directory / "recovered.bin").read_bytes() == ORIGINAL
    assert (directory / "after-resume.bin").read_bytes() == ORIGINAL
    assert {p.name: p.read_bytes() for p in (root / "resume").iterdir()} == {
        RENAMED + name: ORIGINAL for name in NORMAL
    }
    print(
        "PASS WebDAV exact targets, conditional moves, late races, lost response, verified recovery and no replay"
    )

    return env


def ui(base, language, duplicate=False):
    root = base / "server"
    folder = root / "Studio"
    folder.mkdir(parents=True)
    names = ["Artboard.png", "Cover.pdf", "Design.tar.gz"]
    names += [f"Photo-{i:02}.jpg" for i in range(67)]
    for i, name in enumerate(names):
        (folder / name).write_bytes(bytes([i]) * ((i + 1) * 32768))
    (folder / "Invoices").mkdir()
    app = WsgiDAVApp(
        {
            "provider_mapping": {"/": str(root)},
            "simple_dc": {"user_mapping": {"*": True}},
            "http_authenticator": {"domain_controller": None},
            "verbose": 0,
        }
    )
    writes = []
    write_method = "COPY" if duplicate else "MOVE"
    subfolder = duplicate and os.getenv("MOUNTLY_BATCH_FOLDER_UI") == "1"

    def service(env, respond):
        path = env["PATH_INFO"]
        method = env["REQUEST_METHOD"]
        if method == "PROPFIND":
            return quoted_validators(app, env, respond)
        if method == "GET" and path == "/Studio/Photo-00.jpg":
            barrier.observe_read()
        if method in ("PUT", "DELETE", "MKCOL", "MOVE", "COPY"):
            writes.append((method, path))
            if method != write_method:
                raise AssertionError(f"Unexpected mutation {method}")
            assert env["HTTP_OVERWRITE"] == "F" and "HTTP_IF_MATCH" in env
            if path == "/Studio/Artboard.png":
                def pause(status, headers, *args):
                    if status.startswith("2"):
                        barrier.hold()
                    return respond(status, headers, *args)
                return app(env, pause)
            if path == "/Studio/Cover.pdf":
                result = app(env, lambda *args: None)
                try:
                    b"".join(result)
                finally:
                    if hasattr(result, "close"):
                        result.close()
                respond("502 Bad Gateway", [("Content-Length", "0")])
                return [b""]
        return app(env, respond)

    with foreground_read() as barrier, running(service) as port:
        env = dict(os.environ, MOUNTLY_RENAME_UI_PORT=str(port),
                   MOUNTLY_BATCH_FOREGROUND=str(barrier.folder),
                   MOUNTLY_DAV_DUPLICATE_UI="1" if duplicate else "0")
        subprocess.run(["scripts/smoke.sh", language], env=env, timeout=360, check=True)
    changed = 3
    expected = [(write_method, "/Studio/" + name) for name in names[:changed]]
    assert writes == expected, writes
    originals = set(names if duplicate else names[changed:])
    additions = (["new-" + name for name in names[:changed]] if duplicate else
                 ["2026-Artboard-v2.png", "2026-Cover-v2.pdf", "2026-Design.tar-v2.gz"])
    output = folder / "Invoices" if subfolder else folder
    if subfolder:
        additions = names[:changed]
        assert {p.name for p in output.iterdir()} == set(additions)
    assert {p.name for p in folder.iterdir()} == originals | set(additions) | {"Invoices"}
    for i, name in enumerate(names):
        data = bytes([i]) * ((i + 1) * 32768)
        if name in originals:
            assert (folder / name).read_bytes() == data, name
        if i < changed:
            assert (output / additions[i]).read_bytes() == data, additions[i]
    print("PASS DAV AppKit", language, changed, "conditional", write_method,
          "requests including a lost reply and no automatic retry")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--skip-build", action="store_true")
    parser.add_argument("--thread", action="store_true")
    parser.add_argument("--peers", action="store_true",
                        help="Race two processes on the same reviewed remainder")
    parser.add_argument("--ui", choices=("pt-BR", "en"))
    parser.add_argument("--duplicate", action="store_true")
    args = parser.parse_args()
    if args.duplicate and not args.ui:
        parser.error("--duplicate requires --ui. Run dav_duplicate_lab.py for the protocol suite.")
    with tempfile.TemporaryDirectory(prefix="mountly-rename-") as base:
        if args.ui:
            ui(Path(base), args.ui, duplicate=args.duplicate)
        else:
            exercise(Path(base), args.skip_build, args.thread, args.peers)
