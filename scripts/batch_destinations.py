"""Verify same-volume folder choices with a second WebDAV or S3 writer."""
import argparse
from collections import Counter
from contextlib import nullcontext
import os
from pathlib import Path
import subprocess
import tempfile
from types import SimpleNamespace
from urllib.parse import parse_qs, quote, unquote, urlsplit
from uuid import uuid4

import boto3
from dav_duplicate_lab import PEER, peer_write, server
from docker_faults import interruptions
from docker_lab import Lab, Remote
from vault_fixture import check

BUCKET = "mountly-test"
FILES = {"A.bin": b"input" * 32769, "B.txt": b"tiny", "C.dat": b""}
MODES = ("plain", "rename", "root", "lost", "race", "alias", "cancel", "before",
         "occupied", "locked", "missing", "stale")
TARGET = "To +#"


def source(mode, name):
    return f"{mode}/From/{name}"


def destination(mode, name):
    prefix = f"{mode}-" if mode in ("root", "rename") else ""
    return ("" if mode == "root" else f"{mode}/{TARGET}/") + prefix + name


def initial():
    data = {source(mode, name): body for mode in MODES for name, body in FILES.items()}
    for mode in MODES:
        if mode not in ("root", "missing"):
            data[f"{mode}/{TARGET}/keep"] = b"untouched"
    data[destination("occupied", "Ａ.bin")] = PEER
    data[destination("locked", ".~lock.A.bin#")] = b"open"
    return data


class Audit:
    def __init__(self, peer, root, overwrite):
        self.prefix = f"/{BUCKET}/{peer.prefix}/" if peer.kind == "S3" else "/"
        self.peer = peer
        self.root = root
        self.overwrite = overwrite
        self.errors = []
        self.faults = set()
        self.writes = Counter()
        self.calls = Counter()
        self.reopening = False
        self.targets = {destination(mode, name): (mode, name)
                        for mode in MODES for name in FILES}

    def allow(self, method, path, headers, data):
        try:
            self.inspect(method, path, headers, data)
            return True
        except Exception as exc:
            self.errors.append(str(exc))
            return False

    def inspect(self, method, path, headers, data):
        if "before" not in self.faults and (self.root / "reviewed").exists():
            self.overwrite(destination("before", "B.txt"))
            self.faults.add("before")
        url = urlsplit(path)
        query = parse_qs(url.query, keep_blank_values=True)
        prefix = self.prefix
        key = unquote(url.path)
        if method == "GET" and "list-type" in query:
            check(query["prefix"][0].startswith(self.peer.prefix + "/"), "Outside test root")
            return
        check(key.startswith(prefix), "Outside test prefix")
        item = key[len(prefix):]
        if method in ("HEAD", "PROPFIND", "GET"):
            if method == "GET" and not query:
                check(headers.get("If-Match", "").startswith('"'), "Unpinned read " + item)
            return
        if self.peer.kind == "WebDAV":
            check(method == "COPY" and not data, "Unexpected WebDAV operation")
            target = urlsplit(headers["Destination"])
            check(target.scheme == "http" and target.hostname == "127.0.0.1"
                  and target.port == self.port and not target.query and not target.fragment,
                  "Wrong copy host or query")
            to = unquote(target.path)[1:]
            mode, name = self.targets[to]
            check(item == source(mode, name) and headers["Overwrite"] == "F"
                  and headers["If-Match"].startswith('"'), "Unprotected COPY")
        else:
            to = item
            mode, name = self.targets[item]
        check(mode in ("plain", "rename", "root", "lost", "race", "alias", "cancel"),
              "Unexpected publication " + to)
        if self.reopening:
            check((mode == "lost" and name == "C.dat") or
                  (mode == "cancel" and name != "A.bin"), "Earlier copy replayed")
        self.calls[method, to, tuple(sorted(query))] += 1
        check(self.calls[method, to, tuple(sorted(query))] == 1, "Operation repeated " + to)
        if self.peer.kind == "S3":
            if method == "POST" and "uploads" in query:
                return
            if method == "PUT" and "partNumber" in query:
                check(not data and query["partNumber"] == ["1"]
                      and headers["x-amz-copy-source-if-match"].startswith('"')
                      and unquote(headers["x-amz-copy-source"]) == prefix + source(mode, name),
                      "Wrong source for a copied part")
                return
            if method == "DELETE":
                check(set(query) == {"uploadId"} and query["uploadId"][0], "Object deletion")
                return
            check(((method == "POST" and "uploadId" in query) or
                   (method == "PUT" and name == "C.dat" and not data))
                  and headers.get_all("If-None-Match") == ["*"], "Unconditional S3 write")
        self.writes[to] += 1
        if mode == "race" and name == "B.txt":
            self.overwrite(to)
            self.faults.add(mode)

    def hide(self, method, path, status, length):
        query = parse_qs(urlsplit(path).query, keep_blank_values=True)
        if not (200 <= status < 300 and
                (method == "COPY" or (method == "POST" and "uploadId" in query))):
            return False
        item = unquote(urlsplit(path).path)[len(self.prefix):]
        for mode in ("lost", "alias"):
            expected = source(mode, "B.txt") if method == "COPY" else destination(mode, "B.txt")
            if item == expected:
                self.faults.add(mode)
                if mode == "lost":
                    return True
                try:
                    self.overwrite("alias/Ｔo +#/other")
                except Exception as exc:
                    self.errors.append(str(exc))
                    return True
        return False

    def check_files(self, files):
        check(not self.errors, self.errors)
        check(self.faults == {"before", "lost", "race", "alias"}, self.faults)
        expected = initial()
        expected["alias/Ｔo +#/other"] = PEER
        expected[destination("before", "B.txt")] = PEER
        for mode in MODES:
            count = (3 if mode in ("plain", "rename", "root", "lost", "cancel") else
                     2 if mode in ("race", "alias") else 0)
            for index, (name, data) in enumerate(FILES.items()):
                key = destination(mode, name)
                check(self.writes[key] == int(index < count), ("Wrong number of writes", key))
                if index < count:
                    expected[key] = PEER if mode == "race" and name == "B.txt" else data
        check(files.keys() == expected.keys(), ("Mismatched keys", files.keys() ^ expected.keys()))
        for key, data in expected.items():
            check(files[key] == data, "Wrong bytes in " + key)
        print("PASS", self.peer.kind, "12 folder choices,", len(files),
              "objects,", sum(self.writes.values()), "conditional copies, two resumptions", flush=True)


