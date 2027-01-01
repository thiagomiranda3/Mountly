"""Run real protocol clients against disposable servers on loopback."""

import asyncio, os, subprocess, tempfile, threading, socket, time
from contextlib import ExitStack, contextmanager
from pathlib import Path
from interrupted_reads import InterruptedReads, ReadServer, SIZES as READ_SIZES
from two_macs import interrupt, run_peers
from fixture_protocols import DIRECT, FILES, IMPLICIT_FTPS, quoted_validators
from ftp_staging import MutableTrace, StagedDisconnect
import asyncssh, boto3
from pyftpdlib.authorizers import DummyAuthorizer
from pyftpdlib.handlers import FTPHandler, TLS_FTPHandler
from pyftpdlib.servers import FTPServer
from loopback_server import LoopbackBind
from test_resources import fixture_workspace
from moto.moto_server.werkzeug_app import (
    DomainDispatcherApplication, MotoRequestHandler, create_backend_app,
)
from werkzeug.serving import ThreadedWSGIServer
from wsgidav.wsgidav_app import WsgiDAVApp
from cheroot.wsgi import Server


class MotoServer(LoopbackBind, ThreadedWSGIServer):
    """Moto's threaded WSGI server with the same application and request handler."""


@contextmanager
def moto_listener(host):
    app = DomainDispatcherApplication(create_backend_app)
    with MotoServer(host, 0, app, handler=MotoRequestHandler) as server:
        thread = threading.Thread(target=server.serve_forever, args=(0.05,), daemon=True)
        thread.start()
        try:
            yield server.server_port
        finally:
            server.shutdown()
            thread.join()


def write_delay():
    if os.getenv("MOUNTLY_WRITE_COUNTS") != "1":
        return 0
    ms = int(os.getenv("MOUNTLY_WRITE_DELAY_MS", "0"))
    if not 0 <= ms <= 1000:
        raise ValueError("Write delay outside 0...1000 ms")
    return ms / 1000


# One delay per independent read, never per chunk within a response.
WRITE_DELAY = write_delay()


class SSH(asyncssh.SSHServer):
    authentication_attempts = 0
    password_checks = 0
    public_key_checks = 0

    def begin_auth(self, username):
        SSH.authentication_attempts += 1
        return True

    def public_key_auth_supported(self):
        return True

    def validate_public_key(self, username, key):
        SSH.public_key_checks += 1
        return username == "fixture" and key == self.testKey

    def password_auth_supported(self):
        return True

    def validate_password(self, username, password):
        SSH.password_checks += 1
        return (
            not self.expired.exists()
            and username == "fixture"
            and password == "test-only"
        )


def verify_external_writers(root, s3):
    """Read the disposable server stores independently of Mountly and its cache."""
    if not (root / "External-SFTP" / "probe-target").is_file():
        return True  # integrityExternalWriter was not selected.
    passed = True
    for kind in DIRECT:
        folder = root / ("External-" + kind)
        names = ("external-create", "external-update")
        if kind == "S3":
            prefix = "prefix/External-S3/"
            listed = s3.list_objects_v2(Bucket="mountly-test", Prefix=prefix)
            keys = {obj["Key"] for obj in listed.get("Contents", [])}
            current = [s3.get_object(Bucket="mountly-test", Key=prefix + name)["Body"].read()
                       for name in names if prefix + name in keys]
            previous = []
        else:
            current = [p.read_bytes() for p in (folder / name for name in names) if p.is_file()]
            previous = sorted(p.read_bytes() for p in folder.glob("Mountly-backup-*") if p.is_file())
        peer = current == [b"external", b"external"]
        kept = kind == "S3" or (previous == [b"baseline", b"external"]
                                and not (folder / "tampered-backup").exists())
        print("EXTERNAL_WRITER", kind, "peer", peer, "backups", len(previous),
              "ok", peer and kept, flush=True)
        passed &= peer and kept
    return passed


def alter_staging(file):
    path = Path(os.fsdecode(file))
    if path.name == "Changed":
        from finder_roundtrip import match_finder_timestamp
        match_finder_timestamp(path)
    if not path.name.endswith(".partial") or not path.parent.name.startswith(
        "Integrity-"
    ):
        return
    data = path.read_bytes()
    if data == b"damage-in-transit":
        path.write_bytes(b"D" + data[1:])
    elif data == b"collision":
        target = path.parent / "prior.txt"
        stamp = target.stat()
        target.write_bytes(b"writer-B!")
        os.utime(target, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))


class CutUpload:
    def recv(self, size):
        data = super().recv(size)
        if data.startswith(b"fixture-interrupt-upload"):
            self.file_obj.write(data[:32])
            self.file_obj.flush()
            kind = self.cmd_channel.protocol_name
            interrupt(kind, self.cmd_channel.close)
            return b""
        return data


class TransferCounter:
    disconnects = None
    trace = MutableTrace()
    stage_channel = None
    stage_inspection = None
    lose_acknowledgement = False
    lose_transfer_reply = None

    def respond(self, message, *args, **kwargs):
        if self.stage_channel and message[:3].isdigit():
            self.trace.record(self, message[:3])
        if getattr(self, "abort_transfer", False) and message.startswith("226 "):
            self.abort_transfer = False
            message = "426 Transfer aborted."
        if self.lose_transfer_reply is not None and message.startswith("226 "):
            self.lose_transfer_reply.append("after-data")
            self.lose_transfer_reply = None
            self.close()
            return
        if self.lose_acknowledgement:
            self.lose_acknowledgement = False
            self.close()
            return
        return super().respond(message, *args, **kwargs)

    def on_disconnect(self):
        if self.stage_channel:
            self.trace.record(self, "closed")
        return super().on_disconnect()

    enabled = bool(os.getenv("MOUNTLY_FTP_END_TEST"))
    commands = {}

    def process_command(self, cmd, *args, **kwargs):
        if self.stage_channel or cmd in ("CWD", "ABOR"):
            self.trace.command(self, cmd, args)
        if WRITE_DELAY and cmd == "RETR":
            time.sleep(WRITE_DELAY)
        if self.disconnects and self.disconnects.before(self, cmd, args):
            return
        if self.enabled and cmd in ("USER", "RETR", "ABOR", "REST"):
            row = self.commands.setdefault(self.protocol_name, {})
            row[cmd] = row.get(cmd, 0) + 1
        super().process_command(cmd, *args, **kwargs)
        if cmd == "TYPE" and self.disconnects and hasattr(self.disconnects, "after_type"):
            self.disconnects.after_type(self)


class FixtureFTP(TransferCounter, FTPHandler):
    protocol_name = "FTP"

    class dtp_handler(CutUpload, FTPHandler.dtp_handler):
        pass

    def on_file_received(self, file):
        alter_staging(file)


class FixtureFTPS(TransferCounter, TLS_FTPHandler):
    protocol_name = "FTPS"
    login_attempts = 0
    handshakes = 0

    def process_command(self, cmd, *args, **kwargs):
        if cmd == "USER":
            type(self).login_attempts += 1
        super().process_command(cmd, *args, **kwargs)

    def secure_connection(self, context):
        type(self).handshakes += 1
        super().secure_connection(context)

    class dtp_handler(CutUpload, TLS_FTPHandler.dtp_handler):
        pass

    def on_file_received(self, file):
        alter_staging(file)


class ImplicitFTPS(FixtureFTPS):
    """Send the greeting only after the TLS handshake. No AUTH upgrade."""
    protocol_name = IMPLICIT_FTPS
    login_attempts = 0
    handshakes = 0

    paused = 0

    def ftp_MKD(self, path):
        # Pause the folder creation after Finder reserved the two adjacent
        # files. A slow server must not turn cleanup into a user deletion.
        folder = Path(path)
        if (os.getenv("MOUNTLY_FINDER_DELAY") == "1" and os.getenv("MOUNTLY_FINDER_ROUNDTRIP") == "copy"
                and folder.parts[-3:-1] == ("Finder-" + IMPLICIT_FTPS, "Upload")
                and folder.name.endswith(" (1)")):
            type(self).paused += 1
            time.sleep(11)
        return super().ftp_MKD(path)

    def handle(self):
        self.secure_connection(self.ssl_context)

    def handle_ssl_established(self):
        super().handle()


class FaultServer(asyncssh.SFTPServer):
    """Refuse the second rename so the client has to restore the backup."""

    if WRITE_DELAY:
        async def open(self, path, pflags, attrs):
            if pflags & asyncssh.FXF_READ:
                await asyncio.sleep(WRITE_DELAY)
            return super().open(path, pflags, attrs)

    def close(self, file_obj):
        name = file_obj.name if file_obj.writable() else None
        result = super().close(file_obj)
        if name is not None:
            alter_staging(name)
        return result

    def write(self, file_obj, offset, data):
        if offset == 0 and data.startswith(b"fixture-interrupt-upload"):
            super().write(file_obj, offset, data[:32])
            interrupt("SFTP", self.connection.abort)
            raise asyncssh.SFTPFailure("Fixture connection interrupted")
        return super().write(file_obj, offset, data)

    def rename(self, oldpath, newpath):
        if oldpath.endswith(b".partial") and newpath.endswith(b"rollback.txt"):
            raise asyncssh.SFTPFailure("Test failed rename")
        result = super().rename(oldpath, newpath)
        if (oldpath.endswith(b".partial") and newpath.endswith(b"lost-reply.txt")) or (
            oldpath.endswith(b"backup-drop.txt") and b"Mountly-backup-" in newpath
        ):
            self.connection.abort()
        return result

    def posix_rename(self, oldpath, newpath):
        if oldpath.endswith(b".partial") and newpath.endswith(b"rollback.txt"):
            raise asyncssh.SFTPFailure("Test failed rename")
        result = super().posix_rename(oldpath, newpath)
        if (oldpath.endswith(b".partial") and newpath.endswith(b"lost-reply.txt")) or (
            oldpath.endswith(b"backup-drop.txt") and b"Mountly-backup-" in newpath
        ):
            self.connection.abort()
        return result


