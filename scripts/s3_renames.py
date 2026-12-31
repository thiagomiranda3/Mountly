"""Exercise reviewed S3 renames on a disposable versioned bucket."""
from collections import Counter
import os
from pathlib import Path
import subprocess
import tempfile
from urllib.parse import parse_qs, unquote, urlsplit
from uuid import uuid4

from batch_foreground import foreground_read
from docker_faults import interruptions
from s3_moves import replace_identical
from vault_fixture import check

BUCKET = "mountly-test"
A, B, C = "A.bin", "B +#.txt", "Café.dat"
DATA = {A: b"approved" * 65537, B: b"reviewed bytes", C: b""}
PEER = b"other client"
TARGET = {name: "2026-" + name.rsplit(".", 1)[0] + "-v2." + name.rsplit(".", 1)[1] for name in DATA}
SOURCES = {target: name for name, target in TARGET.items()}


def enable(peer, status="Enabled"):
    peer.store.put_bucket_versioning(Bucket=BUCKET, VersioningConfiguration={"Status": status})


def versions(peer, path):
    key = peer.prefix + "/" + path
    page = peer.store.list_object_versions(Bucket=BUCKET, Prefix=key)
    check(not page["IsTruncated"], "Truncated version history")
    return tuple([row for row in page.get(group, []) if row["Key"] == key]
                 for group in ("Versions", "DeleteMarkers"))


class Audit:
    def __init__(self, peer, mode):
        self.peer = peer
        self.prefix = f"/{BUCKET}/{peer.prefix}/"
        self.mode = mode
        self.calls = Counter()
        self.errors = []
        self.events = set()
        self.foreground = None
        self.root = None

    def tag(self, name):
        key = self.peer.prefix + "/" + self.mode + "/" + name
        self.peer.store.put_object_tagging(Bucket=BUCKET, Key=key,
            Tagging={"TagSet": [{"Key": "review", "Value": "changed"}]})
        self.events.add(self.mode)

    def allow(self, method, uri, headers, body):
        try:
            query = parse_qs(urlsplit(uri).query, keep_blank_values=True)
            key = unquote(urlsplit(uri).path)
            if method == "GET" and "versioning" in query:
                check(key == f"/{BUCKET}/", "Wrong bucket")
                self.calls["versioning"] += 1
                if self.mode == "backup-changed" and self.calls["copy", TARGET[B]] and not self.events:
                    backup, = self.root.glob("receipts/*/*/1/upload.data")
                    check(backup.resolve().is_relative_to(self.root.resolve()), "Backup outside fixture")
                    with backup.open("r+b") as saved:
                        check(saved.read() == DATA[B], "Incorrect backup")
                        saved.seek(0)
                        saved.write(b"!")
                    self.events.add(self.mode)
                return self.mode != "deny-versioning"
            if method == "GET" and ("list-type" in query or "versions" in query):
                check(query["prefix"][0].startswith(self.peer.prefix + "/"), "List outside fixture")
                if (self.mode in ("stale-tags", "stale-version") and not self.events
                        and (self.root / "reviewed").exists()):
                    if self.mode == "stale-tags":
                        self.tag(A)
                    else:
                        self.peer.write(self.mode + "/" + A, DATA[A])
                        self.events.add(self.mode)
                if "versions" in query:
                    self.calls["history"] += 1
                    if self.mode == "deny-marker" and self.calls["remove", B]:
                        self.events.add(self.mode)
                        return False
                    return self.mode != "deny-history"
                return True
            check(key.startswith(self.prefix), "Outside fixture")
            relative = key[len(self.prefix):]
            mode, name = relative.split("/", 1)
            check(mode == self.mode, "Unexpected directory")
            if method == "HEAD" or (method == "GET" and "tagging" in query):
                return not (self.mode == "deny-version" and "versionId" in query)
            if method == "GET":
                if self.foreground and name == "Photo-00.jpg":
                    self.foreground.observe_read()
                check(headers.get("If-Match", "").startswith('"'), "Unpinned GET")
                self.calls["read", name] += 1
                return True
            if method == "DELETE" and name in DATA:
                check(not query and headers.get("If-Match", "").startswith('"'), "Unsafe DELETE")
                action = "remove"
            else:
                check(name in SOURCES, "Unexpected write")
                if method == "POST" and "uploads" in query:
                    action = "start"
                elif method == "PUT" and "partNumber" in query:
                    check(unquote(headers["x-amz-copy-source"]) == self.prefix + mode + "/" + SOURCES[name],
                          "Wrong source key")
                    check(not body and headers["x-amz-copy-source-if-match"].startswith('"'), "Unpinned part")
                    action = "part"
                elif method == "DELETE":
                    check(set(query) == {"uploadId"}, "Rollback attempted")
                    action = "abort"
                else:
                    check((method == "POST" and "uploadId" in query)
                          or (method == "PUT" and not body and name == TARGET[C]), "Unexpected mutation")
                    check(headers.get_all("If-None-Match") == ["*"], "Missing create-only condition")
                    action = "copy"
            self.calls[action, name] += 1
            check(self.calls[action, name] == 1, "Mutation repeated")
            if self.mode in REFUSED or self.mode.startswith("stale-"):
                raise RuntimeError("Mutation without a valid review")
            if action == "copy" and name == TARGET[B] and self.mode == "race":
                self.peer.write(relative, PEER)
                self.events.add(self.mode)
            if action == "remove" and name == B:
                if self.mode == "late-tags":
                    self.tag(B)
                if self.mode == "peer-dest":
                    self.peer.write(mode + "/" + TARGET[B], PEER)
                    self.events.add(mode)
                if self.mode == "peer-source":
                    self.peer.write(relative, PEER)
                    self.events.add(mode)
                if self.mode == "gone":
                    self.peer.store.delete_object(Bucket=BUCKET, Key=self.peer.prefix + "/" + mode + "/" + TARGET[B])
                    self.events.add(mode)
            return True
        except Exception as error:
            self.errors.append(repr(error))
            return False

    def hide(self, method, uri, status, length):
        if not 200 <= status < 300:
            return False
        path = unquote(urlsplit(uri).path)
        if (method == "POST" and "uploadId=" in uri and path.endswith("/" + TARGET[B])):
            try:
                if self.mode == "copy-lost":
                    self.events.add(self.mode)
                    return True
                if self.mode == "dest-version":
                    replace_identical(self.peer, self.mode + "/" + TARGET[B], DATA[B])
                    self.events.add(self.mode)
                if self.mode == "after-version":
                    self.peer.write(self.mode + "/" + B, DATA[B])
                    self.events.add(self.mode)
                if self.mode == "after-tags":
                    self.tag(B)
                if self.mode == "editor":
                    self.peer.write(self.mode + "/.~lock." + B + "#", b"open")
                    self.events.add(self.mode)
                if self.mode == "alias":
                    self.peer.write("ＡＬＩＡＳ/keep.txt", PEER)
                    self.events.add(self.mode)
            except Exception as error:
                self.errors.append(repr(error))
                return True
        if method == "DELETE" and not urlsplit(uri).query and self.mode == "lost":
            if self.foreground and path.endswith("/" + A):
                self.foreground.hold()
            if path.endswith("/" + B):
                self.events.add("lost")
                return True
        return False


    def transform(self, method, uri, status, result):
        if (self.mode == "corrupt" and self.calls["remove", B] and method == "GET"
                and not urlsplit(uri).query and unquote(urlsplit(uri).path).endswith("/" + TARGET[B])
                and result == DATA[B]):
            self.events.add(self.mode)
            return bytes([result[0] ^ 1]) + result[1:]
        return result


