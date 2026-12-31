#!/usr/bin/env python3
"""Disposable server for the local container integration tests."""
import asyncio
from datetime import datetime, timedelta, timezone
from ipaddress import ip_address
import os
from pathlib import Path
import sys

import asyncssh
from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import rsa
from pyftpdlib.authorizers import DummyAuthorizer
from pyftpdlib.handlers import FTPHandler, TLS_FTPHandler
from pyftpdlib.servers import FTPServer

WORK = Path("/work")
FILES = WORK / "files"
PUBLIC = WORK / "trust"


def record(event):
    with (WORK / "events").open("a", encoding="ascii") as log:
        log.write(event + "\n")


def shorten(name):
    path = Path(os.fsdecode(name))
    if path.suffix != ".partial":
        return
    with path.open("r+b") as data:
        if data.readline(64) == b"MOUNTLY-TEST-short\n":
            data.truncate(229376)
            record("short")


class Files(asyncssh.SFTPServer):
    def write(self, file_obj, offset, data):
        if offset == 0 and data.startswith(b"MOUNTLY-TEST-drop\n"):
            super().write(file_obj, offset, data[:32])
            file_obj.flush()
            record("drop")
            self.connection.abort()
            raise asyncssh.SFTPFailure("Dropped test upload")
        return super().write(file_obj, offset, data)

    def close(self, file_obj):
        name = file_obj.name if file_obj.writable() else None
        result = super().close(file_obj)
        if name:
            shorten(name)
        return result

    def rename(self, oldpath, newpath):
        result = super().rename(oldpath, newpath)
        if newpath.endswith(b"/lost.bin"):
            record("lost")
            self.connection.abort()
        return result


class InterruptedData:
    def recv(self, size):
        data = super().recv(size)
        if data.startswith(b"MOUNTLY-TEST-drop\n"):
            self.file_obj.write(data[:32])
            self.file_obj.flush()
            record("drop")
            self.cmd_channel.close()
            return b""
        return data


class Faults:
    lose_reply = False

    def ftp_RNTO(self, path):
        self.lose_reply = Path(path).name == "lost.bin"
        return super().ftp_RNTO(path)

    def respond(self, response, *args, **kwargs):
        if self.lose_reply and response.startswith("250 "):
            record("lost")
            self.close()
            return
        return super().respond(response, *args, **kwargs)

    def on_file_received(self, file):
        shorten(file)
        if Path(file).name.startswith("alpine-probe-"):
            with (WORK / "received").open("a", encoding="ascii") as log:
                print(Path(file).stat().st_size, file=log)


class Plain(Faults, FTPHandler):
    class dtp_handler(InterruptedData, FTPHandler.dtp_handler):
        pass


class Explicit(Faults, TLS_FTPHandler):
    class dtp_handler(InterruptedData, TLS_FTPHandler.dtp_handler):
        pass


class TestSSH(asyncssh.SSHServer):
    def password_auth_supported(self):
        return True

    def validate_password(self, username, password):
        return username == "fixture" and password == "test-only"


async def sftp():
    key = asyncssh.generate_private_key("ssh-ed25519")
    server = await asyncssh.create_server(
        TestSSH, "0.0.0.0", 2022, server_host_keys=[key],
        sftp_factory=lambda channel: Files(channel, chroot=str(FILES)),
    )
    PUBLIC.write_bytes(key.export_public_key())
    await server.wait_closed()


class Implicit(Explicit):
    def handle(self):
        self.secure_connection(self.ssl_context)

    def handle_ssl_established(self):
        super().handle()


def tls(handler, host):
    now = datetime.now(timezone.utc)
    key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    subject = x509.Name([x509.NameAttribute(x509.NameOID.COMMON_NAME, host)])
    cert = (x509.CertificateBuilder().subject_name(subject).issuer_name(subject)
            .public_key(key.public_key()).serial_number(x509.random_serial_number())
            .not_valid_before(now - timedelta(minutes=2))
            .not_valid_after(now + timedelta(hours=6))
            .add_extension(x509.SubjectAlternativeName(
                [x509.IPAddress(ip_address("127.0.0.1")), x509.DNSName(host)]), critical=False)
            .add_extension(x509.BasicConstraints(ca=True, path_length=0), critical=True)
            .sign(key, hashes.SHA256()))
    private = WORK / "server.key"
    private.write_bytes(key.private_bytes(
        serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8,
        serialization.NoEncryption()))
    PUBLIC.write_bytes(cert.public_bytes(serialization.Encoding.PEM))
    handler.certfile = str(PUBLIC)
    handler.keyfile = str(private)
    handler.tls_control_required = True
    handler.tls_data_required = True


def ftp(kind, host, first, last):
    handler = {"FTP": Plain, "FTPS": Explicit, "FTPS-Implicit": Implicit}[kind]
    handler.authorizer = DummyAuthorizer()
    handler.authorizer.add_user("fixture", "test-only", str(FILES), perm="elradfmwT")
    handler.passive_ports = range(int(first), int(last) + 1)
    if kind != "FTP":
        tls(handler, host)
    FTPServer(("0.0.0.0", 2121), handler).serve_forever()


if __name__ == "__main__":
    os.umask(0o077)
    FILES.mkdir(mode=0o700)
    if sys.argv[1] == "SFTP":
        asyncio.run(sftp())
    else:
        ftp(*sys.argv[1:])
