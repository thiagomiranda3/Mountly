"""Multipart vault publication, two clients and version accounting on disposable S3."""
from collections import defaultdict
import hashlib
import os
from pathlib import Path
import secrets
import subprocess
import tempfile
import time
from urllib.parse import parse_qs, unquote, urlsplit
import uuid
from xml.etree import ElementTree

import boto3
from docker_faults import interruptions
from docker_lab import ALPINE, DOCKER, Lab, Remote, limits, swift_env
from vault_fixture import check
from verify_vault import verify_id

BUCKET = "mountly-test"
CHUNK = 8 << 20
PEER = b"Independent writer during completion"
# Parts attempted, completion requests, abort attempts and ordinary (receipt) PUTs.
EXPECTED = {
    "valid": (3, 1, 0, 1),
    "cut": (2, 0, 1, 0),
    "lostPart": (2, 0, 1, 0),
    "sleep": (1, 0, 1, 0),
    "race": (3, 1, 1, 0),
    "failure": (3, 1, 1, 0),
    "lostCommit": (3, 1, 1, 0),
    "exit": (1, 0, 0, 0),
}


def checksum(source):
    with source.open("rb") as f:
        digest = hashlib.sha256()
        while block := f.read(256 << 10):
            digest.update(block)
        return digest.digest()


