"""Move the original folder while the other client publishes its copy."""

from hashlib import sha256
from http.client import HTTPConnection
import json
import sys


def main(port, mode):
    def post(route, request, payload=None):
        headers = {"Authorization": "Bearer synthetic-linux"}
        if payload is None:
            headers["Content-Type"] = "application/json"
            payload = json.dumps(request).encode()
        else:
            headers["Content-Type"] = "application/octet-stream"
            headers["Dropbox-API-Arg"] = json.dumps(request)
        conn.request("POST", "/2/files/" + route, body=payload, headers=headers)
        response = conn.getresponse()
        assert response.status == 200
        return json.loads(response.read())

    request = dict(from_path="id:Folder-" + mode, to_path="/Moved-" + mode, autorename=False)
    conn = HTTPConnection("host.docker.internal", int(port), timeout=8)
    try:
        assert post("move_v2", request)["metadata"]["id"] == request["from_path"]
        path = f"/Espaço {mode}/Férias"
        replacement = post("create_folder_v2", dict(path=path, autorename=False))["metadata"]
        assert replacement["id"] != request["from_path"]
        other = b"other client"
        digest = sha256(sha256(other).digest()).hexdigest()
        commit = dict(path=path + f"/Relatório {mode} 😀.bin", strict_conflict=True, mode="add",
                      autorename=False, content_hash=digest)
        assert post("upload", commit, other)["content_hash"] == digest
    finally:
        conn.close()


if __name__ == "__main__":
    main(*sys.argv[1:])
