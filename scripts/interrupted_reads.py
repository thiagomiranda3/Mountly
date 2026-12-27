"""Ephemeral loopback WebDAV fixture for interrupted and changed objects."""

from http.server import BaseHTTPRequestHandler
import re
import time

PAYLOAD = bytes(range(256)) * (16 * 1024)
SPLIT = 512 * 1024 + 73
FILES = (
    "resume",
    "bad-first-tag",
    "bad-first-range",
    "changed",
    "wrong-range",
    "missing-tag",
    "weak",
    "drop-twice",
    "pause",
)


class InterruptedReads(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_PROPFIND(self):
        parts = []
        for name in FILES:
            tag = 'W/"v1"' if name == "weak" else '"v1"'
            parts.append(f"""<D:response><D:href>/{name}</D:href><D:propstat><D:prop>
              <D:resourcetype/><D:getcontentlength>{len(PAYLOAD)}</D:getcontentlength>
              <D:getetag>{tag}</D:getetag></D:prop>
              <D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>""")
        body = (
            '<D:multistatus xmlns:D="DAV:">' + "".join(parts) + "</D:multistatus>"
        ).encode()
        self.send_response(207)
        self.send_header("Content-Type", "application/xml")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        name = self.path.lstrip("/")
        match = re.fullmatch(r"bytes=(\d+)-(\d+)", self.headers.get("Range", ""))
        if name not in FILES or not match:
            self.send_error(400)
            return
        first, last = map(int, match.groups())
        if first and (
            self.headers.get("If-Match") != '"v1"'
            or (name != "pause" and first != SPLIT)
        ):
            self.send_error(412)
            return
        self.send_response(206)
        if not first or name != "missing-tag":
            self.send_header(
                "ETag",
                (
                    '"v2"'
                    if (first and name == "changed") or name == "bad-first-tag"
                    else '"v1"'
                ),
            )
        advertised = (
            first + 1
            if (first and name == "wrong-range") or name == "bad-first-range"
            else first
        )
        self.send_header("Content-Range", f"bytes {advertised}-{last}/{len(PAYLOAD)}")
        self.send_header("Content-Length", str(last - first + 1))
        self.send_header("Connection", "close")
        self.end_headers()
        self.close_connection = True
        truncated = (not first or name == "drop-twice") and name != "pause"
        try:
            if name == "pause":
                for position in range(first, last + 1, 128 * 1024):
                    self.wfile.write(
                        PAYLOAD[position : min(position + 128 * 1024, last + 1)]
                    )
                    time.sleep(0.024)
                return
            self.wfile.write(PAYLOAD[first : first + SPLIT if truncated else last + 1])
        except (BrokenPipeError, ConnectionResetError):
            pass
