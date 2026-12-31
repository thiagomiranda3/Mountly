"""A second client mutates the new key as the S3 source DELETE is in flight."""

from collections import Counter
import os
from pathlib import Path
import subprocess
import tempfile
from urllib.parse import parse_qs, unquote, urlsplit
from uuid import uuid4

from docker_faults import interruptions
from vault_fixture import check

BUCKET = "mountly-test"
ORIGINAL = b"original" * 3000
OTHER = b"other-client-change"
BLOCKED = ("unversioned", "suspended", "config-denied", "history-denied", "version-denied",
           "bad-config", "missing-history")
EMPTY_PROBE = ("empty-missing", "empty-wrong", "empty-weak", "empty-repeated")
CASES = BLOCKED + EMPTY_PROBE + ("race", "clean", "empty", "gone", "lost", "deny", "reset", "before", "after",
         "copy-denied", "source", "damaged", "replaced", "large", "versioned",
         "local-change", "dest-version", "late-tags", "delete-clean", "delete-source", "bad-post", "denied-post", "delete-bad-post")


def replace_identical(peer, path, payload):
    # Recreate a one-part object using the same bytes, headers and ETag.
    # Only the opaque publication version identifies the original copy.
    sdk = peer.store
    key = peer.prefix + "/" + path
    before = sdk.head_object(Bucket=BUCKET, Key=key)
    upload = sdk.create_multipart_upload(Bucket=BUCKET, Key=key, ContentType=before["ContentType"])
    info = dict(Bucket=BUCKET, Key=key, UploadId=upload["UploadId"])
    part = sdk.upload_part(**info, PartNumber=1, Body=payload)
    sdk.complete_multipart_upload(**info, MultipartUpload={
        "Parts": [{"PartNumber": 1, "ETag": part["ETag"]}]})
    after = sdk.head_object(Bucket=BUCKET, Key=key)
    check(before["ETag"] == after["ETag"] and before["VersionId"] != after["VersionId"],
          "Replacement did not recreate the same ETag")


