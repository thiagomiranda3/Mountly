"""Run real protocol clients against disposable servers on loopback."""

import asyncio, os, subprocess, tempfile, threading
from pathlib import Path
import asyncssh, boto3
from pyftpdlib.authorizers import DummyAuthorizer
from pyftpdlib.handlers import FTPHandler, TLS_FTPHandler
from pyftpdlib.servers import FTPServer
from moto.server import ThreadedMotoServer
from wsgidav.wsgidav_app import WsgiDAVApp
from cheroot.wsgi import Server


class SSH(asyncssh.SSHServer):
    def password_auth_supported(self):
        return True

    def validate_password(self, username, password):
        return username == "fixture" and password == "test-only"


def daemon(fn):
    threading.Thread(target=fn, daemon=True).start()


async def main():
    with tempfile.TemporaryDirectory() as tmp:
        base = Path(tmp)
        root = base / "root"
        root.mkdir()
        filename = "Ação 1.txt"
        (root / filename).write_bytes(b"0123456789abcdef")
        host = "127.0.0.1"
        key = asyncssh.generate_private_key("ssh-ed25519")
        ssh = await asyncssh.create_server(
            SSH,
            host,
            0,
            server_host_keys=[key],
            sftp_factory=lambda chan: asyncssh.SFTPServer(chan, chroot=str(root)),
        )
        known = base / "known"
        known.write_text(
            f"[{host}]:{ssh.get_port()} " + key.export_public_key().decode()
        )
        auth = DummyAuthorizer()
        auth.add_user("fixture", "test-only", str(root), perm="elr")
        FTPHandler.authorizer = auth
        ftp = FTPServer((host, 0), FTPHandler)
        cert = base / "cert.pem"
        private = base / "key.pem"
        ssl = (
            Path(
                subprocess.check_output(
                    ["brew", "--prefix", "openssl@4"], text=True
                ).strip()
            )
            / "bin"
            / "openssl"
        )
        subprocess.run(
            [
                ssl,
                "req",
                "-x509",
                "-newkey",
                "rsa:2048",
                "-nodes",
                "-days",
                "1",
                "-subj",
                "/CN=localhost",
                "-addext",
                "subjectAltName=IP:127.0.0.1",
                "-keyout",
                private,
                "-out",
                cert,
            ],
            check=True,
            stderr=subprocess.DEVNULL,
        )
        TLS_FTPHandler.certfile = str(cert)
        TLS_FTPHandler.keyfile = str(private)
        TLS_FTPHandler.tls_control_required = True
        TLS_FTPHandler.tls_data_required = True
        TLS_FTPHandler.authorizer = auth
        ftps = FTPServer((host, 0), TLS_FTPHandler)
        daemon(ftp.serve_forever)
        dav = Server(
            (host, 0),
            WsgiDAVApp(
                {
                    "provider_mapping": {"/": str(root)},
                    "simple_dc": {"user_mapping": {"*": True}},
                    "http_authenticator": {"domain_controller": None},
                    "verbose": 0,
                }
            ),
        )
        dav.prepare()
        daemon(dav.serve)
        moto = ThreadedMotoServer(ip_address=host, port=0, verbose=False)
        moto.start()
        sp = moto.get_host_and_port()[1]
        s3 = boto3.client(
            "s3",
            endpoint_url=f"http://{host}:{sp}",
            aws_access_key_id="fixture",
            aws_secret_access_key="test-only",
            region_name="us-east-1",
        )
        s3.create_bucket(Bucket="mountly-test")
        s3.put_object(
            Bucket="mountly-test",
            Key="prefix/" + filename,
            Body=(root / filename).read_bytes(),
        )
        batch = root / "files"
        batch.mkdir()
        for i in range(1000):
            (batch / str(i)).touch()
        env = dict(
            os.environ,
            MOUNTLY_TEST_PORTS=f"{ssh.get_port()},{ftp.socket.getsockname()[1]},{dav.bind_addr[1]},{sp},{ftps.socket.getsockname()[1]}",
            MOUNTLY_TEST_CA=str(cert),
            MOUNTLY_TEST_HOSTS=str(known),
        )
        p = await asyncio.create_subprocess_exec("swift", "test", env=env)
        result = await p.wait()
        ssh.close()
        dav.stop()
        moto.stop()
        raise SystemExit(result)


asyncio.run(main())
