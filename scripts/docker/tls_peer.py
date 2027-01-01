"""Independent Alpine FTP_TLS sender, including the TLS close handshake."""
from ftplib import FTP_TLS
import io
import os
import socket
import ssl
import sys
from uuid import UUID


def send(variant, folder, name):
    UUID(folder)
    simple = name.isascii() and all(ch.isalnum() or ch in "-._" for ch in name)
    editor = name in {label + "/" + leaf for label in ("Auto", "Save", "Export", "SaveAs")
                      for leaf in ("Report.txt", "Copy.txt")}
    if variant not in {"FTPS", "FTPS-Implicit"} or not (simple or editor or name == "Ação 1.bin"):
        raise ValueError("Unexpected fixture")
    data = sys.stdin.buffer.read()
    host = variant.replace("-", "").lower()
    context = ssl.create_default_context(cadata=os.environ["PUBLIC_ID"])
    with FTP_TLS(context=context, timeout=12) as ftp:
        if variant == "FTPS-Implicit":
            ftp.host, ftp.port = host, 2121
            raw = socket.create_connection((host, 2121), timeout=12)
            ftp.af = raw.family
            ftp.sock = context.wrap_socket(raw, server_hostname=host)
            ftp.file = ftp.sock.makefile("r", encoding=ftp.encoding)
            ftp.welcome = ftp.getresp()
        else:
            ftp.connect(host, 2121)
        ftp.login("fixture", "test-only")
        ftp.prot_p()
        ftp.cwd(folder)
        ftp.storbinary("STOR " + name, io.BytesIO(data), blocksize=65536)
        if ftp.size(name) != len(data):
            raise ValueError("Server acknowledged a short FTP_TLS write")


if __name__ == "__main__":
    send(*sys.argv[1:])
