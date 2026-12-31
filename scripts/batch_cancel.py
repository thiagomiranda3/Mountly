"""Cancel S3 and WebDAV batch reads with no bytes available from the server."""
from pathlib import Path
import os
import re
import subprocess
import tempfile
from threading import Thread
from urllib.parse import parse_qs, urlsplit

from interrupted_reads import InterruptedReads, ReadServer


class Silent(InterruptedReads):
    def serve(self):
        url = urlsplit(self.path)
        path = url.path.removeprefix("/mountly-test/").lstrip("/")
        if url.query:
            path = parse_qs(url.query)["prefix"][0]
        name, _, leaf = path.partition("/")
        if not re.fullmatch(r"names-(dav|s3)-(shared|extra)-(list|body|empty)", name):
            self.send_error(404)
            return
        if leaf == "next" and self.command == "GET" and self.headers.get("If-Match") == '"v1"':
            self.send_response(200)
            self.send_header("ETag", '"v1"')
            self.send_header("Content-Length", "4")
            self.end_headers()
            self.wfile.write(b"next")
            return
        if ((not leaf and name.endswith("-list"))
                or (leaf == "file" and self.headers.get("If-Match") == '"v1"')):
            self.hold_response(name)
            self.close_connection = True
            return
        self.send_error(403)

    do_GET = do_PROPFIND = serve


def main():
    with tempfile.TemporaryDirectory(prefix="mountly-names-") as temp:
        with ReadServer(("127.0.0.1", 0), Silent) as server:
            server.read_barrier = Path(temp)
            worker = Thread(target=server.serve_forever, daemon=True)
            worker.start()
            try:
                env = dict(os.environ, MOUNTLY_NAME_BARRIER=temp,
                           MOUNTLY_NAME_BARRIER_PORT=str(server.server_port))
                subprocess.run(["swift", "test", "--skip-build", "--filter", "cancelSilentBatchReads"],
                               env=env, timeout=90, check=True)
            finally:
                server.shutdown()
                worker.join(5)
            if len(list(Path(temp).glob("*.started"))) != 12:
                raise RuntimeError("Incomplete stalled-read matrix")
    print("PASS stopped 12 silent S3 and WebDAV reads, next request completed before release")


if __name__ == "__main__":
    main()