class Audit:
    def __init__(self, peer):
        self.peer = peer
        self.mode = None
        self.calls = Counter()
        self.errors = []

    def allow(self, method, uri, headers, body):
        try:
            query = parse_qs(urlsplit(uri).query, keep_blank_values=True)
            if method == "GET" and "list-type" in query:
                check(query["prefix"][0].startswith(self.peer.prefix + "/"), "Wrong prefix")
                self.calls["LIST"] += 1
                return True
            if method == "GET" and "versioning" in query:
                check(urlsplit(uri).path == f"/{BUCKET}/", "Unexpected bucket")
                self.calls["versioning"] += 1
                if self.mode == "local-change" and self.calls["versioning"] == 2:
                    (path,) = self.local.glob("*/upload.data")
                    check(path.resolve().is_relative_to(self.local.resolve()), "Outside test folder")
                    with path.open("r+b") as copy:
                        check(copy.read() == ORIGINAL, "Incorrect staging bytes")
                        copy.seek(0)
                        copy.write(b"X")
                    self.calls["changed"] += 1
                return self.mode != "config-denied"
            if method == "GET" and "versions" in query:
                check(query["prefix"] == [self.peer.prefix + "/" + self.mode + "/source.bin"], "Wrong history")
                self.calls["history"] += 1
                if self.calls["remove"] and self.mode == "denied-post":
                    return False
                return self.mode != "history-denied"
            prefix = f"/{BUCKET}/{self.peer.prefix}/{self.mode}/"
            key = unquote(urlsplit(uri).path)
            check(key.startswith(prefix), "Unexpected object")
            name = key[len(prefix):]
            check(name in ("source.bin", "new.bin"), "Unexpected key")
            if method == "HEAD" and "versionId" in query:
                self.calls["version"] += 1
                return self.mode != "version-denied"
            if method in ("PUT", "POST", "DELETE"):
                check(self.mode not in BLOCKED, "Mutation without proof of versioning")
            if method == "DELETE" and name == "source.bin":
                check(not query and headers["If-Match"].startswith('"'), "Missing condition")
                self.calls["remove"] += 1
                check(self.calls["remove"] == 1, "Source DELETE repeated")
                target = self.mode + "/new.bin"
                if self.mode in ("race", "gone"):
                    check(self.peer.read(target) == ORIGINAL, "Bad initial copy")
                    if self.mode == "race":
                        self.peer.write(target, OTHER)
                    else:
                        self.peer.store.delete_object(Bucket=BUCKET, Key=self.peer.prefix + "/" + target)
                if self.mode == "late-tags":
                    self.peer.store.put_object_tagging(Bucket=BUCKET, Key=self.peer.prefix + "/" + self.mode + "/source.bin",
                        Tagging={"TagSet":[{"Key":"review", "Value":"preserve"}]})
                    self.calls["retagged"] += 1
                if self.mode in ("source", "delete-source"):
                    self.peer.write(self.mode + "/source.bin", OTHER)
                return self.mode != "deny"
            if method in ("PUT", "POST", "DELETE"):
                check(not self.mode.startswith("delete-"), "Unexpected extra mutation")
                check(self.mode != "no-space", "Write without enough space to retain the source")
                check(name == "new.bin", "Unexpected mutation")
                if self.mode == "copy-denied":
                    return False
            if method == "GET" and not query:
                self.calls["read", name] += 1
            return True
        except BaseException as error:
            self.errors.append(error)
            return False

    def response_fields(self, method, uri, status, fields):
        # A successful GET with no body does not invoke libcurl's writer.
        # Distort only its version evidence, on both sides of a MOVE.
        leaf = "/source.bin" if self.mode in ("empty-missing", "empty-wrong") else "/new.bin"
        if self.mode not in EMPTY_PROBE or method != "GET" or not uri.endswith(leaf) or status != 200:
            return fields
        self.calls["altered"] += 1
        etag, = [v for k, v in fields if k.lower() == "etag"]
        other = [(k, v) for k, v in fields if k.lower() != "etag"]
        if self.mode == "empty-missing":
            return other
        if self.mode == "empty-repeated":
            return fields + [("ETag", etag)]
        return other + [("ETag", '"other"' if self.mode == "empty-wrong" else "W/" + etag)]

    def transform(self, method, uri, status, result):
        if method == "GET" and "versioning=" in uri and self.mode == "bad-config":
            return b"<VersioningConfiguration><Status>Enabled</Status><Status>Suspended</Status></VersioningConfiguration>"
        if method == "GET" and "versions=" in uri and self.calls["remove"] and self.mode.endswith("bad-post"):
            return result.replace(b"<VersionId>", b"<VersionId>unexpected-")
        if method == "GET" and "versions=" in uri and self.mode == "missing-history":
            return b"<ListVersionsResult><IsTruncated>false</IsTruncated></ListVersionsResult>"
        if (method == "GET" and uri.endswith("/new.bin") and self.mode == "damaged"
                and self.calls["remove"] and 200 <= status < 300):
            self.calls["damaged"] += 1
            return b"X" * len(result)
        return result

    def hide(self, method, uri, status, length):
        if method == "POST" and "uploadId=" in uri and self.mode == "dest-version" and 200 <= status < 300:
            try:
                replace_identical(self.peer, self.mode + "/new.bin", ORIGINAL)
                self.calls["recreated"] += 1
            except Exception as exc:
                self.errors.append(repr(exc))
                return True
        if method == "DELETE" and uri.endswith("/source.bin") and self.mode == "replaced":
            self.peer.write("replaced/source.bin", OTHER)
        if method == "DELETE" and uri.endswith("/source.bin") and self.mode == "lost":
            self.calls["hidden"] += 1
            return True
        return False


def capacity(peer):
    from lab_image import LabImage, identity
    root = Path(tempfile.mkdtemp(prefix="mountly-s3-move-")).resolve()
    image = LabImage(root / "Test.dmg", 48, "MountlyMoveTest")
    point = root / "volume"
    with image.attached(point):
        run(peer, ("no-space",), root)
    if point.exists():
        point.rmdir()
    check(identity(image.path) == image.file_id, "Lab image changed before cleanup")
    image.path.unlink()
    root.rmdir()


def exercise(peer, cases=CASES):
    if os.environ.get("MOUNTLY_S3_MOVE_SPACE") == "1":
        capacity(peer)
        return
    with tempfile.TemporaryDirectory(prefix="mountly-s3-move-") as tmp:
        run(peer, cases, Path(tmp))


