"""Verify S3 batch copies, including mutations accepted before a lost reply."""
from collections import Counter
import os
from pathlib import Path
import subprocess
import tempfile
import time
from urllib.parse import parse_qs, unquote, urlsplit
import uuid

import boto3
from batch_foreground import foreground_read
from docker_faults import interruptions
from docker_lab import Lab, Remote, swift_env
from vault_fixture import check

BUCKET = "mountly-test"
CASES = ("stale", "good", "tamper", "session", "cancel", "zero", "lost", "race", "changed", "wrong", "crash",
         "stop-read", "stop-commit", "stop-tags", "stop-check", "alias")
A, B, C = "A.bin", "B +#.txt", "Café.dat"
DATA = {A: b"Reviewed!" * 4097, B: b"copy bytes", C: b""}
PEER = b"peer bytes"
RESUMED = {"lost": (C,), "cancel": (B, C)}
RECOVERY = ("observe", "resume-session", "resume-race", "resume-stop-tags",
            "resume-lost", "resume-cancel", "continued", "resume-stop-check")


class Audit:
    """Mutate only a disposable key through the second client, never through the relay."""

    def __init__(self, peer):
        self.peer = peer
        self.stage = None
        self.errors = []
        self.traffic = Counter()
        self.events = set()
        self.barrier = None
        self.foreground = None
        self.subfolder = False
        self.directory = ""
        self.tag_reads = 0

    def path(self, uri):
        absolute = unquote(urlsplit(uri).path)
        prefix = f"/{BUCKET}/{self.peer.prefix}/"
        check(absolute.startswith(prefix), "Request outside the test prefix")
        relative = absolute[len(prefix):]
        if self.subfolder and relative.startswith(self.directory):
            # Use the existing wire and replay checks for a copy with no rename.
            return "lost/new-" + relative.removeprefix(self.directory)
        return relative

    def allow(self, method, uri, headers, data):
        try:
            query = parse_qs(urlsplit(uri).query, keep_blank_values=True)
            if method == "GET" and "list-type" in query:
                prefix, = query["prefix"]
                check(prefix.startswith(self.peer.prefix + "/"), "Wrong list root")
                self.traffic[self.stage, "list"] += 1
                return True
            path = self.path(uri)
            stage, name = path.split("/", 1)
            check(stage in CASES and self.stage in (stage, "observe", "resume-" + stage),
                  "Wrong directory")
            continuing = self.stage.startswith("resume-")
            if continuing:
                pending = (C,) if stage in ("lost", "race") else (B, C)
                check(name.removeprefix("new-") in pending, "Previous item touched")
            if method == "HEAD" or (method == "GET" and "tagging" in query):
                self.traffic[self.stage, "metadata"] += 1
                return True
            if method == "GET":
                if self.foreground and name == "Photo-00.jpg":
                    self.foreground.observe_read()
                tags = headers.get_all("If-Match", [])
                check(len(tags) == 1 and tags[0].startswith('"') and tags[0].endswith('"'),
                      "Unpinned read")
                self.traffic[self.stage, "GET", name] += 1
                return True
            if self.subfolder:
                check(unquote(urlsplit(uri).path).startswith(
                    f"/{BUCKET}/{self.peer.prefix}/" + self.directory), "Wrong destination folder")
            if continuing:
                check(name.removeprefix("new-") in RESUMED.get(stage, ()), "Unexpected replay")
            else:
                check(stage == self.stage and stage not in ("tamper", "stale"), "Unapproved write")
            check(name.startswith("new-") and name[4:] in DATA, "Original targeted")
            if method == "POST" and "uploads" in query:
                action = "start"
            elif method == "PUT" and "partNumber" in query:
                action = "part"
                source = unquote(headers.get("x-amz-copy-source", ""))
                check(source == f"/{BUCKET}/{self.peer.prefix}/{stage}/{name[4:]}",
                      "Wrong source")
                check(headers.get("x-amz-copy-source-if-match", "").startswith('"'),
                      "Unpinned source")
                check(not data and query["partNumber"] == ["1"], "Unexpected part body")
            elif method == "DELETE":
                check(set(query) == {"uploadId"} and query["uploadId"][0], "Object deletion")
                action = "abort"
            else:
                check((method == "POST" and "uploadId" in query)
                      or (method == "PUT" and name == "new-" + C and not data), "Unknown write")
                check(headers.get_all("If-None-Match") == ["*"], "Not a create-only request")
                action = "create"
                if stage == "race" and name == "new-" + B:
                    self.peer.write(path, PEER)
                    self.events.add("race")
            self.traffic[self.stage, action, name] += 1
            check(self.traffic[self.stage, action, name] == 1, "Mutation replayed")
            return True
        except Exception as exc:
            self.errors.append(repr(exc))
            return False

    def block(self, method, uri):
        stage = self.stage
        query = parse_qs(urlsplit(uri).query, keep_blank_values=True)
        if not stage.startswith("stop-") or stage in self.events or "list-type" in query:
            return
        path = self.path(uri)
        destination = f"{stage}/new-{A}"
        if stage == "stop-read":
            block = method == "GET" and path == destination and not query
        elif stage == "stop-commit":
            block = method == "POST" and path == destination and "uploadId" in query
        elif method == "GET" and path == f"{stage}/{A}" and "tagging" in query:
            self.tag_reads += 1
            block = self.tag_reads == {"stop-tags": 1, "stop-check": 2}[stage]
        else:
            return
        if not block:
            return
        self.events.add(stage)
        (self.barrier / (stage + ".ready")).touch()
        deadline = time.monotonic() + 8
        while not (self.barrier / (stage + ".release")).exists():
            if time.monotonic() > deadline:
                self.errors.append("Client did not release " + stage)
                return
            time.sleep(0.01)

    def hide(self, method, uri, status, length):
        if 200 <= status < 300:
            self.block(method, uri)
            if self.stage == "alias" and method == "PUT" and self.path(uri) == "alias/new-" + C:
                # On case-insensitive APFS the local MinIO fixture can merge
                # paths that differ only in case. Require distinct SDK keys.
                self.peer.write("ＡＬＩＡＳ/other", PEER)
                self.events.add("alias")
            if (self.foreground and method == "POST" and "uploadId=" in uri
                    and self.path(uri) == "lost/new-" + A):
                self.foreground.hold()
        if (method == "POST" and "uploadId=" in uri and 200 <= status < 300
                and self.path(uri).endswith("/new-" + B)):
            if self.stage == "lost":
                self.events.add("lost")
                return True
            if self.stage == "changed":
                try:
                    self.peer.write("changed/" + B, PEER)
                    self.events.add("changed")
                except Exception as exc:
                    self.errors.append(repr(exc))
                    return True
        return False

    def transform(self, method, uri, status, result):
        if (self.stage == "zero" and method == "GET" and not urlsplit(uri).query
                and status == 200 and self.path(uri) == "zero/" + C and not result
                and self.traffic["zero", "GET", C] == 2):
            self.events.add("zero")
            return b"unexpected"
        return result

    def deliver(self, method, uri, result, wire):
        if method != "GET" or urlsplit(uri).query or not result:
            return False
        name = self.path(uri).split("/", 1)[1]
        if ((self.stage == "tamper" and name == A and self.traffic["tamper", "GET", A] == 2)
                or (self.stage == "resume-stop-tags" and name == B)
                or (self.stage == "wrong" and name == "new-" + B)):
            self.events.add(self.stage)
            wire.write(bytes([result[0] ^ 1]) + result[1:])
            return True
        return False