def daemon(fn):
    threading.Thread(target=fn, daemon=True).start()


def configure_ftps(base, auth):
    cert = base / "cert.pem"
    private = base / "key.pem"
    # The release suite creates dozens of short-lived servers. When the
    # Homebrew environment is active, use its stable opt link directly.
    prefix = os.getenv("HOMEBREW_PREFIX")
    ssl = Path(prefix, "opt/openssl@4/bin/openssl") if prefix else None
    if not ssl or not ssl.is_absolute() or not ssl.is_file() or not os.access(ssl, os.X_OK):
        location = subprocess.check_output(["brew", "--prefix", "openssl@4"], text=True)
        ssl = Path(location.strip(), "bin/openssl")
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
    return cert


class InterruptedMoveServer(FaultServer):
    """Cut early and late reads, including any reconnects before the retry."""
    limits = {"CutLocal.bin": 1_048_576, "CutRemote.bin": 8_000_000}
    interrupted = set()
    started = set()
    restored = set()
    ready = None

    def read(self, file_obj, offset, size):
        path = Path(os.fsdecode(file_obj.name))
        if path.parent.name == "Finder-SFTP" and path.name in self.limits:
            if self.ready.exists():
                self.restored.add(path.name)
            else:
                if offset == 0:
                    self.started.add(path.name)
                if offset >= self.limits[path.name]:
                    if not getattr(self, "cut", False):
                        print("CUT SFTP", path.name, offset, round(time.time(), 3), flush=True)
                        self.cut = True
                    self.interrupted.add(path.name)
                    self.connection.abort()
                    raise asyncssh.SFTPFailure("Planned interruption while reading")
        return super().read(file_obj, offset, size)

    @classmethod
    def verify(cls, retry):
        if cls.started != set(cls.limits) or cls.interrupted != cls.started:
            raise RuntimeError("Missing SFTP read or connection loss for a source file")
        if cls.restored != (set(cls.limits) if retry else set()):
            raise RuntimeError("Unexpected reads after service restoration")
        print("PASS two SFTP source read failures, retry", retry)


class InterruptedSaveServer(InterruptedMoveServer):
    """Limit the upload fault to this run's separate writable SFTP root."""
    cuts = 0

    def write(self, file_obj, offset, data):
        if offset == 0 and data.startswith(b"fixture-interrupt-upload"):
            if Path(os.fsdecode(file_obj.name)).parent.name != "Recovery-SFTP":
                raise RuntimeError("Upload outside the disposable recovery folder")
            type(self).cuts += 1
            print("CUT SFTP during staged upload", flush=True)
        return super().write(file_obj, offset, data)