def run(audit):
    with interruptions(audit.peer, audit=audit) as port:
        audit.port = port
        env = dict(os.environ, MOUNTLY_DEST_ID=str(uuid4()), MOUNTLY_DEST_PORT=str(port),
                   MOUNTLY_DEST_BASE=str(audit.root))
        env.pop("MOUNTLY_DEST_PREFIX", None)
        if audit.peer.kind == "S3":
            env["MOUNTLY_DEST_PREFIX"] = audit.peer.prefix
        command = ["swift", "test", "--skip-build", "--filter", "batchDestinationLab"]
        if env.get("MOUNTLY_THREAD_SANITIZER") == "1":
            command += ["--scratch-path", ".build/tsan-rc", "--sanitize=thread"]
        for phase in ("0", "1"):
            audit.reopening = phase == "1"
            result = subprocess.run(command, env=dict(env, MOUNTLY_DEST_REOPEN=phase), timeout=160)
            check(not audit.errors, audit.errors)
            result.check_returncode()
            if not audit.reopening:
                check(audit.writes[destination("lost", "C.dat")] == 0
                      and audit.writes[destination("cancel", "B.txt")] == 0, "Automatic resume")


def dav(lab=None):
    with tempfile.TemporaryDirectory(prefix="mountly-batch-folders-") as path:
        base = Path(path)
        tree = base / "server"
        for key, data in initial().items():
            file = tree / key
            file.parent.mkdir(parents=True, exist_ok=True)
            file.write_bytes(data)
        with server(tree) as port:
            def overwrite(key):
                (tree / key).parent.mkdir(exist_ok=True)
                peer_write(lab, port, quote("/" + key))
            audit = Audit(SimpleNamespace(port=port, kind="WebDAV"), base, overwrite)
            run(audit)
        audit.check_files({str(file.relative_to(tree)): file.read_bytes()
                           for file in tree.rglob("*") if file.is_file()})


def s3(peer):
    client = boto3.client("s3", endpoint_url=f"http://127.0.0.1:{peer.port}",
                          aws_access_key_id="fixture", aws_secret_access_key="test-only",
                          region_name="us-east-1")
    prefix = peer.prefix + "/"
    for key, data in initial().items():
        client.put_object(Bucket=BUCKET, Key=prefix + key, Body=data)
    with tempfile.TemporaryDirectory(prefix="mountly-batch-folders-") as path:
        audit = Audit(peer, Path(path), lambda key: peer.write(key, PEER))
        run(audit)
    pending = client.list_multipart_uploads(Bucket=BUCKET, Prefix=prefix)
    check(not pending.get("Uploads"), "Abandoned multipart upload")
    listing = client.list_objects_v2(Bucket=BUCKET, Prefix=prefix)
    check(not listing["IsTruncated"], "Incomplete independent listing")
    files = {item["Key"].removeprefix(prefix):
             client.get_object(Bucket=BUCKET, Key=item["Key"])["Body"].read()
             for item in listing["Contents"]}
    audit.check_files(files)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--docker", action="store_true")
    args = parser.parse_args()
    lab = Lab() if args.docker else None
    with lab.network() if lab else nullcontext():
        if lab:
            from docker_lab import PYTHON, pull_if_missing
            pull_if_missing(PYTHON)
        dav(lab)
        if lab:
            s3(Remote(lab, "S3"))
