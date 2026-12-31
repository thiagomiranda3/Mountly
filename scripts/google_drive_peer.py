"""A second client for the loopback Drive fixture, running in Alpine."""
from hashlib import sha256
from http.client import HTTPConnection
import json
import sys
from urllib.parse import quote, urlsplit

port, mode = sys.argv[1:]
assert mode in ("race", "identical", "replaced")
name = "Relatório 2026.bin"
body = (b"M" if mode == "identical" else b"P") * ((5 << 20) + 113)
api = "/drive/v3/files"
fields = ("id,name,mimeType,ownedByMe,owners(permissionId),trashed,driveId,"
          "parents,size,version,headRevisionId,sha256Checksum")
mime = "application/octet-stream"
client = "alpine-" + mode


def request(method, path, data=None, headers=None, session=False):
    conn = HTTPConnection("host.docker.internal", int(port), timeout=10)
    options = dict(headers or {})
    if not session:
        options.update({"Authorization": "Bearer google-test." + client,
                        "Cache-Control": "no-cache"})
    try:
        conn.request(method, path, data, options)
        reply = conn.getresponse()
        result = reply.read()
        assert reply.status == 200, (method, reply.status)
        return result, reply.getheader("Location")
    finally:
        conn.close()


if mode == "replaced":
    # This writer has an existing file open from a previous revision.
    file_id = "Drive_id_replaced"
    received, _ = request("PATCH", "/upload" + api + "/" + file_id + "?uploadType=media",
                          body, {"Content-Type": mime, "If-Match": '"rev1"'})
    assert json.loads(received)["id"] == file_id
else:
    allocated, _ = request("GET", api + "/generateIds?count=1&space=drive&type=files")
    file_id, = json.loads(allocated)["ids"]
    metadata = {"id": file_id, "name": name, "mimeType": mime}
    _, location = request("POST", "/upload" + api + "?uploadType=resumable&fields=" + quote(fields),
                          json.dumps(metadata).encode(),
                          {"Content-Type": "application/json", "X-Upload-Content-Type": mime,
                           "X-Upload-Content-Length": str(len(body))})
    # Only the local simulator can receive the request.
    target = urlsplit(location)
    assert target.netloc == "www.googleapis.com" and target.path == "/upload" + api
    received, _ = request("PUT", target.path + "?" + target.query, body,
                          {"Content-Type": mime, "Content-Range": f"bytes 0-{len(body)-1}/{len(body)}"},
                          session=True)
    assert json.loads(received)["id"] == file_id

remote, _ = request("GET", api + "/" + file_id + "?fields=" + quote(fields))
info = json.loads(remote)
assert info["id"] == file_id and info["name"] == name
remote, _ = request("GET", api + "/" + file_id + "?alt=media")
assert remote == body and info["sha256Checksum"] == sha256(body).hexdigest()
print(sha256(remote).hexdigest())
