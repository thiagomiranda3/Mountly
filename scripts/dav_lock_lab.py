"""Exercise DAV lock discovery against a disposable WsgiDAV and a second client."""

import io
import os
import subprocess
import tempfile
from http.client import HTTPConnection
from pathlib import Path
from xml.etree import ElementTree as XML

from dav_write_lab import running, WsgiDAVApp
from fixture_protocols import quoted_validators

DAV = "{DAV:}"


def lock_from_peer(port, path):
    client = HTTPConnection("127.0.0.1", port, timeout=10)
    try:
        body = (
            b'<lockinfo xmlns="DAV:"><lockscope><exclusive/></lockscope>'
            b"<locktype><write/></locktype><owner>private-owner</owner></lockinfo>"
        )
        client.request(
            "LOCK", path, body, headers={"Depth": "0", "Content-Type": "application/xml"}
        )
        answer = client.getresponse()
        answer.read()
        assert answer.status == 200
    finally:
        client.close()


def exercise(base):
    root = base / "server"
    root.mkdir()
    names = ("blocked", "late", "incomplete", "unsupported", "denied", "method", "malformed")
    for name in names:
        (root / (name + ".txt")).write_bytes(b"original")
    app = WsgiDAVApp(
        {
            "provider_mapping": {"/": str(root)},
            "simple_dc": {"user_mapping": {"*": True}},
            "http_authenticator": {"domain_controller": None},
            "verbose": 0,
        }
    )
    attempts = []
    discovered = []
    late = []

    def service(env, respond):
        method, path = env["REQUEST_METHOD"], env["PATH_INFO"]
        assert method not in ("LOCK", "UNLOCK"), "The application must never take or release a lock"
        assert "HTTP_LOCK_TOKEN" not in env and "HTTP_IF" not in env
        if method not in ("PROPFIND", "GET", "HEAD"):
            attempts.append((method, path))
        if method == "MOVE" and path == "/late.txt":
            # This lock appears AFTER the original preflight and stage verification.
            lock_from_peer(peer, path)

            def observe(status, headers, exc_info=None):
                late.append((path, status.split()[0]))
                return respond(status, headers, exc_info)

            return app(env, observe)
        if method != "PROPFIND":
            return app(env, respond)
        size = int(env["CONTENT_LENGTH"])
        assert 0 < size <= 256
        body = env["wsgi.input"].read(size)
        env["wsgi.input"] = io.BytesIO(body)
        prop = XML.fromstring(body).find(DAV + "prop")
        if prop.find(DAV + "lockdiscovery") is None:
            return quoted_validators(app, env, respond)
        assert env["HTTP_DEPTH"] == "0" and env["HTTP_IF_MATCH"].startswith('"')
        discovered.append(path)
        if path == "/method.txt":
            respond("405 Method Not Allowed", [("Content-Length", "0")])
            return [b""]
        if path not in ("/unsupported.txt", "/incomplete.txt", "/denied.txt", "/malformed.txt"):
            return quoted_validators(app, env, respond)

        def accept(status, headers):
            assert status.startswith("207 ")

        payload = b"".join(quoted_validators(app, env, accept))
        xml = XML.fromstring(payload)
        record = xml.find(DAV + "response")
        props = record.find(DAV + "propstat").find(DAV + "prop")
        props.remove(props.find(DAV + "lockdiscovery"))
        if path == "/malformed.txt":
            record.find(DAV + "href").text = "/unrelated.txt"
        elif path != "/incomplete.txt":
            group = XML.SubElement(record, DAV + "propstat")
            XML.SubElement(XML.SubElement(group, DAV + "prop"), DAV + "lockdiscovery")
            code = "404 Not Found" if path == "/unsupported.txt" else "403 Forbidden"
            XML.SubElement(group, DAV + "status").text = "HTTP/1.1 " + code
        payload = XML.tostring(xml, encoding="utf-8")
        respond(
            "207 Multi-Status",
            [("Content-Type", "application/xml"), ("Content-Length", str(len(payload)))],
        )
        return [payload]

    with running(app) as peer, running(service) as port:
        lock_from_peer(peer, "/blocked.txt")
        env = dict(os.environ, MOUNTLY_DAV_LOCK_SERVER=str(port), MOUNTLY_DAV_LOCK_ROOT=str(base))
        subprocess.run(
            ["swift", "test", "--filter", "davLockLaboratory"], env=env, timeout=300, check=True
        )

    for name in names:
        content = b"explicitly unsupported" if name == "unsupported" else b"original"
        assert (root / (name + ".txt")).read_bytes() == content, name
    assert late == [("/late.txt", "423")], late
    assert len([a for a in attempts if a[0] == "PUT"]) == 2, attempts
    assert not any(p in ("/blocked.txt", "/incomplete.txt") for _, p in attempts)
    assert all(method in ("PUT", "MOVE") for method, _ in attempts)
    assert discovered.count("/late.txt") == 2
    assert discovered.count("/blocked.txt") == 5, discovered
    print(
        "PASS independent server locks before and during publication, no lock commands from Mountly",
        flush=True,
    )


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="mountly-dav-lock-") as directory:
        exercise(Path(directory))