class Protocol:
    """No real credentials, arbitrary paths or unscoped DELETE operations."""
    request_limit = CHUNK

    def __init__(self, peer, base):
        self.peer, self.base = peer, base
        self.stage = "build"
        self.errors = []
        self.counts = defaultdict(lambda: [0, 0, 0, 0])
        self.started = set()
        self.sessions = {}
        self.lookups = set()
        self.exact = set()
        self.inspected = set()
        self.detail_reads = 0
        self.reads = defaultdict(int)
        self.pinned = {}
        self.starts = defaultdict(list)
        self.hidden = set()
        self.injected = set()
        self.codes = {}
        self.large = self.receipt = None

    def identify(self, uri):
        target = urlsplit(uri)
        root = "/" + BUCKET + "/" + self.peer.prefix + "/"
        key = unquote(target.path)
        check(key.startswith(root), "Outside multipart fixture")
        relative = key[len(root):]
        prefix, child = relative.split("/", 1)
        names = [p.stem for p in self.base.glob("*.prefix") if p.read_text() == prefix]
        check(len(names) == 1 and names[0] in EXPECTED, "Unknown multipart prefix")
        return names[0], relative, child, parse_qs(target.query, keep_blank_values=True)

    def allow(self, method, uri, headers, data):
        try:
            if method in ("GET", "HEAD"):
                query = parse_qs(urlsplit(uri).query, keep_blank_values=True)
                if method == "GET" and "uploads" in query:
                    check(self.stage in ("inspect", "peers"), "Unrequested multipart listing")
                    prefix, key = query["prefix"][0].split("/", 1)
                    check(prefix == self.peer.prefix and query["prefix"] == [prefix + "/" + key],
                          "Multipart query left its mount")
                    scenario, name = key.split("/", 1)
                    check(name == self.large.name and scenario not in self.lookups,
                          "Expected a single query for the exact first key without a receipt")
                    self.lookups.add(scenario)
                    return True
                if method == "GET" and "uploadId" in query:
                    name, _, child, _ = self.identify(uri)
                    check(name == "exit" and child == self.large.name and len(query["uploadId"]) == 1,
                          "Wrong parts lookup target")
                    token = query["uploadId"][0]
                    if self.stage == "peers":
                        check(token in self.exact and token not in self.inspected, "Unknown or repeated ID")
                        self.inspected.add(token)
                    else:
                        check(self.stage == "inspect" and token == self.sessions[name], "Unexpected lookup")
                        self.detail_reads += 1
                    return True
                if method == "GET" and "list-type=" not in uri:
                    _, _, child, _ = self.identify(uri)
                    tags = headers.get_all("If-Match", [])
                    check(len(tags) == 1 and tags[0].startswith('"'), "Unpinned multipart read")
                    if self.stage.startswith("read-") and child == self.large.name:
                        check(self.pinned.setdefault(self.stage, tags) == tags, "Validator changed")
                        first = headers.get("Range", "bytes=0-").partition("=")[2].partition("-")[0]
                        self.starts[self.stage].append(int(first))
                return True
            name, key, child, query = self.identify(uri)
            check(self.stage == ("exit" if name == "exit" else "send"), "Unexpected mutation")
            counts = self.counts[name]
            if method == "PUT" and not query:
                check(name == "valid" and child == self.receipt.name and data == self.receipt.read_bytes(),
                      "Premature or incorrect receipt")
                check(headers.get_all("If-None-Match") == ["*"], "Unconditional receipt")
                counts[3] += 1
                check(counts[3] == 1, "Repeated receipt")
                return True
            check(child == self.large.name, "Multipart target differs from the sealed copy")
            if method == "POST" and query == {"uploads": [""]}:
                check(name not in self.started and not data, "Repeated multipart start")
                self.started.add(name)
                return True
            check(name in self.started, "No multipart initiation")
            ids = query.get("uploadId", [])
            check(len(ids) == 1 and ids[0] and ids[0] == self.sessions.setdefault(name, ids[0]),
                  "Upload ID changed")
            if method == "PUT" and set(query) == {"partNumber", "uploadId"}:
                counts[0] += 1
                index = counts[0]
                check(index <= EXPECTED[name][0] and query["partNumber"] == [str(index)], "Repeated part")
                with self.large.open("rb") as f:
                    f.seek((index - 1) * CHUNK)
                    check(data and f.read(CHUNK) == data, "Wrong multipart bytes")
                return True
            check(set(query) == {"uploadId"}, "Unexpected multipart fields")
            if method == "DELETE":
                counts[2] += 1
                check(not data and counts[2] <= EXPECTED[name][2], "Unexpected abort")
                return True
            check(method == "POST" and counts[0] == 3 and counts[1] == 0, "Unexpected finish")
            counts[1] += 1
            check(headers.get_all("If-None-Match") == ["*"], "Unconditional multipart finish")
            xml = ElementTree.fromstring(data)
            check(xml.tag == "CompleteMultipartUpload" and
                  [part.findtext("PartNumber") for part in xml] == ["1", "2", "3"] and
                  all(part.findtext("ETag") for part in xml), "Unexpected commit manifest")
            if name == "race":
                self.peer.write(key, PEER)
                self.injected.add(name)
            return True
        except Exception as error:
            self.errors.append(str(error))
            return False

    def deliver(self, method, uri, result, wire):
        # The relay is a separate process from Mountly. Keep the original
        # length and ETag, including for a deliberately torn or altered body.
        if method != "GET" or not self.stage.startswith("read-") or "list-type=" in uri:
            return False
        try:
            name, _, child, _ = self.identify(uri)
            check(name == "valid" and child in (self.large.name, self.receipt.name),
                  "Download left the approved tree")
            part = "large" if child == self.large.name else "receipt"
            key = (self.stage, part)
            self.reads[key] += 1
            check(self.reads[key] <= 4, "Repeated payload request")
            if part != "large":
                return False
            if self.stage in ("read-resume", "read-mixed") and self.reads[key] == 1:
                wire.write(result[:CHUNK // 2])
                return True
            if self.stage in ("read-wrong", "read-mixed"):
                middle = len(result) // 2
                wire.write(result[:middle] + bytes([result[middle] ^ 1]) + result[middle + 1:])
                return True
            if self.stage == "read-short":
                wire.write(result[:min(len(result) // 2, CHUNK // 2)])
                return True
            if self.stage == "read-pause" and self.reads[key] == 1:
                wire.write(result[:CHUNK // 2])
                wire.flush()
                time.sleep(0.35)
                wire.write(result[CHUNK // 2:])
                return True
        except (BrokenPipeError, ConnectionResetError):
            return True
        except Exception as error:
            self.errors.append(str(error))
            return True
        return False

    def simulate(self, method, uri):
        if method in ("GET", "HEAD"):
            return None
        name, _, _, query = self.identify(uri)
        if name == "cut" and query.get("partNumber") == ["2"]:
            self.injected.add(name)
            return "cut"
        if name == "failure" and method == "POST" and "uploadId" in query:
            self.injected.add(name)
            return "embedded"
        return None

    def hide(self, method, uri, status, _):
        if method in ("GET", "HEAD"):
            return False
        name, _, _, query = self.identify(uri)
        if method == "POST" and "uploadId" in query:
            self.codes[name] = status
        if status // 100 == 2 and (
            (name == "lostPart" and query.get("partNumber") == ["2"]) or
            (name == "lostCommit" and method == "POST" and "uploadId" in query)
        ):
            self.hidden.add(name)
            return True
        return False

    def verify(self, store, before):
        check(not self.errors, self.errors)
        check(self.started == set(EXPECTED), self.started)
        paths = {(self.base / (name + ".prefix")).read_text() for name in EXPECTED if name != "valid"}
        check(self.lookups == paths and self.detail_reads == 1, "Unexpected multipart query or replay")
        print("PASS seven exact lookups and one read of part metadata", flush=True)
        counts = {k: tuple(v) for k, v in self.counts.items()}
        check(counts == EXPECTED, counts)
        check(self.injected == {"cut", "race", "failure"}, self.injected)
        check(self.hidden == {"lostPart", "lostCommit"}, self.hidden)
        check(self.codes["valid"] == 200 and self.codes["lostCommit"] == 200 and
              self.codes["race"] in (409, 412), self.codes)

        def key(scenario, item):
            prefix = (self.base / (scenario + ".prefix")).read_text()
            return f"{self.peer.prefix}/{prefix}/{item.name}"

        expected = {
            self.peer.prefix + "/keep": hashlib.sha256(b"Unrelated").digest(),
            key("valid", self.large): before[self.large.name],
            key("valid", self.receipt): before[self.receipt.name],
            key("lostCommit", self.large): before[self.large.name],
            key("race", self.large): hashlib.sha256(PEER).digest(),
        }
        total = 0
        for page in store.get_paginator("list_object_versions").paginate(
                Bucket=BUCKET, Prefix=self.peer.prefix + "/"):
            check(not page.get("DeleteMarkers"), "Data was deleted")
            for version in page.get("Versions", []):
                total += 1
                which = version["Key"]
                check(which in expected and version["IsLatest"] and version["VersionId"] != "null",
                      "Extra, missing or overwritten version")
                body = store.get_object(Bucket=BUCKET, Key=which, VersionId=version["VersionId"])["Body"]
                digest = hashlib.sha256()
                try:
                    for data in body.iter_chunks(256 << 10):
                        digest.update(data)
                finally:
                    body.close()
                check(digest.digest() == expected.pop(which), "Wrong version content")
        check(not expected and total == 5, "Missing publication")
        print("PASS four published versions, unchanged sibling, competing writer retained, no delete markers", flush=True)
        # Some compatible servers list an unfinished upload only with
        # the exact object key, even for a prefix that contains it.
        folder = store.list_multipart_uploads(Bucket=BUCKET, Prefix=self.peer.prefix + "/")
        check(not folder.get("IsTruncated"), "Incomplete folder response")
        sessions = set()
        for scenario in EXPECTED:
            target = key(scenario, self.large)
            uploads = store.list_multipart_uploads(Bucket=BUCKET, Prefix=target)
            check(not uploads.get("IsTruncated"), "Unknown incomplete uploads")
            for upload in uploads.get("Uploads", []):
                check(upload["Key"] == target, "Unexpected upload target")
                sessions.add((target, upload["UploadId"]))
        from_folder = {(u["Key"], u["UploadId"]) for u in folder.get("Uploads", [])}
        check(from_folder <= sessions, "Unknown pending upload")
        print("PENDING folder", len(from_folder), "exact", len(sessions), flush=True)
        check(sessions == {(key("exit", self.large), self.sessions["exit"])},
              f"Unexpected number of incomplete uploads: {len(sessions)}")
        parts = store.list_parts(Bucket=BUCKET, Key=key("exit", self.large),
                                 UploadId=self.sessions["exit"])
        check(not parts.get("IsTruncated") and
              [(p["PartNumber"], p["Size"]) for p in parts["Parts"]] == [(1, CHUNK)],
              "Wrong orphaned parts")
        print("PASS eight multipart cases, no replay, only the stopped process left an unfinished upload",
              self.codes, flush=True)


def linux_check(remote, base, expected):
    """Read the complete encrypted copy directly with the independent Linux client."""
    script = r"""
        umask 077
        token="$(rclone --config /dev/null obscure -)"
        printf '[read]\ntype = crypt\nremote = %s\npassword = %s\n' "$1" "$token" >read.conf
        unset token
        shift
        rclone --config read.conf --retries 1 --low-level-retries 1 "$@" \
            hashsum sha256 --download read:input.bin
    """
    path = remote.root + "/" + (base / "valid.prefix").read_text()
    run = subprocess.run(
        [*DOCKER, "run", "-i", *limits(), "--network", remote.lab.name, "--label", remote.lab.label,
         "--entrypoint", "/bin/sh", ALPINE, "-ec", script, "independent", path, *remote.args],
        input=(base / "held-secret").read_bytes(), stdout=subprocess.PIPE, timeout=120, check=True)
    check(run.stdout.decode().strip().split() == [expected.hex(), "input.bin"],
          "Independent Linux plaintext verification failed")
    print("PASS independent decryption of multipart file by Linux", flush=True)


def exercise(peer):
    store = (boto3.client("s3", endpoint_url=f"http://127.0.0.1:{peer.port}",
                          aws_access_key_id="fixture", aws_secret_access_key="test-only",
                          region_name="us-east-1") if isinstance(peer, Remote) else peer.store)
    store.put_bucket_versioning(Bucket=BUCKET, VersioningConfiguration={"Status": "Enabled"})
    check(store.get_bucket_versioning(Bucket=BUCKET)["Status"] == "Enabled", "Need versioning")
    # The configured base must already exist. Its sibling is also a canary.
    peer.write("keep", b"Unrelated")
    with tempfile.TemporaryDirectory(prefix="mountly-alpine-vault-parts-") as directory:
        base = Path(directory).resolve()
        (base / "secret").write_bytes(secrets.token_urlsafe(32).encode())
        source = base / "input.bin"
        with source.open("xb") as out:
            for _ in range(16):
                out.write(os.urandom(1 << 20))
            out.write(b"multipart")
        original = checksum(source)
        audit = Protocol(peer, base)
        with interruptions(peer, audit=audit) as port:
            env = swift_env(peer, base, port)
            env["MOUNTLY_VAULT_S3_ID"] = str(uuid.uuid4())
            env["MOUNTLY_RCLONE"] = str(Path(env.get("MOUNTLY_RCLONE", ".build/tools/rclone")).resolve(strict=True))
            env.pop("MOUNTLY_VAULT_PARTS", None)

            def test(phase):
                audit.stage = phase
                result = subprocess.run(["swift", "test", "--skip-build", "--filter", "s3VaultPartsFixture"],
                                        env=dict(env, MOUNTLY_VAULT_PARTS_STAGE=phase), timeout=300,
                                        stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
                print(result.stdout.decode(errors="replace")[-2200:], flush=True)
                check(not audit.errors, audit.errors)
                if phase == "exit":
                    check(result.returncode and audit.counts["exit"] == [1, 0, 0, 0],
                          "No controlled exit after the first part")
                else:
                    if result.returncode:
                        print("Multipart counts", dict(audit.counts), "complete codes", audit.codes)
                    result.check_returncode()
                    check(b"s3VaultPartsFixture" in result.stdout, "Missing Swift test")

            test("build")
            folder = base / "one"
            audit.large, audit.receipt = sorted(folder.iterdir(), key=lambda p: -p.stat().st_size)
            check(2 * CHUNK < audit.large.stat().st_size < 3 * CHUNK, "Need three parts")
            before = {p.name: checksum(p) for p in folder.iterdir()}
            verify_id(folder, (base / "one.id").read_text())
            test("send")
            test("exit")
            check({p.name: checksum(p) for p in folder.iterdir()} == before, "Vault modified")
            check(checksum(source) == original, "Original modified")
            for item in ("one", "secret", "input.bin"):
                (base / item).rename(base / ("held-" + item))
            env.pop("MOUNTLY_RCLONE", None)
            test("inspect")
            audit.verify(store, before)
            # A second client can have a different live upload under the
            # same key. A similar key may be returned by the prefix query.
            prefix = (base / "exit.prefix").read_text()
            path = f"{peer.prefix}/{prefix}/{audit.large.name}"
            audit.lookups.clear()
            audit.exact.add(audit.sessions["exit"])
            neighbors = []
            for key, size in ((path, 37), (path + "-other", 99)):
                token = store.create_multipart_upload(Bucket=BUCKET, Key=key)["UploadId"]
                store.upload_part(Bucket=BUCKET, Key=key, UploadId=token, PartNumber=1, Body=b"Q" * size)
                neighbors.append((key, token, size))
                if key == path:
                    audit.exact.add(token)
            test("peers")
            check(audit.lookups == {prefix} and audit.inspected == audit.exact, "Missing second client")
            for key, token, size in neighbors + [(path, audit.sessions["exit"], CHUNK)]:
                parts = store.list_parts(Bucket=BUCKET, Key=key, UploadId=token)
                check([p["Size"] for p in parts["Parts"]] == [size], "Pending upload changed")
            print("PASS original, parallel and sibling parts remained unchanged", flush=True)
            for attempt in ("read-short", "read-wrong", "read-pause", "read-resume", "read-mixed", "read-ok"):
                test(attempt)
                content = audit.reads[attempt, "large"]
                receipt = audit.reads[attempt, "receipt"]
                saved = base / attempt
                if attempt in ("read-resume", "read-mixed", "read-short"):
                    starts = [0, CHUNK // 2]
                else:
                    starts = [0, 0] if attempt == "read-pause" else [0]
                check(audit.starts[attempt] == starts and content == len(starts) and receipt <= 1,
                      f"Unexpected retry range {attempt} {audit.starts[attempt]}")
                if attempt in ("read-short", "read-wrong", "read-mixed"):
                    check(not saved.exists(), "Partial or altered data published")
                else:
                    check(receipt == 1,
                          f"Unexpected transfer counts {attempt} {content} {receipt}")
                    check({p.name: checksum(p) for p in saved.iterdir()} == before,
                          "Recovered multipart vault differs")
                    verify_id(saved, (base / "one.id").read_text())
                print("PASS read traffic", attempt, starts, "starting offsets", receipt, "receipt", flush=True)
            check(checksum(base / "held-input.bin") == original, "Local original changed")
            check(not list(base.glob(".Mountly-*.vault.noindex")), "Unexpected residue")
        if isinstance(peer, Remote):
            linux_check(peer, base, original)


if __name__ == "__main__":
    lab = Lab()
    with lab.network():
        exercise(Remote(lab, "S3"))