def interface(peer, language):
    """Use the app's S3 network volume. A second confirmation must be ignored."""
    check(language in ("pt-BR", "en"), "Invalid interface language")
    store = peer.store
    prefix = f"{peer.prefix}/lost/"
    names = list(DATA) + [f"Photo-{i:02}.jpg" for i in range(67)]
    for i, name in enumerate(names):
        store.put_object(Bucket=BUCKET, Key=prefix + name, Body=bytes([i]) * 128_000)
    audit = Audit(peer)
    audit.stage = "lost"
    audit.subfolder = os.getenv("MOUNTLY_BATCH_FOLDER_UI") == "1"
    if audit.subfolder:
        # The two languages exercise the two Unicode spellings on the wire.
        audit.directory = "lost/Revisa\u0303o + #1/" if language == "en" else "lost/Revisão + #1/"
        peer.write(audit.directory + "keep", b"untouched")
    with foreground_read() as barrier, interruptions(peer, audit=audit) as port:
        audit.foreground = barrier
        env = dict(os.environ, MOUNTLY_RENAME_UI_PORT=str(port),
                   MOUNTLY_BATCH_FOREGROUND=str(barrier.folder),
                   MOUNTLY_DUPLICATE_UI_PREFIX=peer.prefix)
        subprocess.run(["scripts/smoke.sh", language], env=env, timeout=360, check=True)
    check(audit.events == {"lost"} and not audit.errors, audit.errors)
    for i, name in enumerate(names[:3]):
        check(peer.read("lost/" + name) == bytes([i]) * 128_000, "Original missing")
        target = audit.directory if audit.subfolder else "lost/new-"
        check(peer.read(target + name) == bytes([i]) * 128_000, "Bad copy")
        check(audit.traffic["lost", "create", "new-" + name] == 1, "Duplicate publication")
    results = store.list_objects_v2(Bucket=BUCKET, Prefix=prefix)
    check(results["KeyCount"] == 73 + int(audit.subfolder) and not results["IsTruncated"],
          "Unexpected writes")
    if audit.subfolder:
        check(peer.read(audit.directory + "keep") == b"untouched", "Sibling changed")
        keys = {item["Key"] for item in results["Contents"]}
        check(all(f"{peer.prefix}/{audit.directory}{name}" in keys for name in names[:3]),
              "Unexpected destination spelling")
    print("PASS mounted S3 duplicate workflow", language, "one lost response, resumed only the third row")


