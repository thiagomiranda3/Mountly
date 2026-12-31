"""HTTP lab listeners for numeric loopback addresses only."""

from http.server import ThreadingHTTPServer as _ThreadingHTTPServer
from socketserver import TCPServer


class LoopbackBind:
    def server_bind(self):
        # HTTPServer normally asks DNS for its canonical name, even for 127.0.0.1.
        # Tests address the bound IP directly. Never change the process resolver.
        if self.server_address[0] not in ("127.0.0.1", "::1"):
            raise ValueError("Lab server requires a numeric loopback address")
        TCPServer.server_bind(self)
        self.server_name, self.server_port = self.server_address[:2]


class ThreadingHTTPServer(LoopbackBind, _ThreadingHTTPServer):
    """Same HTTP request handling and shutdown, with a numeric server_name."""
