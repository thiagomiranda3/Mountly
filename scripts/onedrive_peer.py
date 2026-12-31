"""Synthetic second writer in Alpine. Talks only to the same disposable fixture."""
from hashlib import sha256
from http.client import HTTPConnection
import json
import sys

port, mode = sys.argv[1:]
assert mode in ("race", "identical", "replaced")
body = (b"M" if mode == "identical" else b"P") * ((5 << 20) + 113)
guard = {"If-Match": '"rev1"'} if mode == "replaced" else {"If-None-Match": "*"}
conn = HTTPConnection("host.docker.internal", int(port), timeout=10)
try:
    conn.request("PUT", "/peer/" + mode, body=body, headers=guard)
    response = conn.getresponse()
    digest = sha256(body).hexdigest()
    assert response.status == 201 and json.loads(response.read()) == {"sha256": digest}
    print(digest)
finally:
    conn.close()