def exercise(peer):
    store = boto3.client("s3", endpoint_url=f"http://127.0.0.1:{peer.port}",
                         aws_access_key_id="fixture", aws_secret_access_key="test-only",
                         region_name="us-east-1")
    expected = {}
    attrs = {"fixture": "S3-batch"}
    for stage in CASES:
        for name, body in DATA.items():
            key = f"{peer.prefix}/{stage}/{name}"
            store.put_object(Bucket=BUCKET, Key=key, Body=body, Metadata=attrs,
                             ContentType="application/octet-stream")
            expected[key] = body
    audit = Audit(peer)
    with tempfile.TemporaryDirectory(prefix="mountly-alpine-duplicates-") as path:
        with interruptions(peer, audit=audit) as port:
            env = swift_env(peer, Path(path), port)
            env["MOUNTLY_DUPLICATE_ID"] = str(uuid.uuid4())
            command = ["swift", "test", "--skip-build", "--filter", "s3DuplicateLab"]
            if os.getenv("MOUNTLY_THREAD_SANITIZER") == "1":
                command += ["--scratch-path", ".build/tsan-rc", "--sanitize=thread"]
            for stage in CASES + RECOVERY:
                if stage in ("resume-session", "resume-race"):
                    path = "session/new-" + C if stage == "resume-session" else "race/" + C
                    peer.write(path, PEER)
                    expected[peer.prefix + "/" + path] = PEER
                audit.stage = stage
                audit.barrier = Path(path)
                audit.tag_reads = 0
                run = subprocess.run(command, env=dict(env, MOUNTLY_DUPLICATE_SCENARIO=stage),
                                     timeout=120, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
                output = run.stdout.decode(errors="replace")
                print(stage, output[-1300:], flush=True)
                check(not audit.errors, audit.errors)
                if stage == "crash":
                    check(run.returncode != 0
                          and audit.traffic[stage, "GET", "new-" + A] == 1,
                          "Missing controlled interruption")
                else:
                    run.check_returncode()
                    check("PASS S3 duplicate" in output or (stage == "stale" and "passed after" in output),
                          "Test did not execute")
                counts = {k[1:]: v for k, v in audit.traffic.items() if k[0] == stage}
                print("TRAFFIC", stage, counts, flush=True)

    check(audit.events == {"lost", "tamper", "race", "changed", "wrong", "zero",
                           "stop-read", "stop-commit", "stop-tags", "stop-check",
                           "resume-stop-tags", "alias"}, "Missing faults")
    expected[f"{peer.prefix}/ＡＬＩＡＳ/other"] = PEER
    check(not any(k[0] == "continued" for k in audit.traffic), "Retired receipt contacted S3")
    for stage, names in RESUMED.items():
        for name in names:
            check(audit.traffic["resume-" + stage, "create", "new-" + name] == 1,
                  "Expected a single conditional copy of the remaining item")
            expected[f"{peer.prefix}/{stage}/new-{name}"] = DATA[name]
    for stage in ("stop-tags", "stop-check", "stop-commit", "stop-read"):
        check(audit.traffic[stage, "abort", "new-" + A] == int(stage == "stop-check"),
              "Expected an abort only for the open multipart upload")
    # Every final copy proof must include the exact parent, once per file.
    check(audit.traffic["good", "list"] == 23, "Missing or redundant folder listing")
    for name in DATA:
        check(audit.traffic["good", "GET", name] == 3 and
              audit.traffic["good", "GET", "new-" + name] == 1, "Missing or redundant proof")
    for stage in CASES:
        copied = [] if stage in ("stale", "tamper", "stop-tags", "stop-check") else [A]
        if stage in ("good", "lost", "changed", "wrong", "zero", "alias"):
            copied.append(B)
        if stage in ("good", "alias"):
            copied.append(C)
        prefix = f"{peer.prefix}/{stage}/"
        for name in copied:
            expected[prefix + "new-" + name] = DATA[name]
        if stage == "changed":
            expected[prefix + B] = PEER
        if stage == "race":
            expected[prefix + "new-" + B] = PEER
        for name in DATA:
            count = int(name in copied or (name == B and stage == "race"))
            check(audit.traffic[stage, "create", "new-" + name] == count,
                  f"Wrong number of final writes for {stage} {name}")
    objects = store.list_objects_v2(Bucket=BUCKET, Prefix=peer.prefix + "/")
    check(not objects["IsTruncated"] and {x["Key"] for x in objects["Contents"]} == set(expected),
          "Unexpected object or missing file")
    for key, body in expected.items():
        response = store.get_object(Bucket=BUCKET, Key=key)
        check(response["Body"].read() == body, f"Wrong data in {key}")
        if body != PEER:
            check(response["Metadata"] == attrs, f"Metadata changed for {key}")
    pending = store.list_multipart_uploads(Bucket=BUCKET, Prefix=peer.prefix + "/")
    check(not pending.get("Uploads"), "Orphan multipart")
    if isinstance(peer, Remote):
        for name in DATA:
            check(peer.read("good/new-" + name) == DATA[name], "Linux read differs")
    print("PASS S3 duplicate batch, conditional writes, peer bytes, metadata and no replay",
          len(expected), flush=True)


if __name__ == "__main__":
    lab = Lab()
    with lab.network():
        exercise(Remote(lab, "S3"))
