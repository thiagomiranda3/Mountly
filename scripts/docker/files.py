#!/usr/bin/env python3
"""Disposable server for the local container integration tests."""
import asyncio
import ctypes
from datetime import datetime, timedelta, timezone
from ipaddress import ip_address
import os
from pathlib import Path
import sys
import time

import asyncssh
from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import rsa
from pyftpdlib.authorizers import DummyAuthorizer
from pyftpdlib.filesystems import AbstractedFS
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


LATE = {"late-create.bin", "late-update.bin"}


def late(old, new):
    target = Path(os.fsdecode(new)).name
    if target in LATE and old and os.fsdecode(old).endswith(".partial"):
        (WORK / (target + ".ready")).touch(exist_ok=False)
        return WORK / (target + ".done")
    return None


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

    async def wait_for_peer(self, old, new):
        signal = late(old, new)
        if signal:
            deadline = time.monotonic() + 15
            while not signal.exists():
                if time.monotonic() > deadline:
                    raise asyncssh.SFTPFailure("Peer timeout")
                await asyncio.sleep(.025)

    async def posix_rename(self, oldpath, newpath):
        await self.wait_for_peer(oldpath, newpath)
        return super().posix_rename(oldpath, newpath)

    async def rename(self, oldpath, newpath):
        await self.wait_for_peer(oldpath, newpath)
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
        signal = late(self._rnfr, path)
        proceed = super().ftp_RNTO
        if not signal:
            return proceed(path)
        deadline = time.monotonic() + 15

        def resume():
            if signal.exists():
                proceed(path)
            elif time.monotonic() > deadline:
                self.respond("451 Peer timeout.")
            else:
                self.ioloop.call_later(.025, resume)
        resume()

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


def certificate(host):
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
    return str(PUBLIC), str(private)


def proftpd(kind, host, first, last):
    """Serve only the disposable tree, as nobody, without chroot privileges."""
    import subprocess

    if kind not in {"FTP", "FTPS", "FTPS-Implicit"}:
        raise ValueError("Not an FTP fixture")
    password = subprocess.check_output(["openssl", "passwd", "-6", "-stdin"],
                                       input=b"test-only\n").decode().strip()
    (WORK / "users").write_text(f"fixture:{password}:65534:65534:Test:{FILES}:/bin/sh\n")
    (WORK / "groups").write_text("fixture:x:65534:fixture\n")
    replace = "off" if os.getenv("NO_REPLACE") == "1" else "on"
    config = f"""
ServerName MountlyLab
ServerType standalone
DefaultServer on
UseIPv6 off
Port 2121
PassivePorts {int(first)} {int(last)}
User nobody
Group nobody
ModulePath /usr/lib/proftpd
LoadModule mod_vroot.c
VRootEngine on
DefaultRoot ~
MaxInstances 8
DefaultChdir ~
UseReverseDNS off
PidFile /work/server.pid
ScoreboardFile /work/scoreboard
ControlsEngine off
DelayEngine off
TransferLog none
WtmpLog off
RequireValidShell off
UseFtpUsers off
AuthOrder mod_auth_file.c
AuthUserFile /work/users
AuthGroupFile /work/groups
AllowOverride off
AllowOverwrite {replace}
"""
    if kind != "FTP":
        cert, key = certificate(host)
        implicit = " UseImplicitSSL" if kind == "FTPS-Implicit" else ""
        config += f"""
LoadModule mod_tls.c
TLSEngine on
TLSRequired on
TLSOptions NoSessionReuseRequired{implicit}
TLSRSACertificateFile {cert}
TLSRSACertificateKeyFile {key}
"""
    path = WORK / "proftpd.conf"
    path.write_text(config)
    os.execl("/usr/sbin/proftpd", "proftpd", "-n", "-c", str(path))


def rclone_ftp(kind, host, first, last):
    if kind not in {"FTP", "FTPS-Implicit"}:
        raise ValueError("Expected FTP or implicit FTPS")
    command = ["/usr/local/bin/rclone", "--config", "/dev/null", "serve", "ftp", str(FILES),
               "--addr", ":2121", "--user", "fixture", "--pass", "test-only",
               "--passive-port", f"{first}-{last}", "--dir-cache-time", "0s",
               "--vfs-cache-mode", "off"]
    if kind == "FTPS-Implicit":
        cert, key = certificate(host)
        command += ["--cert", cert, "--key", key]
    os.execv(command[0], command)


def tls(handler, host):
    handler.certfile, handler.keyfile = certificate(host)
    handler.tls_control_required = True
    handler.tls_data_required = True


class NoReplaceFS(AbstractedFS):
    """Use the Linux no-replace operation, not a second existence check."""

    def rename(self, src, dst):
        rename = ctypes.CDLL(None, use_errno=True).renameat2
        rename.argtypes = (ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint)
        rename.restype = ctypes.c_int
        at_fdcwd, noreplace = -100, 1
        if rename(at_fdcwd, os.fsencode(src), at_fdcwd, os.fsencode(dst), noreplace) < 0:
            number = ctypes.get_errno()
            raise OSError(number, os.strerror(number))


def ftp(kind, host, first, last):
    handler = {"FTP": Plain, "FTPS": Explicit, "FTPS-Implicit": Implicit}[kind]
    if os.getenv("NO_REPLACE") == "1":
        handler.abstracted_fs = NoReplaceFS
    handler.authorizer = DummyAuthorizer()
    handler.authorizer.add_user("fixture", "test-only", str(FILES), perm="elradfmwT")
    handler.passive_ports = range(int(first), int(last) + 1)
    if kind != "FTP":
        tls(handler, host)
    FTPServer(("0.0.0.0", 2121), handler).serve_forever()


if __name__ == "__main__":
    os.umask(0o077)
    FILES.mkdir(mode=0o700)
    if os.getenv("SERVER") == "rclone":
        rclone_ftp(*sys.argv[1:])
    elif os.getenv("SERVER") == "proftpd":
        proftpd(*sys.argv[1:])
    elif sys.argv[1] == "SFTP":
        asyncio.run(sftp())
    else:
        ftp(*sys.argv[1:])
