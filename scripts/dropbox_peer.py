"""Independent writer for the disposable Dropbox service in dropbox_copy_lab."""

from hashlib import sha256
from http.client import HTTPConnection
import json
import sys


def main(port, scenario):
    if scenario == "identical":
        data = bytes(range(256)) * (5 * 4096) + bytes(range(17))
    else:
        data = b"another writer"
    block = 4 << 20
    digest = sha256(b"".join(sha256(data[i:i + block]).digest()
                             for i in range(0, len(data), block))).hexdigest()
    mode = "add" if scenario != "replaced" else {"update": "a1c10ce0dd78"}
    args = dict(path=f"/Relatório {scenario} 😀.bin", mode=mode, autorename=False,
                strict_conflict=True, content_hash=digest)
    headers = {"Authorization": "Bearer synthetic-linux", "Dropbox-API-Arg": json.dumps(args),
               "Content-Type": "application/octet-stream"}
    client = HTTPConnection("host.docker.internal", int(port), timeout=8)
    try:
        client.request("POST", "/2/files/upload", body=data, headers=headers)
        reply = client.getresponse()
        assert reply.status == 200 and json.loads(reply.read())["content_hash"] == digest
    finally:
        client.close()
    print(digest)


if __name__ == "__main__":
    main(*sys.argv[1:])