def interface(peer, language):
    check(language in ("pt-BR", "en"), "Invalid language")
    enable(peer)
    names = list(DATA) + [f"Photo-{i:02}.jpg" for i in range(67)]
    prefix = peer.prefix + "/lost/"
    for i, name in enumerate(names):
        peer.store.put_object(Bucket=BUCKET, Key=prefix + name, Body=bytes([i]) * 128_000)
    audit = Audit(peer, "lost")
    with foreground_read() as foreground, interruptions(peer, audit=audit) as port:
        audit.foreground = foreground
        env = dict(os.environ, MOUNTLY_RENAME_UI_PORT=str(port), MOUNTLY_S3_RENAME_UI="1",
                   MOUNTLY_DUPLICATE_UI_PREFIX=peer.prefix, MOUNTLY_BATCH_FOREGROUND=str(foreground.folder))
        result = subprocess.run(["scripts/smoke.sh", language], env=env, timeout=360)
        check(not audit.errors, str(audit.errors))
        result.check_returncode()
    check(audit.events == {"lost"}, "No missing DELETE response")
    for i, name in enumerate(DATA):
        check(audit.calls["remove", name] == audit.calls["copy", TARGET[name]] == 1, "Unexpected writes")
        check(peer.read("lost/" + TARGET[name]) == bytes([i]) * 128_000, "Bad destination")
        old, markers = versions(peer, "lost/" + name)
        check(len(old) == len(markers) == 1 and markers[0]["IsLatest"], "Incorrect removal")
    listing = peer.store.list_objects_v2(Bucket=BUCKET, Prefix=prefix)
    check(not listing["IsTruncated"] and listing["KeyCount"] == 70, "Unexpected key count")
    print("PASS S3 rename mounted", language, "3 conditional creates, 3 markers, interrupted second and resumed last")


REFUSED = ("unversioned", "suspended", "deny-versioning", "deny-history", "deny-version")
COMPLETE = ("good", "lost", "cancel")
SKIPPED = ("stale-tags", "stale-version", "resume-tags")
BEFORE = ("dest-version", "after-version", "after-tags", "editor", "alias", "copy-lost", "race", "reset",
          "crash-copy", "backup-changed")
AFTER = ("late-tags", "crash-marker", "peer-dest", "peer-source", "gone", "deny-marker", "corrupt")
CASES = REFUSED + COMPLETE + SKIPPED + BEFORE + AFTER


