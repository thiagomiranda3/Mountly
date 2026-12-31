"""Renew real MinIO STS sessions during reads and multipart uploads on loopback."""
import asyncio
from collections import Counter
from datetime import datetime, timezone
import hashlib
import http.client
from http.server import BaseHTTPRequestHandler
from loopback_server import ThreadingHTTPServer
import json
import os
import select
import threading
from urllib.parse import parse_qs, urlsplit

import boto3

BUCKET = "mountly-test"
ROOT = "sts-lab/"
SIZE = (16 << 20) + 397
CASES = {"read-renew", "read-late", "write-renew", "write-late", "uncertain"}


class ReplayCheck(BaseHTTPRequestHandler):
    """Relay only to this process's disposable server. Never log request headers."""
    def log_message(self, *args):
        pass

    def forward(self):
        route = urlsplit(self.path)
        prefix = f"/{BUCKET}/"
        if not route.path.startswith(prefix) or route.netloc or self.headers.get("Transfer-Encoding"):
            self.send_error(400)
            return
        length = int(self.headers.get("Content-Length", "0"))
        if not 0 <= length <= 8 << 20:
            self.send_error(400)
            return
        body = self.rfile.read(length)
        name = route.path.rsplit("/", 1)[-1].removesuffix(".bin")
        query = parse_qs(route.query, keep_blank_values=True)
        part = int(query.get("partNumber", [0])[0])
        complete = self.command == "POST" and "uploadId" in query
        second = self.headers.get("Range", "").startswith("bytes=2097152-")
        event = "complete" if complete else f"part{part}" if part else "second" if second else self.command
        with self.server.lock:
            key = (name, event)
            self.server.requests[key] += 1
            index = self.server.requests[key]
        delayed = (name == "write-late" and part == 2) or (name == "read-late" and second)
        if complete and index > 1:
            self.send_error(409)
            return
        if delayed and index == 1 and not self.server.real:
            with self.server.lock:
                self.server.denied.add(name)
            self.send_error(403)
            return
        conn = http.client.HTTPConnection("127.0.0.1", self.server.backend, timeout=20)
        try:
            headers = dict(self.headers.items())
            headers["Connection"] = "close"
            if delayed and index == 1 and body and self.server.real:
                # The server can reject expired authorization immediately
                # after headers. Sending 8 MiB blindly can hit EPIPE before
                # the relay gets to read the actual HTTP rejection.
                conn.putrequest(self.command, self.path, skip_host=True, skip_accept_encoding=True)
                for key, value in headers.items():
                    if key.lower() != "expect":
                        conn.putheader(key, value)
                conn.endheaders()
                for offset in range(0, length, 65536):
                    if select.select([conn.sock], [], [], 1 if offset == 0 else 0.01)[0]:
                        break
                    conn.send(body[offset:offset + 65536])
            else:
                conn.request(self.command, self.path, body or None, headers)
            reply = conn.getresponse()
            payload = reply.read()
            if delayed and index == 1 and reply.status in (400, 401, 403):
                print("STS server refused first expired request", name, reply.status, flush=True)
                with self.server.lock:
                    self.server.denied.add(name)
            if name == "uncertain" and complete and reply.status == 200:
                self.server.closed_reply = True
                self.close_connection = True
                return
            self.send_response_only(reply.status)
            for key, value in reply.getheaders():
                if key.lower() not in ("connection", "content-length", "transfer-encoding"):
                    self.send_header(key, value)
            amount = reply.getheader("Content-Length") if self.command == "HEAD" else len(payload)
            self.send_header("Content-Length", str(amount or 0))
            self.send_header("Connection", "close")
            self.end_headers()
            if payload:
                self.wfile.write(payload)
        finally:
            conn.close()

    do_POST = do_DELETE = do_GET = do_PUT = do_HEAD = forward


def issue(folder, port, seconds):
    # Use the fixture's short-lived identity only. No AWS CLI or user config.
    client = boto3.client(
        "sts", endpoint_url=f"http://127.0.0.1:{port}",
        aws_access_key_id="fixture", aws_secret_access_key="test-only", region_name="us-east-1",
    )
    credentials = client.assume_role(
        RoleArn="arn:aws:iam::123456789012:role/fixture", RoleSessionName="mountly-test",
        DurationSeconds=seconds,
    )["Credentials"]
    expiration = credentials["Expiration"]
    credentials["Version"] = 1
    credentials["Expiration"] = expiration.isoformat()
    name = folder / "next"
    with open(os.open(name, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600), "w") as file:
        json.dump(credentials, file)
    name.replace(folder / "current.json")
    return expiration