async def main():
    # Report only durations, never fixture paths, arguments or endpoints.
    timings = os.environ.get("MOUNTLY_FIXTURE_TIMINGS") == "1"
    last_setup = time.monotonic()

    def stage(name):
        nonlocal last_setup
        if timings:
            now = time.monotonic()
            print("FIXTURE_SETUP", name, round(now - last_setup, 3), "seconds", flush=True)
            last_setup = now

    # Stop the servers before removing their backing files, including when
    # an assertion or subprocess fails and a request thread is still alive.
    interactive = (os.getenv("MOUNTLY_FINDER_ROUNDTRIP") == "gestures"
                   and os.getenv("MOUNTLY_GESTURE_CONTROL") != "1")
    with fixture_workspace(preserve_on_error=interactive) as tmp, ExitStack() as services:
        base = Path(tmp)
        root = base / "root"
        root.mkdir()
        (root / "rollback.txt").write_bytes(b"original")
        block = bytes(range(256)) * (16 * 1024)
        (root / "stream.bin").write_bytes(block)
        filename = "Ação 1.txt"
        (root / filename).write_bytes(b"0123456789abcdef")
        host = "127.0.0.1"
        key = asyncssh.generate_private_key("ssh-ed25519")
        client_key = asyncssh.generate_private_key("ssh-ed25519")
        SSH.testKey = client_key.convert_to_public()
        SSH.expired = base / "expired"
        client_file = base / "fixture_key"
        client_key.write_private_key(client_file)
        client_file.chmod(0o600)
        gesture = os.getenv("MOUNTLY_GESTURE_EXTRA") if os.getenv("MOUNTLY_FINDER_ROUNDTRIP") == "gestures" else None
        sftp_server = FaultServer
        warnings = os.getenv("MOUNTLY_MOUNTED_WARNINGS") == "1"
        if warnings:
            sftp_server = InterruptedSaveServer
            warning_dir = Path(tempfile.mkdtemp(prefix="mountly-warning-", dir=base))
            sftp_server.ready = warning_dir / "restored"
        elif gesture in ("source-outage", "source-resume"):
            sftp_server = InterruptedMoveServer
            sftp_server.ready = base / "source-restored"
        ssh = await asyncssh.create_server(
            SSH,
            host,
            0,
            server_host_keys=[key],
            sftp_factory=lambda chan: sftp_server(chan, chroot=str(root)),
        )
        services.callback(ssh.close)
        known = base / "known"
        known.write_text(
            f"[{host}]:{ssh.get_port()} " + key.export_public_key().decode()
        )
        auth = DummyAuthorizer()
        auth.add_user("fixture", "test-only", str(root), perm="elradfmw")
        FTPHandler.authorizer = auth
        if os.getenv("MOUNTLY_FTP_OPEN_TEST"):
            from ftp_disconnect import FTPDisconnect
            TransferCounter.disconnects = FTPDisconnect(root)
        elif os.getenv("MOUNTLY_FTP_STAGE_TEST") == "1":
            TransferCounter.disconnects = StagedDisconnect(root)
        ftp = FTPServer((host, 0), FixtureFTP)
        stage("SFTP+FTP")
        cert = configure_ftps(base, auth)
        ftps = FTPServer((host, 0), FixtureFTPS)
        implicit = FTPServer((host, 0), ImplicitFTPS)
        stage("FTPS")
        daemon(ftp.serve_forever)
        app = WsgiDAVApp(
            {
                "provider_mapping": {"/": str(root)},
                "simple_dc": {"user_mapping": {"*": True}},
                "http_authenticator": {"domain_controller": None},
                "verbose": 0,
            }
        )

        bridge_test = os.getenv("MOUNTLY_BRIDGE_VERSION_TEST") == "1"

        from finder_roundtrip import DOCUMENT_TESTS
        finder_replacement = (
            os.getenv("MOUNTLY_FINDER_ROUNDTRIP") in ("occupied", "interrupted-copy", "continuation", *DOCUMENT_TESTS)
            and os.getenv("MOUNTLY_FINDER_DAV_QUOTED") == "1"
        )

        def measured_delay(environ, respond):
            if (finder_replacement and environ.get("REQUEST_METHOD") == "PROPFIND"
                    and environ.get("PATH_INFO", "").startswith("/Finder-WebDAV")):
                return quoted_validators(app, environ, respond)
            if (bridge_test and environ.get("REQUEST_METHOD") == "PROPFIND"
                    and environ.get("PATH_INFO", "").startswith("/bridge-test")):
                return quoted_validators(app, environ, respond)
            if WRITE_DELAY and environ.get("REQUEST_METHOD") == "GET":
                time.sleep(WRITE_DELAY)
            if (os.getenv("MOUNTLY_NAME_RACE") == "copy"
                    and environ.get("REQUEST_METHOD") == "PROPFIND"
                    and environ.get("PATH_INFO", "").startswith(tuple(
                        f"/Spelling-WebDAV/run-{i}" for i in range(4, 8)))):
                return quoted_validators(app, environ, respond)
            if (
                environ.get("PATH_INFO") == "/Measurement.bin"
                and environ.get("REQUEST_METHOD") == "GET"
            ):
                time.sleep(0.36)
            return app(environ, respond)

        (root / "Measurement.bin").write_bytes(block)
        dav = Server((host, 0), measured_delay)
        dav.prepare()
        services.callback(dav.stop)
        daemon(dav.serve)
        stage("WebDAV")
        using_moto = False
        binary = os.getenv("MOUNTLY_MINIO")
        alternate = os.getenv("MOUNTLY_S3_SERVER")
        if binary or alternate:
            with socket.socket() as sock:
                sock.bind((host, 0))
                sp = sock.getsockname()[1]
            data = base / "data"
            data.mkdir()
            args = (
                [
                    alternate,
                    "serve",
                    "s3",
                    str(data),
                    "--config",
                    os.devnull,
                    "--addr",
                    f"{host}:{sp}",
                    "--auth-key",
                    "fixture,test-only",
                ]
                if alternate
                else [binary, "server", str(data), "--address", f"{host}:{sp}"]
            )
            server = subprocess.Popen(
                args,
                env=dict(
                    PATH=os.environ["PATH"],
                    HOME=str(base),
                    MINIO_ROOT_USER="fixture",
                    MINIO_ROOT_PASSWORD="test-only",
                    MINIO_BROWSER="off",
                    MINIO_UPDATE="off",
                ),
                stdout=subprocess.DEVNULL,
            )

            def cleanup():
                if server.poll() is None:
                    server.terminate()
                    server.wait(timeout=10)

            services.callback(cleanup)
            for _ in range(100):
                if server.poll() is not None:
                    raise RuntimeError("S3 fixture failed to start")
                try:
                    with socket.create_connection((host, sp), 0.2):
                        break
                except OSError:
                    time.sleep(0.1)
        else:
            using_moto = True
            sp = services.enter_context(moto_listener(host))
        stage("S3-server")
        s3 = boto3.client(
            "s3",
            endpoint_url=f"http://{host}:{sp}",
            aws_access_key_id="fixture",
            aws_secret_access_key="test-only",
            region_name="us-east-1",
        )
        if binary and not alternate:
            # The TCP listener can open before MinIO's object layer is ready.
            # Retry only a read, never the first mutation.
            from botocore.exceptions import ClientError
            deadline = time.monotonic() + 15
            while True:
                try:
                    s3.list_buckets()
                    break
                except ClientError as exc:
                    if (exc.response["Error"]["Code"] != "XMinioServerNotInitialized"
                            or time.monotonic() >= deadline):
                        raise
                    time.sleep(0.1)
        s3.create_bucket(Bucket="mountly-test")
        stage("S3-bucket")
        if os.environ.get("MOUNTLY_S3_COMPLETION") == "1":
            from s3_completion import exercise
            from vault_s3 import LocalPeer
            await asyncio.to_thread(exercise, LocalPeer(s3, sp))
            return
        if os.environ.get("MOUNTLY_S3_RENAMES") == "1":
            from s3_renames import exercise, interface
            from vault_s3 import LocalPeer
            peer = LocalPeer(s3, sp)
            if language := os.environ.get("MOUNTLY_S3_RENAME_UI"):
                await asyncio.to_thread(interface, peer, language)
            else:
                await asyncio.to_thread(exercise, peer)
            return
        if os.environ.get("MOUNTLY_S3_MOVES") == "1":
            from s3_moves import exercise
            from vault_s3 import LocalPeer
            await asyncio.to_thread(exercise, LocalPeer(s3, sp))
            return
        if os.environ.get("MOUNTLY_S3_DESTINATIONS") == "1":
            from batch_destinations import s3 as destinations
            from vault_s3 import LocalPeer
            await asyncio.to_thread(destinations, LocalPeer(s3, sp))
            return
        if os.environ.get("MOUNTLY_S3_DUPLICATES") == "1":
            from s3_duplicates import exercise, interface
            from vault_s3 import LocalPeer
            peer = LocalPeer(s3, sp)
            if language := os.environ.get("MOUNTLY_DUPLICATE_UI"):
                await asyncio.to_thread(interface, peer, language)
            else:
                await asyncio.to_thread(exercise, peer)
            return
        if os.environ.get("MOUNTLY_VAULT_PARTS") == "1":
            from vault_parts import exercise
            from vault_s3 import LocalPeer
            await asyncio.to_thread(exercise, LocalPeer(s3, sp))
            return
        if os.environ.get("MOUNTLY_S3_VAULT") == "1":
            from vault_s3 import local
            await asyncio.to_thread(local, s3, sp)
            return
        s3.put_object(
            Bucket="mountly-test",
            Key="prefix/" + filename,
            Body=(root / filename).read_bytes(),
        )
        s3.put_object(Bucket="mountly-test", Key="prefix/stream.bin", Body=block)
        s3.put_object(Bucket="mountly-test", Key="pairs/changing.bin", Body=block)
        bucket_copy = os.getenv("MOUNTLY_BUCKET_COPY_TEST") == "1"
        if bucket_copy:
            s3.create_bucket(Bucket="mountly-copies")
            for key, body in [("origem + #.bin", block), ("empty", b""), ("changing", b"before")]:
                s3.put_object(Bucket="mountly-test", Key="outgoing/" + key, Body=body,
                              Metadata={"laboratory": "cross-bucket"}, ContentType="application/octet-stream")
            s3.put_object(Bucket="mountly-copies", Key="inbox/Folder/existing", Body=b"existing")
        finder_lab = os.getenv("MOUNTLY_FINDER_LAB") in ("1", "network")
        finder_modes = ["Network"] if os.getenv("MOUNTLY_FINDER_LAB") == "network" else ["Local", "Edit", "Network"]
        if finder_lab:
            for batch in ["Cold", "Warm"]:
                (base / batch).mkdir()
            for mode in finder_modes:
                s3.put_object(Bucket="mountly-test",Key=f"probe/{mode}/{mode}.bin",Body=block)
        parts_test = os.getenv("MOUNTLY_PARTS_TEST") == "1"
        if parts_test:
            parts = dict(Bucket="mountly-test", Key="pending/café.txt")
            s3.put_object(**parts,Body=b"live")
            uploads = []
            for payload in (b"local",b"foreign"):
                upload_id = s3.create_multipart_upload(**parts)["UploadId"]
                uploads.append(upload_id)
                s3.upload_part(**parts, UploadId=upload_id, PartNumber=1, Body=payload)
            for prefix in ["pending/",parts["Key"]]:
                listing = s3.list_multipart_uploads(Bucket="mountly-test", Prefix=prefix)
                if prefix == "pending/":
                    parts_count = len(listing.get("Uploads",[]))
                else:
                    assert len(listing.get("Uploads",[])) == 2
        archive_test = os.getenv("MOUNTLY_ARCHIVE_TEST") == "1"
        if archive_test:
            from datetime import datetime, timezone, timedelta
            held_bucket = "mountly-retention"
            s3.create_bucket(Bucket=held_bucket,ObjectLockEnabledForBucket=True)
            s3.put_object(Bucket=held_bucket,Key="held",Body=b"keep",ObjectLockLegalHoldStatus="ON")
            s3.put_object(Bucket=held_bucket,Key="retained",Body=b"keep",ObjectLockMode="GOVERNANCE",
                          ObjectLockRetainUntilDate=datetime.now(timezone.utc) + timedelta(days=1))
            archive_bucket = "mountly-archive"
            s3.create_bucket(Bucket=archive_bucket)
            s3.put_bucket_versioning(Bucket=archive_bucket, VersioningConfiguration={"Status":"Enabled"})
            archived = {}
            for name, kind in [("glacier", "GLACIER"), ("deep", "DEEP_ARCHIVE")]:
                obj = s3.put_object(Bucket=archive_bucket, Key=name, Body=b"retained", StorageClass=kind)
                archived[name] = obj["VersionId"]
        version_test = os.getenv("MOUNTLY_VERSIONS") == "1"
        if version_test:
            history = "mountly-history"
            s3.create_bucket(Bucket=history)
            s3.put_bucket_versioning(Bucket=history, VersioningConfiguration={"Status": "Enabled"})
            for key in ("recover", "interrupted", "collision", "replaced"):
                s3.put_object(Bucket=history, Key="history/" + key, Body=b"preserve")
            record = dict(Bucket=history, Key="history/test.bin")
            s3.put_object(**record, Body=block)
            s3.put_object(**record, Body=b"middle")
            s3.delete_object(**record)
            s3.put_object(**record, Body=b"latest")
            s3.put_object(Bucket=history, Key="history/test.bin.extra", Body=b"sibling")
        metadata_test = os.getenv("MOUNTLY_METADATA") == "1"
        # For the providers suite, create fixtures that will be removed as
        # retrievable revisions. Dedicated unversioned labs stay independent.
        if not alternate and metadata_test:
            s3.put_bucket_versioning(Bucket="mountly-test", VersioningConfiguration={"Status": "Enabled"})
        if metadata_test:
            attributes = dict(ContentType="text/plain; charset=UTF-8", CacheControl="max-age=31",
                              ContentLanguage="pt-BR", Metadata={"project": "mountly", "n": "42"})
            s3.put_object(Bucket="mountly-test", Key="metadata/Folder/existing", Body=b"prior")
            for key in ("simple", "large", "move"):
                s3.put_object(Bucket="mountly-test", Key="metadata/" + key, Body=b"before",
                              Tagging="key=first%20value&project=mountly", **attributes)
        review_count = int(os.getenv("MOUNTLY_REVIEW_COST", "0"))
        if review_count:
            siblings = int(os.getenv("MOUNTLY_REVIEW_SIBLINGS", "8"))
            assert 1 <= review_count <= 500 and 1 <= siblings <= 5000
            review_folders = ("review-cost/Flat/", "review-cost/Catalog/Year/Deep/")
            previous = {}
            for folder in review_folders:
                for index in range(siblings):
                    key = folder + f"prior-{index:04d}"
                    previous[key] = s3.put_object(
                        Bucket="mountly-test", Key=key, Body=f"retained-{index}".encode())["ETag"]
        distinct_keys = False
        explorer_ui = os.getenv("MOUNTLY_EXPLORER_UI") == "1"
        if os.getenv("MOUNTLY_EXPLORER") == "1" or explorer_ui:
            # A local MinIO data directory can share APFS's case behavior.
            # Probe the server, not the platform. Require both names on Moto.
            for name in ("item", "ITEM"):
                s3.put_object(Bucket="mountly-test", Key="case-probe/" + name, Body=name.encode())
            observed = s3.list_objects_v2(Bucket="mountly-test", Prefix="case-probe/")
            distinct_keys = {row["Key"] for row in observed["Contents"]} == {"case-probe/item", "case-probe/ITEM"}
            assert distinct_keys or not using_moto, "Moto must exercise distinct spellings"
            print("S3 distinct upper/lowercase keys", distinct_keys, flush=True)
            reviewed = {"Inbox/keep": b"prior", "Inbox/CASE": b"prior",
                        "Inbox/Existing/pin": b"prior", "Cafe\u0301/pin": b"prior"}
            reviewed.update({"Inbox/Existing/large.extra": b"same-prefix", "missing.extra": b"sibling"})
            if distinct_keys:
                reviewed.update({"Already/Seen/prior": b"prior", "Existing/Child/prior": b"prior"})
            for name, payload in {**reviewed, "Guard/prior": b"prior", "Anchored/prior": b"prior"}.items():
                s3.put_object(Bucket="mountly-test", Key="review-upload/" + name, Body=payload)
            for name, payload in [("file", b"first"), ("nested/café", b"second"), ("zero", b"")]:
                path = root / "Batch" / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(payload)
                s3.put_object(Bucket="mountly-test", Key="prefix/Batch/" + name, Body=payload)
            # Default macOS APFS cannot store Foto and FOTO separately.
            # Dotless i and capital I coexist there but collide in our exFAT upcase table.
            for name in ("Item", "ıtem"):
                s3.put_object(Bucket="mountly-test", Key="conflict/Eventos/" + name, Body=b"keep")
            listed = s3.list_objects_v2(Bucket="mountly-test", Prefix="conflict/Eventos/")
            assert {item["Key"] for item in listed["Contents"]} == {"conflict/Eventos/Item", "conflict/Eventos/ıtem"}
            for number in range(63):
                s3.put_object(Bucket="mountly-test",
                              Key=f"pick/{number:03d}/child/file", Body=b"data")
        path_test = os.getenv("MOUNTLY_PATH_TEST") == "1"
        if path_test:
            originals = {
                "\u0301note.txt": b"root",
                "Docs/\u0301note.txt": b"document",
                "Docs/cafe\u0301.txt": b"unchanged spelling",
                "Docs/\u0301sub/in.txt": b"nested",
                "Docs/sub/in.txt": b"plain",
            }
            for kind in DIRECT:
                folder = "PathCases-" + kind
                for name, payload in originals.items():
                    if kind == "S3":
                        s3.put_object(Bucket="mountly-test", Key=f"prefix/{folder}/{name}", Body=payload)
                    else:
                        target = root / folder / name
                        target.parent.mkdir(parents=True, exist_ok=True)
                        target.write_bytes(payload)
        prepare_reset = os.getenv("MOUNTLY_PREPARE_RESET") == "1"
        if prepare_reset:
            for kind in DIRECT:
                folder = "Preparation-" + kind
                for name, payload in [("a.txt", b"first"), ("sub/b.txt", b"second")]:
                    if kind == "S3":
                        s3.put_object(Bucket="mountly-test", Key=f"prefix/{folder}/{name}", Body=payload)
                    else:
                        target = root / folder / name
                        target.parent.mkdir(parents=True, exist_ok=True)
                        target.write_bytes(payload)
        responsive = os.getenv("MOUNTLY_RESPONSIVE") == "1"
        if responsive:
            import responsiveness
            responsiveness.prepare(root, s3)
        for kind in DIRECT:
            (root / ("External-" + kind)).mkdir()
            folder = root / ("Integrity-" + kind)
            folder.mkdir()
            (folder / "prior.txt").write_bytes(b"original!")
        s3.put_object(
            Bucket="mountly-test",
            Key="prefix/Integrity-S3/prior.txt",
            Body=b"original!",
        )
        if os.getenv("MOUNTLY_WRITE_DISK_TEST") or os.getenv("MOUNTLY_MANAGER_TEST"):
            for relative, contents in [
                ("Pasta/ação.txt", b"saved"),
                ("Pasta/Itens/dados.bin", b"nested"),
                ("Pasta2/file", b"unselected"),
                ("nota.txt", b"extra"),
            ]:
                s3.put_object(Bucket="mountly-test", Key=f"prefix/Selective/{relative}", Body=contents)
            for kind in DIRECT:
                race = root / ("Clients-" + kind)
                race.mkdir()
                (race / "shared.txt").write_bytes(b"original")
                if kind == "S3":
                    s3.put_object(
                        Bucket="mountly-test",
                        Key="prefix/Clients-S3/shared.txt",
                        Body=b"original",
                    )
                panel = root / ("Panel-" + kind)
                panel.mkdir()
                if os.getenv("MOUNTLY_MANAGER_TEST") and kind == "SFTP":
                    # The SFTP server closes the connection just after moving
                    # this original to a backup, before the reply reaches us.
                    (panel / "backup-drop.txt").write_bytes(b"before transfer")
                for name in ["Planejamento.txt", "Relatório.txt"]:
                    (panel / name).write_bytes(b"original")
                    if kind == "S3":
                        s3.put_object(
                            Bucket="mountly-test",
                            Key=f"prefix/Panel-S3/{name}",
                            Body=b"original",
                        )
                folder = root / ("Sync-" + kind)
                folder.mkdir()
                for name in [
                    "pull.txt",
                    "apply.txt",
                    "push.txt",
                    "dual.txt",
                    "same.txt",
                    "keep.txt",
                    "deleted.txt",
                    "removed.txt",
                    "sectors.bin",
                ]:
                    payload = b"A" * (4 << 20) if name.endswith(".bin") else b"original"
                    (folder / name).write_bytes(payload)
                    if kind == "S3":
                        s3.put_object(
                            Bucket="mountly-test",
                            Key=f"prefix/Sync-S3/{name}",
                            Body=payload,
                        )
                workspace = root / ("Workspace-" + kind)
                workspace.mkdir()
                for name, body in [
                    ("original.txt", b"abcdefgh"),
                    ("changed.txt", b"initial"),
                    ("partial.bin", block),
                    ("untouched.bin", block),
                    ("offline.txt", b"abcdefg"),
                ]:
                    (workspace / name).write_bytes(body)
                    if kind == "S3":
                        s3.put_object(
                            Bucket="mountly-test",
                            Key=f"prefix/Workspace-S3/{name}",
                            Body=body,
                        )
        batch = root / "files"
        batch.mkdir()
        for i in range(1000):
            (batch / str(i)).touch()
        def read_server():
            server = ReadServer((host, 0), InterruptedReads)
            server.early_uploads = []
            server.ambiguous_starts = 0
            server.unsafe_attempt = False
            server.reviews = {}
            server.read_barrier = base / "read-barrier"
            server.read_barrier.mkdir(exist_ok=True)
            daemon(lambda: server.serve_forever(poll_interval=0.05))
            services.callback(server.server_close)
            services.callback(server.shutdown)
            return server

        interrupted = read_server()
        ports = {"SFTP": ssh.get_port(), "FTP": ftp.socket.getsockname()[1],
                 "WebDAV": dav.bind_addr[1], "S3": sp, "FTPS": ftps.socket.getsockname()[1],
                 IMPLICIT_FTPS: implicit.socket.getsockname()[1]}
        env = dict(
            os.environ,
            MOUNTLY_DISTINCT_KEYS="1" if distinct_keys else "0",
            MOUNTLY_INTERRUPTED_PORT=str(interrupted.server_port),
            MOUNTLY_READER_BARRIER=str(interrupted.read_barrier),
            MOUNTLY_TEST_PORTS=",".join(str(ports[name]) for name in DIRECT),
            MOUNTLY_TEST_CA=str(cert),
            MOUNTLY_TEST_EXPIRY=str(SSH.expired),
            MOUNTLY_TEST_KEY=str(client_file),
            MOUNTLY_TEST_HOSTS=str(known),
        )
        if warnings:
            from finder_roundtrip import observed_disk, put_disk
            data = bytes(range(1, 256)) * 32768
            source = {"CutLocal.bin": b"Mac" + data, "CutRemote.bin": b"S3" + data[::-1]}
            put_disk(root / "Finder-SFTP", source)
            destination = root / "Recovery-SFTP"
            destination.mkdir()
            env.update(MOUNTLY_WARNING_PORT=str(ssh.get_port()), MOUNTLY_WARNING_FOLDER=str(warning_dir))
            await asyncio.to_thread(
                subprocess.run, ["scripts/smoke.sh", env.get("MOUNTLY_LANG", "pt-BR")],
                env=env, check=True)
            sftp_server.verify(True)
            if dict(observed_disk(root / "Finder-SFTP")) != source:
                raise RuntimeError("Wrong SFTP files after retry")
            body = b"fixture-interrupt-upload" + bytes(range(256)) * 12288
            stage = (warning_dir / "Stage.txt").read_bytes()
            expected = {**source, "restored": b"", "Source.bin": body, "Recovered.bin": body, "Stage.txt": stage}
            after = dict(observed_disk(destination))
            if sftp_server.cuts != 1:
                raise RuntimeError("Expected one attempted upload without automatic replay")
            remaining = after.pop("Interrupted.bin", None)
            if remaining not in (None, b"") or after != {stage.decode("utf-8"): body[:32]}:
                raise RuntimeError("Unexpected destination or incorrect staging path after disconnect")
            print("PASS SFTP pending stage matches 32 received bytes, placeholder", remaining == b"")
            if dict(observed_disk(warning_dir)) != expected:
                raise RuntimeError("Incomplete copy or extra files after retry")
            print("PASS SFTP originals and local copies after menu recovery",
                  sum(map(len, source.values())), "bytes")
            return
        if os.getenv("MOUNTLY_CLASS_TEST") == "1":
            from botocore.exceptions import ClientError
            try:
                s3.put_object(Bucket="mountly-test", Key="class-probe", Body=b"x", StorageClass="STANDARD_IA")
            except ClientError as exc:
                print("Class probe", exc.response["Error"]["Code"], flush=True)
                if exc.response["ResponseMetadata"]["HTTPStatusCode"] != 400:
                    raise
                env["MOUNTLY_CLASS_UNAVAILABLE"] = "1"
        command = ["swift", "test"]
        offline_versions = os.getenv("MOUNTLY_OFFLINE_VERSIONS") == "1"
        if offline_versions:
            assert binary and not alternate, "Use the disposable MinIO fixture"
            for kind in DIRECT:
                for leaf, payload in {"Top/Note.txt": b"first", "Top/Remain": b"stable",
                                      "Elsewhere/Untouched": b"unrelated"}.items():
                    name = f"Offline-{kind}/{leaf}"
                    if kind == "S3":
                        s3.put_object(Bucket="mountly-test", Key=name, Body=payload)
                    else:
                        target = root / name
                        target.parent.mkdir(parents=True, exist_ok=True)
                        target.write_bytes(payload)
            command += ["--filter", "offlineVersionsMounted"]
        drop_test = os.getenv("MOUNTLY_DROP_SELECTION") == "1"
        if drop_test:
            assert binary and not alternate, "Use the disposable MinIO fixture"
            s3.put_object(Bucket="mountly-test", Key="drop-check/unchanged.txt", Body=b"untouched")
            command += ["--filter", "dropSelectionS3Integration"]
        if bridge_test:
            folder = root / "bridge-test"
            folder.mkdir()
            env["MOUNTLY_BRIDGE_TEST_ROOT"] = str(folder)
            for leaf in ("version.bin", "race.bin", "retained.bin"):
                (folder / leaf).write_bytes(b"original")
                s3.put_object(Bucket="mountly-test", Key="bridge-test/" + leaf, Body=b"original")
            command += ["--filter", "networkVolumeVersionLab"]
        if finder_lab:
            env["MOUNTLY_FINDER_DIRECTORY"] = str(base)
            print("FINDER LOG", base / "events", flush=True)
            command += ["--filter", "finderCopyTrial"]
        if os.getenv("MOUNTLY_ACCESS_LAB") == "1":
            command += ["--filter", "accessProbe"]
        if os.getenv("MOUNTLY_EDITOR_SERVERS") == "1":
            # All identity checks use disposable public keys and the normal
            # connection. Only verified hosts may reach authentication.
            encrypted = base / "client-encrypted"
            client_key.write_private_key(encrypted)
            encrypted.chmod(0o600)
            # The fixture has no external accounts. Use the system OpenSSH
            # encoder with a fixed test-only phrase and a disposable key.
            subprocess.run(
                ["/usr/bin/ssh-keygen", "-q", "-p", "-P", "", "-N", "local-key-phrase",
                 "-f", str(encrypted)],
                check=True, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
            )
            changed = base / "changed-host"
            changed.write_text(
                f"[{host}]:{ssh.get_port()} " + client_key.export_public_key().decode()
            )
            missing = base / "other-host"
            missing.write_text("[other.invalid]:22 " + key.export_public_key().decode())
            identity_files = {
                path: (path.read_bytes(), path.stat().st_mtime_ns)
                for path in (known, missing, changed)
            }
            env.update(
                MOUNTLY_ENCRYPTED_KEY=str(encrypted),
                MOUNTLY_HOST_MISSING=str(missing),
                MOUNTLY_HOST_CHANGED=str(changed),
                MOUNTLY_HOST_FINGERPRINT=key.get_fingerprint("sha256"),
            )
            command += ["--filter", "connectionEditorProviders"]
        lab = os.getenv("MOUNTLY_LAB_STEPS")
        if lab:
            import version_lab
            prefix = os.getenv("MOUNTLY_LAB_PREFIX")
            path, steps = version_lab.plan(
                s3, base, int(lab), int(os.getenv("MOUNTLY_LAB_SEED", "271828")),
                collisions=os.getenv("MOUNTLY_LAB_PAIR") == "1",
                faults=os.getenv("MOUNTLY_LAB_FAULTS") == "1",
                prefix=int(prefix) if prefix is not None else None,
            )
            if prefix is not None:
                import version_faults
                env["MOUNTLY_LAB_PREFIX"] = prefix
                if not any(step["op"] in version_faults.FAULTS for step in steps):
                    env.pop("MOUNTLY_LAB_FAULTS", None)
            paired = env.get("MOUNTLY_LAB_PAIR") == "1"
            duplicate = env.get("MOUNTLY_LAB_DUPLICATE") == "1"
            if duplicate and (not paired or prefix is None or steps[-1]["op"] != "duel"
                              or env.get("MOUNTLY_LAB_FAULTS") == "1"):
                raise ValueError("Use a paired prefix ending in a duel with no earlier faults")
            env["MOUNTLY_LAB_PLAN"] = str(path)
            command += ["--filter", "versionLaboratory"]
        if os.getenv("MOUNTLY_THREAD_SANITIZER") == "1":
            command += ["--scratch-path", ".build/tsan-rc", "--sanitize=thread"]
        if parts_test:
            import uuid
            part_work = base / "crash-multipart"
            part_work.mkdir()
            env["MOUNTLY_PARTS_DIR"] = str(part_work)
            env["MOUNTLY_PARTS_PROFILE"] = str(uuid.uuid4())
            env["MOUNTLY_PARTS_COUNT"] = str(parts_count)
            env["MOUNTLY_PENDING_ID"] = uploads[0]
            command += ["--filter", "abandonedParts"]
        if os.getenv("MOUNTLY_CLASS_TEST") == "1":
            command += ["--filter", "storageClass"]
        if os.getenv("MOUNTLY_FTP_END_TEST"):
            command += ["--filter", "ftpReadsToEnd"]
        if os.getenv("MOUNTLY_FTP_OPEN_TEST"):
            command += ["--filter", "ftpInitialListing"]
        if os.getenv("MOUNTLY_FTP_STAGE_TEST") == "1":
            command += ["--filter", "ftpInterruptedReplacement"]
        if os.getenv("MOUNTLY_EDITOR_SIGNALS") == "1":
            command += ["--filter", "serverEditorSignals"]
        reuse_rounds = os.getenv("MOUNTLY_FTP_REUSE_ROUNDS")
        if reuse_rounds is not None:
            reuse_rounds = int(reuse_rounds)
            if not 1 <= reuse_rounds <= 500:
                raise ValueError("FTP reuse count outside 1...500")
            command += ["--filter", "integrityServerChangesDuringStaging"]
        if os.getenv("MOUNTLY_REVIEW_MOUNTS"):
            assert os.getenv("MOUNTLY_WRITE_DISK_TEST") == "1"
            command += ["--filter", "editingDirectoryChurn"]
        if review_count:
            command += ["--filter", "reviewedS3Cost"]
            if os.getenv("MOUNTLY_REVIEW_OPTIMIZED") == "1":
                command += ["-j", "4", "-c", "release", "-Xswiftc", "-DMOUNTLY_BENCH",
                            "--scratch-path", ".build/stream-load"]
        if prepare_reset:
            command += ["--filter", "resetDuringPreparation"]
        if os.getenv("MOUNTLY_VERSION_RETIRE") == "1":
            command += ["--filter", "retireVersionReads"]
        if os.getenv("MOUNTLY_PANEL_QUEUE") == "1":
            command += ["--filter", "dropQueuedPanelReads"]
        if os.getenv("MOUNTLY_LOOKUP_COST"):
            command += ["--filter", "cachedLookupCost"]
            if os.getenv("MOUNTLY_LOOKUP_RELEASE") == "1":
                command += ["-j", "4", "-c", "release", "-Xswiftc", "-DMOUNTLY_BENCH",
                            "--scratch-path", ".build/stream-load"]
        if responsive:
            command += ["--filter", "readDuringUpload"]
        if os.getenv("MOUNTLY_WRITE_COUNTS") == "1":
            command += ["--filter", "writeCounts"]
        if os.getenv("MOUNTLY_WRITE_PROOFS") == "1":
            command += ["--filter", "largeWriteProof"]
        if os.getenv("MOUNTLY_PROOF_MEMORY") == "1":
            command += ["--filter", "writeProofMemory"]
        if os.getenv("MOUNTLY_PAIR_PACED") == "1":
            command += ["--filter", "twoExplicitDestinations"]
        if os.getenv("MOUNTLY_SHARED_READ_DELAY_MS") is not None:
            command += ["--filter", "concurrentNetworkReads"]
        if path_test:
            command += ["--filter", "remotePath"]
        if os.getenv("MOUNTLY_CREATE_ROUNDS"):
            command += ["--filter", "integrityRaces"]
        elif os.getenv("MOUNTLY_INTEGRITY_ONLY") == "1":
            command += ["--filter", "integrity"]
        if explorer_ui:
            env["MOUNTLY_EXPLORER_PORT"] = str(ports["S3"])
            command = ["scripts/smoke.sh", os.getenv("MOUNTLY_LANG", "pt-BR")]
        if os.getenv("MOUNTLY_MANAGER_TEST"):
            s3.put_object(Bucket="mountly-test", Key="review-panel/Trabalhos/existente.txt", Body=b"original")
            command = ["scripts/smoke.sh", os.getenv("MOUNTLY_LANG", "pt-BR")]
        if os.getenv("MOUNTLY_FINDER_ROUNDTRIP"):
            import finder_roundtrip
            await asyncio.to_thread(finder_roundtrip.run, base, root, s3, env)
            if sftp_server is InterruptedMoveServer:
                sftp_server.verify(gesture == "source-resume")
            if os.getenv("MOUNTLY_FINDER_DELAY") == "1":
                if ImplicitFTPS.paused != 1:
                    raise RuntimeError("Expected one delayed implicit FTPS folder creation")
                print("PASS Finder delay at the FTPS server")
            return
        if os.getenv("MOUNTLY_NAME_RACE") == "delivery":
            import delivery_lab
            result = await delivery_lab.run(base, root, s3, env, command)
        elif os.getenv("MOUNTLY_NAME_RACE") in ("1", "copy", "folder"):
            import spelling_lab
            result = await spelling_lab.run(base, root, s3, env, command)
        elif lab and os.getenv("MOUNTLY_LAB_PAIR") == "1":
            result = await version_lab.pair(env)
        elif os.getenv("MOUNTLY_STS_TEST") in ("quick", "wait"):
            assert binary and not alternate, "Use a disposable MinIO"
            import temporary_sessions
            result = await temporary_sessions.run(base, s3, env, sp)
        elif os.getenv("MOUNTLY_TRASH_TEST") == "1":
            import trash_lab
            result = await trash_lab.run(base, root, s3, env)
        elif os.getenv("MOUNTLY_MAC_FILE_TEST") == "1":
            import mac_archive_lab
            result = await mac_archive_lab.run(base, root, s3, env)
        elif os.getenv("MOUNTLY_EXPAND_TEST") == "1":
            import expansion_lab
            result = await expansion_lab.run(base, s3, env)
        elif os.getenv("MOUNTLY_BATCH_RESTART") == "1":
            assert not alternate, "Use disposable MinIO or Moto"
            import review_restart
            result = await review_restart.run(base, s3, env)
        elif os.getenv("MOUNTLY_COPY_RESTART") == "1":
            import copy_restart
            result = await copy_restart.run(base, s3, env)
        elif os.getenv("MOUNTLY_OLDER_ORIGIN") == "1":
            assert not alternate, "Use disposable MinIO or Moto"
            import older_origin
            result = await older_origin.run(base, root, s3, env, command)
        elif os.getenv("MOUNTLY_CRASH_WRITES") == "1":
            import crash_writes
            result = await crash_writes.run(root, s3, env)
        elif os.getenv("MOUNTLY_TWO_MACS") == "1":
            result = await run_peers(root, s3, env)
        else:
            result = 0
            if parts_test:
                crash = await asyncio.create_subprocess_exec(*command, env=dict(env,MOUNTLY_PARTS_CRASH="1"))
                await crash.wait()
                if not (part_work / "crashed").exists() or not s3.list_multipart_uploads(
                    Bucket="mountly-test", Prefix="pending/real.bin"
                ).get("Uploads"):
                    print("FAIL process did not reach the multipart crash point")
                    result = 1
            if result == 0:
                env.pop("MOUNTLY_PAIR_COST", None)
                full_suite = command[:2] == ["swift", "test"] and "--filter" not in command
                if (path_test or full_suite) and not alternate and not metadata_test:
                    s3.put_bucket_versioning(Bucket="mountly-test", VersioningConfiguration={"Status": "Enabled"})
                    if full_suite and os.getenv("MOUNTLY_WRITE_DISK_TEST"):
                        s3.put_object(Bucket="mountly-test", Key="prefix/Sync-S3/removed.txt", Body=b"original")
                if full_suite:
                    # The two SharedReadServer tests require an initially free
                    # auxiliary slot and deliberately exhaust it. Other exports
                    # contend on a different port, at the same time.
                    probe_host = read_server()
                    env["MOUNTLY_AUXILIARY_TEST_PORT"] = str(probe_host.server_port)
                # The server holds a real response for at most 12 s. A
                # saturated runner can consume that entire window before
                # scheduling the cancellation itself. Exercise all clients
                # together without hundreds of unrelated Swift test cases.
                barriers = (
                    # Native clients must also drain a refused chunked PUT
                    # within the real five-second socket deadline.
                    "loopbackRejectsAPutBeforeTheFirstByteAndClosesAfterward|"
                    "bufferedCopyWithdrawalKeepsAJoinedRangeAlive|davNativeCloseCancelsAnUncommittedRequest|"
                    # An occupied WebDAV reader has a bounded lifetime too.
                    # Exercise the pause/retirement races with the other
                    # stalled connections, keeping the six-second deadline.
                    "davWaitingRead|davBusyVerification|davCheckpointProgress|"
                    "independentCopiesCanRetireASilentReader|"
                    "dropQueuedPanelReads|silentBatchVerification|"
                    "davCopyCanStopWhileTheOriginIsSilent|silentDownloadVerification|managedDownloadListing|managedFolderListing|"
                    "managedFolderRestart|heldOfflineVersionListing|pausedPairWithReusedVersion|"
                    "offlineBatchRequiresIndependentProofAtPublication|offlineSingleExport"
                )
                staging = "integrityServerChangesDuringStaging"
                # Signed calls on an anonymous XPC connection require
                # dispatch in both directions. Measure them away from the
                # full pool of protocol tasks, keeping the reply deadline.
                xpc = "finderRoundTripsThroughAnonymousXPC"
                main = command + ["--skip", "|".join((barriers, staging, xpc))] if full_suite else command
                p = await asyncio.create_subprocess_exec(*main, env=env)
                result = await p.wait()
                if not result and full_suite:
                    xpc_env = env.copy()
                    xpc_env.setdefault("MOUNTLY_XPC_ROUNDS", "16")
                    finder = await asyncio.create_subprocess_exec(
                        *command, "--skip-build", "--filter", xpc, env=xpc_env)
                    result = await finder.wait()
                if not result and full_suite:
                    # The noReceipt case must reach the staged callback. Run
                    # its two clients apart from tests aborting FTP data
                    # channels. replace426 exercises a lost LIST after MKD
                    # separately. Never retry a write or skip a failed case.
                    stages = await asyncio.create_subprocess_exec(
                        *command, "--skip-build", "--filter", staging, env=env)
                    result = await stages.wait()
                    if not result:
                        for protocol in FILES:
                            directory = root / ("External-" + protocol) / "Integrity-Mutable"
                            assert (directory / "noReceipt.txt").read_bytes() == b"baseline", protocol
                            assert (directory / "placeholder.txt").read_bytes() == b"my-edit!", protocol
                            print("STAGING_ORIGINAL", protocol, "intact", flush=True)
                if not result and full_suite:
                    blocked = await asyncio.create_subprocess_exec(
                        *command, "--skip-build", "--filter", barriers, env=env)
                    result = await blocked.wait()
                    if not result:
                        probes = [
                            "group-native-cancel", "group-native-socket", "group-copy-buffer-shared",
                            "group-panel-reset", "group-panel-cancel", "group-verify-folder",
                            "group-verify-folder-pause", "group-verify-archive",
                            "differences-silent",
                        ]
                        for prefix in ("one", "file", "folder"):
                            probes.extend(f"differences-{prefix}-{action}"
                                          for action in ("first", "final", "pause", "resume", "quick", "reuse", "blink"))
                        probes.extend("differences-versions-" + action
                                      for action in ("parallel", "cancel", "busy", "limited", "reset"))
                        probes.extend("differences-tree-" + event
                                      for event in ("stable", "renamed", "cancel", "quick", "reset"))
                        for mode in ("buffer", "stream"):
                            prefix = "group-copy-" + ("buffer-" if mode == "buffer" else "")
                            probes.extend(prefix + action for action in ("cancel", "pause", "fast"))
                            probes.extend(f"group-verify-{mode}-{action}"
                                          for action in ("cancel", "pause", "changed"))
                        for probe in probes:
                            assert (interrupted.read_barrier / (probe + ".started")).exists(), probe
                        shared = "group-copy-buffer-shared"
                        requests = (interrupted.read_barrier / (shared + ".ranges")).read_text("ascii")
                        if requests != f"0-{READ_SIZES[shared] - 1}\n":
                            raise RuntimeError("Cancellation must preserve a single shared request")
                        print("PASS stalled transport barriers, cancellations and session resets", flush=True)
                if not result and full_suite:
                    # Keep the integrity trial under load. Measure one GET for
                    # two ready consumers separately from unrelated disk I/O.
                    pair = await asyncio.create_subprocess_exec(
                        *command, "--skip-build", "--filter", "twoExplicitDestinations",
                        env=dict(env, MOUNTLY_PAIR_COST="1"),
                    )
                    result = await pair.wait()
        if offline_versions and result == 0:
            for kind in DIRECT:
                prefix = f"Offline-{kind}/"
                change = b"other" if kind == "S3" else b"longer"
                for leaf, body in {"Top/Note.txt": change, "Top/Added.txt": change,
                                   "Top/Remain": b"stable", "Elsewhere/Untouched": b"unrelated"}.items():
                    name = prefix + leaf
                    if kind == "S3":
                        saved = s3.get_object(Bucket="mountly-test", Key=name)["Body"].read()
                    else:
                        saved = (root / name).read_bytes()
                    assert saved == body, (kind, leaf)
            print("PASS independent offline check of both clients and unselected files", flush=True)
        if drop_test and result == 0:
            expected = {"unchanged.txt": b"untouched", "Only me.txt": b"selected",
                        "Selection/Read me.pdf": b"payload", "Anexo 1.txt": b"attachment",
                        "Captura 🎨.txt": b"color", "vazio.txt": b""}
            data = s3.list_objects_v2(Bucket="mountly-test", Prefix="drop-check/")
            assert not data["IsTruncated"]
            assert {it["Key"] for it in data["Contents"]} == {"drop-check/" + k for k in expected}
            for name, payload in expected.items():
                item = s3.get_object(Bucket="mountly-test", Key="drop-check/" + name)
                assert item["Body"].read() == payload
            print("PASS independent MinIO verification of selected files only", flush=True)
        if os.getenv("MOUNTLY_EDITOR_SERVERS") == "1" and result == 0:
            assert SSH.authentication_attempts == 2, SSH.authentication_attempts
            assert SSH.password_checks == 1 and SSH.public_key_checks >= 1
            print("PASS SSH one password login and one protected-key login", flush=True)
            for path, expected in identity_files.items():
                assert (path.read_bytes(), path.stat().st_mtime_ns) == expected
            print("PASS SSH identity refusal before login, known_hosts unchanged", flush=True)
        if responsive and result == 0:
            responsiveness.verify(root, s3)
        if path_test and result == 0:
            expected = dict(originals)
            expected["Docs/\u0301note.txt"] = b"updated document"
            prior = [b"document"]
            if os.getenv("MOUNTLY_PATH_MOUNT") == "1":
                expected["Docs/cafe\u0301.txt"] = b"!nchanged spelling"
                prior.append(b"unchanged spelling")
            if os.getenv("MOUNTLY_PATH_EDIT") == "1":
                prior.append(expected["Docs/cafe\u0301.txt"])
                prior.append(expected["Docs/\u0301sub/in.txt"])
                expected["Docs/cafe\u0301.txt"] = b"changed offline"
                expected["Docs/\u0301sub/in.txt"] = b"changed nested"
            expected["Docs/\u0301sub/\u0301result.txt"] = b"published"
            for kind in DIRECT:
                folder = "PathCases-" + kind
                if kind == "S3":
                    prefix = f"prefix/{folder}/"
                    listed = s3.list_objects_v2(Bucket="mountly-test", Prefix=prefix)
                    actual = {obj["Key"][len(prefix):]: s3.get_object(
                        Bucket="mountly-test", Key=obj["Key"])["Body"].read()
                        for obj in listed.get("Contents", [])}
                else:
                    base_path = root / folder
                    actual = {str(file.relative_to(base_path)): file.read_bytes()
                              for file in base_path.rglob("*") if file.is_file()}
                    prefixes = ("Docs/Mountly-backup-", "Docs/\u0301sub/Mountly-backup-")
                    backups = [k for k in actual if k.startswith(prefixes)]
                    saved = sorted(actual.pop(k) for k in backups)
                    assert saved == sorted(prior), (kind, saved)
                assert actual == expected, (kind, actual)
                print("PASS independent Unicode paths, bytes and original", kind, flush=True)
        if not verify_external_writers(root, s3):
            result = 1
        if TransferCounter.disconnects and not TransferCounter.disconnects.check():
            result = 1
        if not TransferCounter.trace.check(root, reuse_rounds, result != 0):
            result = 1
        if os.getenv("MOUNTLY_FTP_END_TEST"):
            count = int(os.environ["MOUNTLY_FTP_END_TEST"])
            for mode in ("FTP", "FTPS", IMPLICIT_FTPS):
                row = TransferCounter.commands.get(mode, {})
                print("FTP_EOF", mode, row, flush=True)
                if (row.get("ABOR", 0) or row.get("USER") != 1
                        or row.get("RETR") != count or row.get("REST", 0) != count // 2):
                    result = 1
        if result == 0 and os.getenv("MOUNTLY_FTPS_CHECK") == "1":
            handlers = (FixtureFTPS, ImplicitFTPS)
            assert all(c.login_attempts > 0 for c in handlers)
            previous = [(c.handshakes, c.login_attempts) for c in handlers]
            untrusted = dict(env, MOUNTLY_UNTRUSTED_FTPS="1")
            del untrusted["MOUNTLY_TEST_CA"]
            reject = await asyncio.create_subprocess_exec(
                "swift", "test", "--skip-build", "--filter", "rejectUntrustedFTPS", env=untrusted)
            assert await reject.wait() == 0
            for handler, (handshakes, attempts) in zip(handlers, previous):
                assert handler.handshakes == handshakes + 1
                assert handler.login_attempts == attempts
                print("PASS", handler.protocol_name, "untrusted certificate rejected before login")
        if finder_lab and result == 0:
            for mode in finder_modes:
                key = f"probe/{mode}/{mode}.bin"
                original = s3.get_object(Bucket="mountly-test",Key=key)["Body"].read()
                if original != block:
                    raise RuntimeError("Original changed " + mode)
                for batch in ["Cold","Warm"]:
                    if (base / batch / f"{mode}.bin").read_bytes() != block:
                        raise RuntimeError("Mismatch after eject " + mode)
                print("PASS independent bytes after eject", mode, len(block), flush=True)
        if bucket_copy and result == 0:
            expected_copies = {
                "Folder/existing": b"existing", "Folder/late": b"other writer",
                "Folder/cópia + #.bin": block, "empty": b""
            }
            objects = s3.list_objects_v2(Bucket="mountly-copies")
            assert {item["Key"] for item in objects.get("Contents", [])} == {
                "inbox/" + key for key in expected_copies
            }
            for key, body in expected_copies.items():
                reply = s3.get_object(Bucket="mountly-copies", Key="inbox/" + key)
                assert reply["Body"].read() == body
                if key in ("Folder/cópia + #.bin", "empty"):
                    assert reply["Metadata"]["laboratory"] == "cross-bucket"
            source = s3.get_object(Bucket="mountly-test", Key="outgoing/origem + #.bin")
            assert source["Body"].read() == block
            assert not s3.list_multipart_uploads(Bucket="mountly-copies").get("Uploads")
            print("PASS independent cross-bucket bytes, metadata, source and competing writer", flush=True)
        if review_count and result == 0:
            pages = s3.get_paginator("list_objects_v2").paginate(Bucket="mountly-test", Prefix="review-cost/")
            observed = {item["Key"]: item["ETag"] for page in pages for item in page.get("Contents", [])}
            expected = {folder + f"new-{index:04d}": f"payload-new-{index:04d}".encode()
                        for folder in review_folders for index in range(review_count)}
            if siblings >= 1000:
                expected.update({folder + name: f"replace/{name}".encode()
                                 for folder in review_folders for name in ("a-first.bin", "z-last.bin")})
            assert set(observed) == set(previous) | set(expected)
            created = len(expected)
            assert all(observed[key] == tag for key, tag in previous.items())
            for folder in review_folders:
                for index in {0, siblings // 2, siblings - 1}:
                    expected[folder + f"prior-{index:04d}"] = f"retained-{index}".encode()
            for key, body in expected.items():
                assert s3.get_object(Bucket="mountly-test", Key=key)["Body"].read() == body
            print(f"PASS reviewed S3 cost, {len(previous)} prior keys and {created} new files")
        if os.getenv("MOUNTLY_MANAGER_TEST") == "1" and result == 0:
            prefix = "review-panel/Trabalhos/"
            expected = {name: b"from Mac" for name in (
                "Fotos/Ateliê.jpg", "Cartaz.pdf", "Fotos/01.jpg", "Fotos/02.jpg", "Resumo.txt", "outro.txt")}
            expected.update({"Fotos/Arquivo/": b"", "existente.txt": b"original",
                             "A-Projeto.pdf": b"reviewed", "B-Proposta.pdf": b"reviewed",
                             "C-Resumo.pdf": b"modified"})
            if os.getenv("MOUNTLY_REVIEW_PROGRESS") == "1":
                expected["Progresso.bin"] = b"C" * ((16 << 20) + 5)
            actual = s3.list_objects_v2(Bucket="mountly-test", Prefix=prefix)
            assert {item["Key"] for item in actual["Contents"]} == {prefix + name for name in expected}
            for name, data in expected.items():
                assert s3.get_object(Bucket="mountly-test", Key=prefix + name)["Body"].read() == data
            if os.environ.get("MOUNTLY_RCLONE"):
                prefix = "review-panel/Mountly-"
                listing = s3.list_objects_v2(Bucket="mountly-test", Prefix=prefix)
                assert len(listing["Contents"]) == 2
                names = set()
                for item in listing["Contents"]:
                    key = item["Key"]
                    names.add(key.rsplit("/", 1)[0])
                    obj = s3.get_object(Bucket="mountly-test", Key=key)["Body"].read()
                    assert b"Vault from the app" not in obj and b"Private input" not in obj
                    assert "Private input" not in key and obj.startswith(b"RCLONE")
                assert len(names) == 1
                print("PASS only two encrypted objects from the mounted vault manager")
            print("PASS S3 panel upload and original bytes")
        if (os.getenv("MOUNTLY_EXPLORER") == "1" and result == 0 and not lab
                and not any(os.getenv(k) for k in ("MOUNTLY_MANAGER_TEST", "MOUNTLY_TWO_MACS", "MOUNTLY_SYNC_ONLY", "MOUNTLY_INTEGRITY_ONLY"))):
            expected = {**reviewed, "Inbox/New/nested/café.txt": b"local",
                        "Inbox/New/nested/two": b"", "Inbox/New/empty/": b"", "Inbox/New/tmp/": b"",
                        "Inbox/Existing/large": b"F" * ((16 << 20) + 5),
                        "root-new": b"local", "Cafe\u0301/visita": b"local",
                        "peer": b"other", "lost": b"local", "marker/": b"other",
                        "after": b"other", "branch/peer": b"other", "CASE": b"other",
                        "pause": b"other", "stop": b"local", "between": b"local",
                        "different": b"other", "empty-lost/": b"", "rewritten": b"other"}
            if distinct_keys:
                expected.update({"ALREADY/peer": b"other", "EXISTING/peer": b"other",
                                 "Existing/Child/ancestor-after": b"local",
                                 "alias": b"local", "ALIAS": b"other",
                                 "album/child": b"local", "Album/peer": b"other"})
            prefix = "review-upload/"
            objects = s3.list_objects_v2(Bucket="mountly-test", Prefix=prefix)
            actual = {item["Key"][len(prefix):] for item in objects.get("Contents", [])}
            assert not objects.get("IsTruncated") and actual == set(expected), actual ^ set(expected)
            for name, payload in expected.items():
                body = s3.get_object(Bucket="mountly-test", Key=prefix + name)["Body"]
                assert body.read() == payload, name
            print("PASS S3 reviewed keys, markers, lost reply, exact bytes and competing changes")
            for kind in FILES:
                prefix = f"delivery/{kind}/"
                expected = {"copy/file": b"first", "copy/nested/café": b"second",
                            "copy/zero": b"", "late": b"other", "uncertain": b"first",
                            "replaced-file": b"first", "replaced-receipt": b"first",
                            "before-send": b"first", "unicode": b"second"}
                if kind == "SFTP":
                    expected.update({"peer/file": b"first", "midway/file": b"other", "midway/nested/café": b"second", "midway/zero": b""})
                actual = s3.list_objects_v2(Bucket="mountly-test", Prefix=prefix)
                assert {obj["Key"] for obj in actual.get("Contents", [])} == {prefix + item for item in expected}
                for item, content in expected.items():
                    assert s3.get_object(Bucket="mountly-test", Key=prefix + item)["Body"].read() == content
                for item in ("file", "zero", "nested/café"):
                    assert (root / "Batch" / item).read_bytes() == expected["copy/" + item]
                print("PASS delivery bytes, original and racing writer", kind)
        if parts_test and result == 0:
            assert not s3.list_multipart_uploads(Bucket="mountly-test", Prefix="pending/real.bin").get("Uploads")
            assert not s3.list_objects_v2(Bucket="mountly-test", Prefix="pending/real.bin").get("Contents")
            remaining = s3.list_multipart_uploads(Bucket="mountly-test", Prefix=parts["Key"])
            assert [x["UploadId"] for x in remaining["Uploads"]] == [uploads[1]]
            assert s3.get_object(**parts)["Body"].read() == b"live"
            assert s3.list_parts(**parts, UploadId=uploads[1])["Parts"][0]["Size"] == 7
            print("PASS foreign upload and published bytes remain unchanged")
        if result == 0:
            assert not interrupted.unsafe_attempt, "Ambiguous multipart response led to mutation"
            if interrupted.reviews:
                assert interrupted.reviews == {"review-tag": 2, "review-token": 2, "review-extra": 2}
                print("PASS three changed multipart reviews, no DELETE")
            if interrupted.ambiguous_starts:
                assert interrupted.ambiguous_starts == 1
                print("PASS ambiguous upload ID, no part or automatic cleanup")
        if result == 0 and os.getenv("MOUNTLY_WRITE_PROOFS") == "1":
            expected = [root + "reply-" + mode for root in ("/write-proof/", "/mountly-test/write-proof/")
                        for mode in ("file", "conflict", "empty")]
            expected += ["/mountly-test/write-proof/reply-" + mode for mode in ("part", "manifest")]
            assert sorted(path for path, count in interrupted.early_uploads) == sorted(expected), interrupted.early_uploads
            print("PASS premature HTTP replies, no replay", interrupted.early_uploads)
        if getattr(interrupted, "false_preflight", False) and result == 0:
            assert getattr(interrupted, "false_acknowledgments", 0) == 1, "missing or repeated PUT"
            print("PASS rejected false DAV success after lock discovery and one staged PUT")
        if hasattr(interrupted, "restores") and result == 0:
            assert interrupted.restores == {
                "cold-active": 1, "cold-bulk": 1, "cold-lost": 1, "cold-late": 1}
            assert interrupted.archive_checks == 3
            print("PASS only four requested restores, no retry after disconnect or late 202")
        if archive_test and not result:
            versions = s3.list_object_versions(Bucket=held_bucket)
            assert sorted(x["Key"] for x in versions["Versions"]) == ["held","retained"]
            assert not versions.get("DeleteMarkers")
            print("PASS two protected versions, no marker and no extra copies")
            for name, version in archived.items():
                info = s3.head_object(Bucket=archive_bucket, Key=name)
                assert info["VersionId"] == version and info.get("Restore"), info.get("Restore")
                print("PASS restore header and unchanged version", name)
        if version_test and result == 0:
            assert s3.get_object(**record)["Body"].read() == b"latest"
            print("PASS current bytes unchanged after historical download")
        if lab and result == 0:
            try:
                version_lab.verify(s3, base, steps, paired=paired, duplicate=duplicate)
            except Exception as error:
                print("FAIL version lab", error)
                result = 1
        if os.getenv("MOUNTLY_CLASS_TEST") == "1" and result == 0:
            if env.get("MOUNTLY_CLASS_UNAVAILABLE"):
                assert not s3.list_objects_v2(Bucket="mountly-test",Prefix="classes/rejected").get("Contents")
                print("PASS no fallback when storage class refused")
            for name, size in [("small", 43), ("multipart", (16 << 20) + 5)]:
                obj = s3.get_object(Bucket="mountly-test", Key="classes/" + name)
                assert obj.get("StorageClass", "STANDARD") == "STANDARD"
                assert obj["Body"].read() == bytes([67]) * size
                print("PASS storage class and final bytes", name)
        if metadata_test and result == 0:
            for key, size in [("simple", 5), ("large", (16 << 20) + 1), ("moved", 6), ("Folder/copy", 5)]:
                args = dict(Bucket="mountly-test", Key="metadata/" + key)
                head = s3.head_object(**args)
                tags = {v["Key"]: v["Value"] for v in s3.get_object_tagging(**args)["TagSet"]}
                if (head["ContentLength"] != size or any(head.get(k) != v for k,v in attributes.items())
                        or tags != {"key": "first value", "project": "mountly"}):
                    result = 1
                    print("FAIL S3 metadata", key, {k:head.get(k) for k in attributes}, tags)
                else:
                    print("PASS S3 metadata", key)
        raise SystemExit(result)


if __name__ == "__main__":
    from test_resources import watching

    with watching():
        asyncio.run(main())