def run(peer, cases, tmp):
    cmd = ["swift", "test", "--skip-build", "--filter", "s3MoveLaboratory"]
    if os.getenv("MOUNTLY_THREAD_SANITIZER") == "1":
        cmd += ["--scratch-path", ".build/tsan-rc", "--sanitize=thread"]
    audit = Audit(peer)
    with interruptions(peer, audit=audit) as port:
        state = None
        for mode in cases:
            audit.calls.clear()
            audit.mode = mode
            if mode != "unversioned" and state != "Enabled":
                peer.store.put_bucket_versioning(Bucket=BUCKET, VersioningConfiguration={"Status": "Enabled"})
                state = "Enabled"
            payload = (b"" if mode in EMPTY_PROBE + ("empty",) else bytes(range(256)) * 65536 + b"tail"
                       if mode == "large" else ORIGINAL)
            source, target = mode + "/source.bin", mode + "/new.bin"
            peer.write(source, payload)
            if mode == "suspended":
                peer.store.put_bucket_versioning(Bucket=BUCKET, VersioningConfiguration={"Status": "Suspended"})
                state = "Suspended"
            env = dict(os.environ, MOUNTLY_S3_MOVE_PORT=str(port),
                       MOUNTLY_S3_MOVE_ROOT=str(tmp), MOUNTLY_S3_MOVE_PHASE="move",
                       MOUNTLY_S3_MOVE_CASE=mode, MOUNTLY_S3_MOVE_ID=str(uuid4()),
                       MOUNTLY_S3_MOVE_PREFIX=peer.prefix)
            audit.local = tmp / "pending" / env["MOUNTLY_S3_MOVE_ID"].upper()
            stopped = mode in ("before", "after")
            result = subprocess.run(cmd, env=env, timeout=180)
            check(not audit.errors, str(audit.errors))
            if not stopped:
                result.check_returncode()
            if stopped:
                check(result.returncode != 0, "Process was expected to terminate")
                point = "moveSealed" if mode == "before" else "moveDeleted"
                check((tmp / (mode + "-stopped")).read_text() == point, "Did not reach stop point")
            n = audit.calls.copy()
            check(n["remove"] == int(mode not in BLOCKED + EMPTY_PROBE + ("local-change", "dest-version", "before", "copy-denied", "no-space")), (mode, n))
            check(n["changed"] == int(mode == "local-change"), (mode, n))
            check(n["recreated"] == int(mode == "dest-version"), (mode, n))
            if mode == "late-tags":
                key = peer.prefix + "/" + source
                page = peer.store.list_object_versions(Bucket=BUCKET, Prefix=key)
                original, = page["Versions"]
                tags = peer.store.get_object_tagging(Bucket=BUCKET, Key=key, VersionId=original["VersionId"])
                check(n["retagged"] == 1 and tags["TagSet"] == [{"Key":"review", "Value":"preserve"}],
                      "Missing version-specific tag")
            check(n["hidden"] == int(mode == "lost"), (mode, n))
            check(n["damaged"] == int(mode == "damaged"), (mode, n))
            check(n["altered"] == int(mode in EMPTY_PROBE), (mode, n))
            subprocess.run(cmd, env=dict(env, MOUNTLY_S3_MOVE_PHASE="inspect"), check=True, timeout=60)
            check(audit.calls == n, "Reopening recovery contacted the server")
            found = peer.store.list_objects_v2(Bucket=BUCKET, Prefix=peer.prefix + "/" + mode + "/")
            keys = {item["Key"][len(peer.prefix) + 1:] for item in found.get("Contents", [])}
            expected = {}
            if mode in BLOCKED + EMPTY_PROBE + ("local-change", "dest-version", "before", "copy-denied", "deny", "no-space"):
                expected[source] = payload
            if mode in ("source", "delete-source") and source not in keys:
                # Some compatible servers ignore a stale If-Match on DELETE.
                # It must be reported and the hidden write must remain retrievable.
                key = peer.prefix + "/" + source
                history = peer.store.list_object_versions(Bucket=BUCKET, Prefix=key)
                check(len(history["Versions"]) == 2 and history["DeleteMarkers"][0]["IsLatest"], history)
                versions = {peer.store.get_object(Bucket=BUCKET, Key=key, VersionId=v["VersionId"])["Body"].read()
                            for v in history["Versions"]}
                check(versions == {OTHER, payload}, "Missing peer revision")
                print("PASS hidden peer and original both retrievable by version ID", flush=True)
            elif mode in ("source", "replaced", "delete-source"):
                expected[source] = OTHER
            if not mode.startswith("delete-") and mode not in BLOCKED + ("gone", "copy-denied", "no-space"):
                expected[target] = OTHER if mode == "race" else payload
            check(keys == set(expected), (mode, keys))
            for key, body in expected.items():
                check(peer.read(key) == body, key)
            if not mode.startswith("delete-") and mode not in BLOCKED + EMPTY_PROBE + ("clean", "empty", "large", "versioned", "copy-denied", "dest-version", "no-space"):
                saved = b"X" + payload[1:] if mode == "local-change" else payload
                check((Path(tmp) / (mode + "-saved.bin")).read_bytes() == saved, mode)
            print("PASS S3 MOVE", mode, len(payload), "bytes", dict(n), flush=True)


if __name__ == "__main__":
    import boto3
    from docker_lab import Lab, Remote

    lab = Lab()
    with lab.network():
        client = Remote(lab, "S3")
        with_store = boto3.client(
            "s3", endpoint_url=f"http://127.0.0.1:{client.port}",
            aws_access_key_id="fixture", aws_secret_access_key="test-only", region_name="us-east-1")
        try:
            client.store = with_store
            exercise(client)
        finally:
            with_store.close()