def inspect(s3, folder, relay):
    assert relay.denied == {"read-late", "write-late"}, relay.denied
    assert relay.closed_reply
    counts = relay.requests
    assert counts["read-renew", "second"] == 1 and counts["read-late", "second"] == 2
    for name in ["uncertain", "write-renew", "write-late"]:
        assert counts[name, "part1"] == counts[name, "part2"] == 1
        finish = 0 if name == "write-late" else 1
        assert counts[name, "part3"] == counts[name, "complete"] == finish
    versions = s3.list_object_versions(Bucket=BUCKET, Prefix=ROOT)
    assert not versions.get("DeleteMarkers")
    published = {ROOT + name + ".bin" for name in CASES if name != "write-late"}
    assert Counter(v["Key"] for v in versions["Versions"]) == Counter(published)
    for key in published:
        body = s3.get_object(Bucket=BUCKET, Key=key)["Body"]
        expected = 4 << 20 if key.startswith(ROOT + "read") else SIZE
        done = 0
        for block in body.iter_chunks(1 << 20):
            assert block == b"K" * len(block)
            done += len(block)
        assert done == expected
    assert not s3.list_multipart_uploads(Bucket=BUCKET, Prefix=ROOT).get("Uploads")
    records = list((folder / "Journals").glob("*/*/upload.data"))
    assert len(records) == 2
    digest = hashlib.sha256(b"K" * SIZE).digest()
    for record in records:
        assert hashlib.sha256(record.read_bytes()).digest() == digest
    print("PASS one completion per successful key, no replay, no abandoned parts, two exact journals",
          flush=True)


async def run(base, s3, env, port):
    real = env["MOUNTLY_STS_TEST"] == "wait"
    folder = base / "TemporarySessions"
    folder.mkdir(mode=0o700)
    s3.put_bucket_versioning(Bucket=BUCKET, VersioningConfiguration={"Status": "Enabled"})
    for name in ("read-renew", "read-late"):
        s3.put_object(Bucket=BUCKET, Key=ROOT + name + ".bin", Body=b"K" * (4 << 20))
    relay = ThreadingHTTPServer(("127.0.0.1", 0), ReplayCheck)
    relay.backend, relay.real = port, real
    relay.requests, relay.denied = Counter(), set()
    relay.lock, relay.closed_reply = threading.Lock(), False
    threading.Thread(target=relay.serve_forever, daemon=True).start()
    command = ["swift", "test", "--filter", "temporarySessions"]
    if real:
        command += ["--scratch-path", ".build/sts-expiry"]
    options = dict(env, MOUNTLY_STS_ROOT=str(folder), MOUNTLY_STS_PORT=str(relay.server_port))
    child = None
    try:
        end = issue(folder, port, 900)
        print("STS trial", "natural expiration" if real else "simulated clock and HTTP 403",
              "first session expires UTC", end.isoformat(), flush=True)
        child = await asyncio.create_subprocess_exec(*command, env=options)
        for _ in range(900):
            paused = {p.name.removeprefix("paused-") for p in folder.glob("paused-*")}
            if paused == CASES:
                break
            if child.returncode is not None:
                break
            await asyncio.sleep(0.1)
        if paused != CASES:
            print("Missing STS checkpoints:", sorted(CASES - paused), flush=True)
            (folder / "continue").touch()
            await asyncio.wait_for(child.wait(), 70)
            return 1
        print("PASS five STS checkpoints reached, including two partially uploaded objects", flush=True)
        if real:
            delay = (end - datetime.now(timezone.utc)).total_seconds() + 3
            assert 0 < delay < 910
            try:
                await asyncio.wait_for(child.wait(), delay)
                raise AssertionError("Exited before session expired")
            except asyncio.TimeoutError:
                pass
        issue(folder, port, 3600)
        (folder / "continue").touch()
        if await asyncio.wait_for(child.wait(), 70):
            print("STS events:", dict(relay.requests), flush=True)
            return 1
        (folder / "current.json").unlink()
        child = await asyncio.create_subprocess_exec(
            *command, "--skip-build", env=dict(options, MOUNTLY_STS_REOPEN="1"))
        if await asyncio.wait_for(child.wait(), 65):
            return 1
        inspect(s3, folder, relay)
        return 0
    finally:
        (folder / "continue").touch()
        if child and child.returncode is None:
            child.terminate()
            await child.wait()
        relay.shutdown()
        relay.server_close()
