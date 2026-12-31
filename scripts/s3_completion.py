"""Live S3 publication while a peer writes during the final multipart request."""

from collections import Counter
import os
from pathlib import Path
import subprocess
import tempfile
from urllib.parse import parse_qs, unquote, urlsplit

from docker_faults import interruptions
from vault_fixture import check

BUCKET = "mountly-test"
BEFORE = b"original"
OTHER = b"client-two"
PART = 8 << 20
MINE = b"M" * (2 * PART + 37)
CASES = ("new-clean", "edit-clean", "new-race", "edit-race", "new-lost", "edit-lost",
         "new-part", "edit-part", "new-after", "edit-after")


class Audit:
    request_limit = PART

    def __init__(self, peer, cases, initial):
        self.peer = peer
        self.initial = initial
        self.calls = {name: Counter() for name in cases}
        self.errors = []

    def operation(self, uri):
        url = urlsplit(uri)
        prefix = f"/{BUCKET}/{self.peer.prefix}/"
        key = unquote(url.path)
        check(key.startswith(prefix) and key.endswith(".dat"), "Unexpected key")
        name = key[len(prefix):-4]
        check(name in self.calls, "Unknown case")
        return name, parse_qs(url.query, keep_blank_values=True)

    def allow(self, method, uri, headers, body):
        try:
            if method in ("GET", "HEAD"):
                return True
            name, query = self.operation(uri)
            calls = self.calls[name]
            path = name + ".dat"
            if method == "POST" and set(query) == {"uploads"}:
                calls["start"] += 1
                check(calls["start"] == 1, "Repeated initiation")
            elif method == "PUT" and set(query) == {"partNumber", "uploadId"}:
                n = int(query["partNumber"][0])
                calls["part"] += 1
                check(calls["part"] == n and 1 <= n <= 3, "Unexpected part order or retry")
                check(body == MINE[(n - 1) * PART:n * PART], "Incorrect part")
            elif method == "POST" and set(query) == {"uploadId"}:
                calls["complete"] += 1
                check(calls["part"] == 3 and calls["complete"] == 1, "Repeated or premature completion")
                if name.startswith("new-"):
                    check(headers.get("If-None-Match") == "*", "Creation must be conditional")
                else:
                    check(headers.get("If-Match") == self.initial[name], "Wrong update validator")
                if name.endswith("-race"):
                    self.peer.write(path, OTHER)
                    calls["peer"] += 1
            elif method == "DELETE" and set(query) == {"uploadId"}:
                calls["abort"] += 1
                check(calls["abort"] == 1, "Repeated abort")
            else:
                raise AssertionError("Unexpected mutation")
            return True
        except BaseException as error:
            self.errors.append(error)
            return False

    def hide(self, method, uri, status, length):
        if method not in ("PUT", "POST"):
            return False
        try:
            name, query = self.operation(uri)
            calls = self.calls[name]
            if method == "POST" and "uploadId" in query:
                calls["reply"] = status
                if name.endswith("-lost") and 200 <= status < 300:
                    calls["lost"] += 1
                    return True
                if name.endswith("-after") and 200 <= status < 300:
                    self.peer.write(name + ".dat", OTHER)
                    calls["peer"] += 1
            if (method == "PUT" and query.get("partNumber") == ["2"]
                    and name.endswith("-part") and 200 <= status < 300):
                calls["lost"] += 1
                return True
            return False
        except BaseException as error:
            self.errors.append(error)
            return True


def exercise(peer, cases=CASES):
    s3 = peer.store
    s3.put_bucket_versioning(Bucket=BUCKET, VersioningConfiguration={"Status": "Enabled"})
    initial = {}
    for name in cases:
        if name.startswith("edit-"):
            initial[name] = s3.put_object(
                Bucket=BUCKET, Key=f"{peer.prefix}/{name}.dat", Body=BEFORE)["ETag"]
    audit = Audit(peer, cases, initial)
    with tempfile.TemporaryDirectory(prefix="mountly-completion-") as directory:
        root = Path(directory).resolve()
        with interruptions(peer, audit=audit) as port:
            env = dict(os.environ, MOUNTLY_COMPLETION_PORT=str(port), MOUNTLY_COMPLETION_ROOT=str(root),
                       MOUNTLY_COMPLETION_CASES=",".join(cases), MOUNTLY_COMPLETION_PREFIX=peer.prefix)
            cmd = ["swift", "test", "--skip-build", "--filter", "s3CompletionLab"]
            if env.get("MOUNTLY_THREAD_SANITIZER") == "1":
                cmd += ["--scratch-path", ".build/tsan-rc", "--sanitize=thread"]
            result = subprocess.run(cmd, env=env, timeout=160)
        check(not audit.errors, str(audit.errors))
        for name, calls in audit.calls.items():
            key = f"{peer.prefix}/{name}.dat"
            history = s3.list_object_versions(Bucket=BUCKET, Prefix=key)
            check(not history.get("DeleteMarkers") and not history.get("IsTruncated"), "Unexpected deletion")
            actual = []
            for revision in history.get("Versions", []):
                args = dict(Bucket=BUCKET, Key=key, VersionId=revision["VersionId"])
                actual.append(s3.get_object(**args)["Body"].read())
            expected = [BEFORE] if name.startswith("edit-") else []
            if not name.endswith(("-race", "-part")):
                expected.append(MINE)
            if name.endswith(("-race", "-after")):
                expected.append(OTHER)
            print("CHECK", name, "statuses", dict(calls), "stored lengths",
                  [len(body) for body in actual], flush=True)

            check(Counter(actual) == Counter(expected), "Incorrect server revisions in " + name)
            if expected:
                check(peer.read(name + ".dat") == expected[-1], "Incorrect latest bytes in " + name)
            check(calls["start"] == 1 and calls["complete"] == int(not name.endswith("-part")),
                  "Incorrect submission count")
            check(calls["lost"] == int(name.endswith(("-lost", "-part"))), "Missing interruption")
            check(calls["peer"] == int(name.endswith(("-race", "-after"))), "Missing peer")
            output = root / (name + ".dat")
            if name.endswith("-clean"):
                check(not output.exists(), "Unexpected recovery")
            else:
                check(output.read_bytes() == MINE, "Missing or incorrect local recovery")
            print("PASS completion", name, flush=True)
        result.check_returncode()
        unfinished = s3.list_multipart_uploads(Bucket=BUCKET, Prefix=peer.prefix + "/")
        check(not unfinished.get("Uploads"), "Leaked parts")
        print("PASS all live versions, pending bytes and unfinished uploads", flush=True)


if __name__ == "__main__":
    import boto3
    from docker_lab import Lab, Remote

    lab = Lab()
    with lab.network():
        client = Remote(lab, "S3")
        s3 = boto3.client(
            "s3", endpoint_url=f"http://127.0.0.1:{client.port}",
            aws_access_key_id="fixture", aws_secret_access_key="test-only", region_name="us-east-1")
        try:
            client.store = s3
            exercise(client)
        finally:
            s3.close()
