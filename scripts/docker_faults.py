"""Loopback-only fault injector between the Mac test process and its own HTTP container."""
from contextlib import contextmanager
from http.client import HTTPConnection
from http.server import BaseHTTPRequestHandler
from loopback_server import ThreadingHTTPServer
from threading import Thread
from urllib.parse import urlsplit


@contextmanager
def interruptions(remote, late=False, *, audit=None):
    if remote.kind not in ("S3", "WebDAV"):
        yield remote.port
        return

    events = []
    limit = getattr(audit, "request_limit", 1024 * 1024)
    if not 0 < limit <= 8 * 1024 * 1024:
        raise ValueError("Invalid test request limit")
    simulate = getattr(audit, "simulate", None)

    class Relay(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *args):
            pass

        def handle_one_request(self):
            try:
                super().handle_one_request()
            except (ConnectionResetError, BrokenPipeError):
                self.close_connection = True

        def forward(self):
            method = self.command
            size = int(self.headers.get("Content-Length", 0))
            if not 0 <= size <= limit or self.headers.get("Transfer-Encoding"):
                self.send_error(413)
                return
            self.close_connection = True
            target = urlsplit(self.headers.get("Destination", self.path)).path.rsplit("/", 1)[-1]
            if method in {"PUT", "COPY", "MOVE"} and target in {"generic-immutable", "generic-ignore-existing"}:
                remote.races[target] = remote.races.get(target, 0) + 1
                if remote.races[target] == 1:
                    remote.write(target, b"Linux peer")
            if late and method in {"PUT", "MOVE"} and target in {"late-create.bin", "late-update.bin"}:
                remote.races[target] = remote.races.get(target, 0) + 1
                if remote.races[target] == 1:
                    remote.write(target, b"L" * remote.size)
            prefix = self.rfile.read(min(size, 4096))
            drop = prefix.startswith(b"MOUNTLY-TEST-drop\n")
            short = prefix.startswith(b"MOUNTLY-TEST-short\n")
            body = prefix if drop else prefix + self.rfile.read(size - len(prefix))
            headers = {k: v for k, v in self.headers.items()
                       if k.lower() not in {"connection", "expect"}}
            if short:
                events.append("short")
                if remote.kind == "S3":
                    # A bad gateway returns success without persisting a
                    # single byte. The server must still hold the old file.
                    self.send_response(200)
                    self.send_header("Content-Length", "0")
                    self.send_header("Connection", "close")
                    self.end_headers()
                    return
                body = body[:229376]
                headers["Content-Length"] = str(len(body))
            if audit is not None and not audit.allow(method, self.path, self.headers, body):
                self.send_error(409)
                return
            fault = simulate(method, self.path) if simulate else None
            if fault == "embedded":
                result = b"  <Error><Code>InternalError</Code></Error>"
                self.send_response(200)
                self.send_header("Content-Length", str(len(result)))
                self.send_header("Connection", "close")
                self.end_headers()
                self.wfile.write(result)
                return
            if fault == "cut":
                body = prefix
            conn = HTTPConnection("127.0.0.1", remote.port, timeout=20)
            try:
                conn.request(method, self.path, body if size else None, headers)
                if drop or fault == "cut":
                    # The upstream has a real request with a length but
                    # received only the first block. Break both sockets.
                    if drop:
                        events.append("drop")
                    return
                answer = conn.getresponse()
                result = answer.read()
                if audit is not None and audit.hide(method, self.path, answer.status, len(result)):
                    return
                if (target == "lost.bin" and method in ("PUT", "MOVE")
                        and 200 <= answer.status < 300):
                    events.append("lost")
                    return
                transform = getattr(audit, "transform", None)
                if transform is not None:
                    result = transform(method, self.path, answer.status, result)
                self.send_response(answer.status)
                response_fields = answer.getheaders()
                alter_fields = getattr(audit, "response_fields", None)
                if alter_fields is not None:
                    response_fields = alter_fields(method, self.path, answer.status, response_fields)
                for name, value in response_fields:
                    if name.lower() not in {"connection", "date", "server", "transfer-encoding",
                                             "keep-alive", "content-length"}:
                        self.send_header(name, value)
                length = answer.getheader("Content-Length", "0") if method == "HEAD" else str(len(result))
                self.send_header("Content-Length", length)
                self.send_header("Connection", "close")
                self.end_headers()
                deliver = getattr(audit, "deliver", None)
                if deliver is None or not deliver(method, self.path, result, self.wfile):
                    self.wfile.write(result)
            finally:
                conn.close()

        do_OPTIONS = do_GET = do_HEAD = do_PROPFIND = do_PUT = forward
        do_LOCK = do_UNLOCK = do_MOVE = do_DELETE = do_COPY = do_MKCOL = do_POST = forward

    with ThreadingHTTPServer(("127.0.0.1", 0), Relay) as proxy:
        worker = Thread(target=proxy.serve_forever, daemon=True)
        worker.start()
        try:
            yield proxy.server_port
        finally:
            proxy.shutdown()
            worker.join(5)
    if events != ([] if late or audit is not None else ["drop", "short", "lost"]):
        raise RuntimeError(f"Unexpected {remote.kind} events: {events}")