def check_state(audit):
    mode, peer = audit.mode, audit.peer
    if mode in ("lost", "resume-tags", "stale-tags", "stale-version") or (
            mode in BEFORE + AFTER and mode not in ("crash-copy", "crash-marker", "reset")):
        check(audit.events == {mode}, f"{mode} fault missing")
    for name, value in DATA.items():
        origin, target = mode + "/" + name, mode + "/" + TARGET[name]
        copied = mode in COMPLETE or (mode in BEFORE + AFTER and name in (A, B)) or (
            mode == "resume-tags" and name == A)
        removed = copied and (name != B or mode not in BEFORE)
        check(audit.calls["copy", TARGET[name]] == int(copied), f"{mode} create {name}")
        check(audit.calls["remove", name] == int(removed), f"{mode} DELETE {name}")
        if mode in REFUSED or mode.startswith("stale-"):
            check(peer.read(origin) == value, f"{mode} changed input")
            continue
        old, markers = versions(peer, origin)
        expected = 2 if mode in ("after-version", "peer-source") and name == B else 1
        check(len(old) == expected, f"{mode} unexpected source versions {name}")
        originals = [peer.store.get_object(Bucket=BUCKET, Key=entry["Key"],
                     VersionId=entry["VersionId"])["Body"].read() for entry in old]
        check(value in originals, f"{mode} approved original lost")
        if mode == "peer-source" and name == B:
            check(PEER in originals and len(markers) <= 1, "Concurrent source version lost")
        else:
            check(len(markers) == int(removed), f"{mode} incorrect source markers {name}")
        added, hidden = versions(peer, target)
        expected = int(copied) + int(name == B and mode in ("peer-dest", "dest-version"))
        check(len(added) == expected, f"{mode} unexpected destination versions {name}")
        check(len(hidden) == int(name == B and mode == "gone"), f"{mode} rollback")
        if copied and not hidden:
            winner = PEER if name == B and mode in ("peer-dest", "race") else value
            check(peer.read(target) == winner, f"{mode} wrong winner {name}")
    if mode == "good":
        for name in DATA:
            check(audit.calls["read", name] == 3 and audit.calls["read", TARGET[name]] == 2,
                  f"{mode} traffic estimate {name}")
    pending = peer.store.list_multipart_uploads(Bucket=BUCKET, Prefix=f"{peer.prefix}/{mode}/")
    check(not pending.get("Uploads"), "Abandoned multipart")
    print("PASS S3 batch rename", mode, "submitted deletes", sum(audit.calls["remove", n] for n in DATA),
          "local rescue", (audit.root / "reviewed.bin").exists(), flush=True)


def exercise(peer, cases=CASES):
    cmd = ["swift", "test", "--skip-build", "--filter", "s3BatchRenameLab"]
    if os.getenv("MOUNTLY_THREAD_SANITIZER") == "1":
        cmd += ["--scratch-path", ".build/tsan-rc", "--sanitize=thread"]
    state = None
    for mode in cases:
        check(mode in CASES, "Unknown case")
        if mode != "unversioned" and state != "Enabled":
            enable(peer)
            state = "Enabled"
        for name, body in DATA.items():
            peer.store.put_object(Bucket=BUCKET, Key=f"{peer.prefix}/{mode}/{name}", Body=body)
        if mode == "suspended":
            enable(peer, "Suspended")
            state = "Suspended"
        audit = Audit(peer, mode)
        with tempfile.TemporaryDirectory(prefix="mountly-s3-renames-") as tmp, interruptions(peer, audit=audit) as port:
            audit.root = Path(tmp)
            env = dict(os.environ, MOUNTLY_RENAMES_PORT=str(port), MOUNTLY_RENAMES_ROOT=tmp,
                       MOUNTLY_RENAMES_PREFIX=peer.prefix, MOUNTLY_RENAMES_MODE=mode,
                       MOUNTLY_RENAMES_ID=str(uuid4()), MOUNTLY_RENAMES_REOPEN="0")
            print("Running S3 rename", mode, flush=True)
            run = subprocess.run(cmd, env=env, timeout=120)
            check(not audit.errors, str(audit.errors))
            if mode.startswith("crash-"):
                expected = "s3RenameDeleted" if mode == "crash-marker" else "s3RenameCopied"
                check(run.returncode != 0 and (audit.root / "stopped").read_text() == expected, "Missing crash")
            else:
                run.check_returncode()
            if mode == "resume-tags":
                audit.tag(C)
            run = subprocess.run(cmd, env=dict(env, MOUNTLY_RENAMES_REOPEN="1"), timeout=120)
            check(not audit.errors, str(audit.errors))
            run.check_returncode()
            check_state(audit)


if __name__ == "__main__":
    import boto3
    from docker_lab import Lab, Remote

    lab = Lab()
    with lab.network():
        peer = Remote(lab, "S3")
        peer.store = boto3.client("s3", endpoint_url=f"http://127.0.0.1:{peer.port}",
                                  aws_access_key_id="fixture", aws_secret_access_key="test-only",
                                  region_name="us-east-1")
        try:
            exercise(peer)
        finally:
            peer.store.close()
