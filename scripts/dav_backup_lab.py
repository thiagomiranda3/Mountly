"""Check the post-MOVE WebDAV lookup and rollback with real loopback writes."""

import os
from pathlib import Path
import subprocess
import tempfile
from xml.etree import ElementTree

from wsgidav.wsgidav_app import WsgiDAVApp

from dav_write_lab import running
from fixture_protocols import quoted_validators

NAME = "Café & 50%.bin"
FOLDER = "Dados + 100%"
ORIGINAL, MINE, PEER = b"original", b"my-edit!", b"external"
NORMAL = ("normal", "405", "501")
FAULTS = ("403", "404", "412", "500", "cut", "partial", "other", "duplicate", "oversize")
RACES = ("backup", "stage", "collision", "late-backup")


def rewrite(path):
    before = path.stat()
    with path.open("r+b") as stream:
        stream.write(PEER)
    os.utime(path, ns=(before.st_atime_ns, before.st_mtime_ns))


def exercise(root):
    server = root / "remote"
    cases = NORMAL + FAULTS + RACES
    actions = {case: [] for case in cases}
    delivered = {}
    late = set()
    errors = []
    for case in cases:
        folder = server / case / FOLDER
        folder.mkdir(parents=True)
        (folder / NAME).write_bytes(ORIGINAL)
    app = WsgiDAVApp(
        {
            "provider_mapping": {"/": str(server)},
            "simple_dc": {"user_mapping": {"*": True}},
            "http_authenticator": {"domain_controller": None},
            "verbose": 0,
        }
    )

    def service(environ, respond):
        method, path = environ["REQUEST_METHOD"], environ["PATH_INFO"]
        case, name = path.split("/")[1], path.rsplit("/", 1)[-1]
        folder = server / case / FOLDER
        events = actions[case]
        depth = environ.get("HTTP_DEPTH")
        events.append((method, name, depth))
        if method != "PROPFIND":
            return app(environ, respond)
        if depth == "0" and name in (NAME, NAME.encode("utf-8").decode("latin-1")):
            # The original's lock probe precedes staging. Only the later
            # post-MOVE probe is eligible for these backup faults.
            assert environ.get("HTTP_IF_MATCH")
            return quoted_validators(app, environ, respond)
        if depth == "1":
            # After both digest checks the full listing is still required.
            if case in ("collision", "late-backup") and any(
                d == "0" and n.startswith("Mountly-backup-") for _, n, d in events
            ):
                if case not in late:
                    late.add(case)
                    if case == "collision":
                        with (folder / NAME).open("xb") as f:
                            f.write(PEER)
                    else:
                        next(folder.glob("Mountly-backup-*")).write_bytes(PEER + b"!")
            return quoted_validators(app, environ, respond)

        assert depth == "0" and name.startswith("Mountly-backup-")
        assert "HTTP_IF_MATCH" not in environ  # MOVE can replace the old validator
        source = []
        payload = quoted_validators(app, environ, lambda code, *_: source.append(code))[0]
        assert len(source) == 1 and source[0].startswith("207 "), source
        assert name.encode() in payload
        status, headers = "207 Multi-Status", [("Content-Type", "application/xml")]
        if case.isdecimal():
            status, payload = case + " Rejected", b""
        elif case == "cut":
            payload = payload[:-64]
        elif case == "partial":
            headers.append(("Content-Range", f"bytes 0-{len(payload)-1}/*"))
        elif case == "other":
            payload = payload.replace(name.encode(), b"unrelated-file")
        elif case == "duplicate":
            document = ElementTree.fromstring(payload)
            (entry,) = document.findall("{DAV:}response")
            document.append(entry)
            payload = ElementTree.tostring(document, encoding="utf-8")
            assert len(ElementTree.fromstring(payload).findall("{DAV:}response")) == 2
        elif case == "oversize":
            payload += b" " * (64 << 10)
        elif case == "backup":
            rewrite(folder / name)
        elif case == "stage":
            rewrite(next(folder.glob("Mountly-upload-*")))
        respond(status, headers + [("Content-Length", str(len(payload)))])
        assert case not in delivered
        delivered[case] = status.split()[0]
        return [payload]

    # Cheroot converts application errors into 500. Never count a bug in
    # this fixture as a successful refusal by the client.
    def guarded(environ, respond):
        try:
            return service(environ, respond)
        except Exception as error:
            errors.append(error)
            raise

    with running(guarded) as port:
        env = dict(
            os.environ,
            MOUNTLY_DAV_BACKUP_LAB=str(port),
            MOUNTLY_DAV_BACKUP_ROOT=str(root / "journals"),
            MOUNTLY_DAV_BACKUP_CASES=",".join(cases),
        )
        result = subprocess.run(
            ["swift", "test", "--filter", "davMovedBackupLookup"], timeout=180, env=env
        )

    assert not errors, errors
    assert delivered == {case: case if case.isdecimal() else "207" for case in cases}, delivered
    assert late == {"late-backup", "collision"}
    for case, events in actions.items():
        folder = server / case / FOLDER
        probes = [n for m, n, d in events if m == "PROPFIND" and d == "0"]
        assert len(probes) == 2 and probes[1].startswith("Mountly-backup-"), (case, events)
        assert probes[0] in (NAME, NAME.encode("utf-8").decode("latin-1"))
        assert sum(m == "PUT" for m, _, _ in events) == 1
        published = [
            i
            for i, (m, n, _) in enumerate(events)
            if m == "MOVE" and n.startswith("Mountly-upload-")
        ]
        assert bool(published) == (case in NORMAL), (case, events)
        backup = folder / probes[1]
        final = folder / NAME
        if case in NORMAL:
            assert len(published) == 1 and events[published[0] - 1] == ("PROPFIND", "", "1")
            assert final.read_bytes() == MINE and backup.read_bytes() == ORIGINAL
        elif case == "collision":
            assert final.read_bytes() == PEER and backup.read_bytes() == ORIGINAL
        elif case in ("backup", "late-backup"):
            assert not final.exists() and backup.read_bytes() == PEER + (
                b"!" if case == "late-backup" else b""
            )
        else:
            assert final.read_bytes() == ORIGINAL and not backup.exists(), case
        if case not in NORMAL:
            (stage,) = folder.glob("Mountly-upload-*")
            assert stage.read_bytes() == (PEER if case == "stage" else MINE)
    result.check_returncode()
    print(
        "PASS WebDAV exact backup, 405/501 fallback, malformed replies and concurrent changes",
        len(cases),
    )


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="mountly-backup-") as base:
        exercise(Path(base))
