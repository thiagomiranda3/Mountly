"""Disposable macOS mounts, with independent server-side checks."""
from collections import Counter
from pathlib import Path
import hashlib
import io
import json
import os
import random
import zipfile
import plistlib
import re
import subprocess
import tempfile
import time
import unicodedata
import uuid

from fixture_protocols import DIRECT
from vault_fixture import check

DOCUMENT_TESTS = (
    "editor", "editor-race", "document", "document-empty", "document-race", "document-interrupt",
    "document-tags", "document-tag-conflict", "package", "package-race",
)
ROUNDTRIPS = (
    "source-paths", "spellings", "gestures", "archive", "archive-suffix", "attachments",
    "interrupted-copy", "occupied", "actions",
    "copy", "sequential", "return", "rename", "race", "companions", "conflict",
    "flush", "move-failure", "metadata", "continuation", *DOCUMENT_TESTS,
)
BUCKET = "mountly-test"
LEAF = "Studio/Localização + #1.txt"
EMPTY = "Árvore (1)/Pasta vazia/"
INTERRUPTED_EDITS = ("stage", "stop", "locked", "busy", "exclusive", "token", "wake")
INTERRUPTED_EMPTY = ("zero-target", "zero-stage", "zero-locked", "zero-token")


def tree(name="De volta"):
    return {name + "/" + key: value for key, value in {
        "Notas.txt": b"from the source Mac",
        '.preferencias': b'{"finder":true}',
        ".Mountly-empty-11111111-1111-4111-8111-111111111111": b"user data",
        ".Mountly-empty-22222222-2222-4222-8222-222222222222": b"",
        ".Mountly-empty-33333333-3333-4333-8333-333333333333-" + "0" * 64: b"",
        "Vazio.txt": b"",
        'Dados São José/Foto d\'hoje "janeiro" + # 📷.bin': bytes(range(256)) * 2048 + b"\0",
        "Dados São José/Subpasta sem arquivos/": b"",
        "Rascunho.rtfd/TXT.rtf": b"{\\rtf1\\ansi Hello}",
        "Rascunho.rtfd/Imagem.png": b"original package bytes",
    }.items()}


def selection(origin):
    return {
        "vazio.txt": b"",
        "Amostra + #1.bin": bytes(range(256)) * 12288 + origin.encode() + b"\x00\xff",
        "Árvore (1)/Dados/50% + #.txt": ("Olá, " + origin).encode(),
        EMPTY: b"",
    }


def put_disk(folder, items):
    for name, content in items.items():
        path = folder / name
        if name.endswith("/"):
            path.mkdir(parents=True, exist_ok=True)
        else:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(content)


def match_finder_timestamp(path):
    # The listener may revalidate a second client's different bytes with
    # just an HTTP date. Preserve the mtime at both ends of the upload.
    if (os.getenv("MOUNTLY_FINDER_ROUNDTRIP") == "continuation"
            and path.name == "Changed"
            and path.parent.name in {"Finder-FTP", "Finder-FTPS", "Finder-FTPS-Implicit"}):
        os.utime(path, (1_721_234_567, 1_721_234_567), follow_symlinks=False)


def put_server(root, store, kind, items):
    if kind == "S3":
        for name, content in items.items():
            store.put_object(Bucket=BUCKET, Key=f"Finder-{kind}/" + name, Body=content)
    else:
        put_disk(root / f"Finder-{kind}", items)


def observed_disk(folder):
    check(folder.is_dir(), f"Missing folder {folder.name}")
    for path in folder.rglob("*"):
        check(not path.is_symlink(), "Unexpected link in fixture")
        name = path.relative_to(folder).as_posix()
        if path.is_dir():
            yield name + "/", b""
        else:
            yield name, path.read_bytes()


def observed_server(root, store, kind):
    if kind != "S3":
        yield from observed_disk(root / f"Finder-{kind}")
        return
    prefix = f"Finder-{kind}/"
    pages = store.get_paginator("list_objects_v2").paginate(Bucket=BUCKET, Prefix=prefix)
    for page in pages:
        for row in page.get("Contents", []):
            name = row["Key"]
            yield name[len(prefix):], store.get_object(Bucket=BUCKET, Key=name)["Body"].read()


PACKAGE_RACES = ("added", "changed", "occupied", "locked", "nested", "wake", "late", "during", "after", "ready")


def package_paths(case):
    folder = f"(A Document Being Saved By Mountly {case})"
    name = case + ".rtfd"
    base = name if case in ("late", "during", "after", "ready") else folder + "/" + name
    return folder, name, base


EDITOR_CONFLICTS = {
    "Auto": "Report.txt", "Save": "Report.txt", "Export": "Copy.txt", "SaveAs": "Copy.txt",
}


def verify_editor_race(kind, target, entries):
    raw = list(entries)
    rows = dict(raw)
    check(len(rows) == len(raw), f"{kind} duplicate editor result")
    expected = {}
    history = {}
    for label, leaf in EDITOR_CONFLICTS.items():
        directory = label + "/"
        stage = directory + "(A Document Being Saved By Mountly Editor)/"
        draft = f"from editor {label}\n".encode()
        if kind == "S3":
            marker = stage + ".Mountly-save-"
            found = [k for k, value in rows.items() if k.startswith(marker) and value == b""]
            check(len(found) == 1 and str(uuid.UUID(found[0][len(marker):])).upper() == found[0][len(marker):],
                  f"{kind} invalid stage after {label}")
            expected[found[0]] = b""
        else:
            expected[directory] = expected[stage] = b""
        expected[directory + "Report.txt"] = b"base-value" if leaf == "Copy.txt" else b"peer-value"
        expected[directory + leaf] = b"peer-value"
        expected[stage + leaf] = draft
        history[label] = {b"base-value"}
        history[stage[:-1]] = {draft}
        for name, version in ((directory + "._Report.txt", b"base-value"), (stage + "._" + leaf, draft)):
            body = rows.get(name, b"")
            check(editor_revision(body) == version, f"{kind} wrong attributes at {name}")
            expected[name] = body
        check((target / f"Recovered-{kind}-{label}.txt").read_bytes() == draft,
              f"{kind} different draft after {label}")
        check((target / f"Recovered-{kind}-{label}.appledouble").read_bytes() == expected[stage + "._" + leaf],
              f"{kind} different editor attributes after {label}")
        together = target / f"Together-{kind}-{label}"
        check({p.name: p.read_bytes() for p in together.iterdir()} == {
            leaf: draft, leaf + ".appledouble": expected[stage + "._" + leaf]},
            f"{kind} different grouped export while mounted after {label}")
        verify_recovered_tags(together / leaf, label)
    editor_history(kind, rows, expected, history)
    verify(kind, raw, expected, placeholders="editor-race")
    print("PASS AppKit conflicts, peer, unsaved text and exported attributes", kind)


def editor_revision(data, *, intermediate=False):
    # Parse the xattr index rather than searching the raw 4 KiB block.
    # A previous revision can still appear in padding between entries.
    check(len(data) == 4096 and data.startswith(b"\x00\x05\x16\x07\x00\x02\0\0Mac OS X        ")
          and data[24:26] == b"\x00\x02" and data[84:88] == b"ATTR", "Incomplete editor AppleDouble")
    start = int.from_bytes(data[96:100], "big")
    end = start + int.from_bytes(data[100:104], "big")
    count = int.from_bytes(data[118:120], "big")
    check(120 < start < end <= len(data) and 0 < count < 64, "Bad attribute table")
    cursor = 120
    values = {}
    for _ in range(count):
        check(cursor + 11 < start, "Truncated attribute entry")
        pos = int.from_bytes(data[cursor:cursor + 4], "big")
        size = int.from_bytes(data[cursor + 4:cursor + 8], "big")
        length = data[cursor + 10]
        cursor += 11
        check(length > 1 and cursor + length <= start and start <= pos <= pos + size <= end,
              "Bad attribute range")
        name = data[cursor:cursor + length]
        check(name.endswith(b"\0") and name not in values, "Bad attribute name")
        values[name] = data[pos:pos + size]
        cursor = (cursor + length + 3) & ~3
    revision = values.get(b"org.mountly.editor-revision\0")
    if revision and revision.startswith(b"from editor "):
        label = revision.decode().removeprefix("from editor ").rstrip("\n")
        # The editor writes the revision before the tags. Some servers
        # record the state between these writes as a separate backup.
        tags = values.get(b"com.apple.metadata:_kMDItemUserTags\0")
        check(intermediate or tags is not None, f"Missing staged tags for {label}")
        if tags is not None:
            check(plistlib.loads(tags) == editor_tags(label), f"Unexpected staged tags for {label}")
    return revision


def editor_tags(label):
    return ["Edição " + label + "\n4", "Café\n6", "Sem cor"]


def verify_recovered_tags(file, label):
    raw = subprocess.check_output(
        ["/usr/bin/xattr", "-spx", "com.apple.metadata:_kMDItemUserTags", file], text=True)
    check(plistlib.loads(bytes.fromhex(raw)) == editor_tags(label), f"Wrong recovered tags for {label}")
    names = subprocess.check_output(["/usr/bin/xattr", "-s", file], text=True)
    check("org.mountly.editor-revision" not in names.splitlines(),
          f"Copied an unrelated attribute onto {label}")


def editor_history(kind, rows, expected, folders):
    # AppKit may coalesce the writes of com.apple.lastuseddate#PS.
    # Verify every displaced revision, including those inside an archive.
    for name, data in rows.items():
        path, _, leaf = name.rpartition("/")
        if not leaf.startswith(".Mountly-metadata-"):
            continue
        token = leaf.removeprefix(".Mountly-metadata-")
        check(kind != "S3" and path in folders and str(uuid.UUID(token)).upper() == token
              and editor_revision(data, intermediate=True) in folders[path], f"{kind} wrong editor history at {name!r}")
        expected[name] = data


def verify_editor(kind, entries):
    raw = list(entries)
    rows = {unicodedata.normalize("NFC", name): data for name, data in raw}
    check(len(rows) == len(raw), f"{kind} duplicate editor filenames")
    expected = {
        "Relatório #1.txt": "Texto revisto — café\n".encode(),
        "Cópia + 2.txt": "Outro arquivo + 2\n".encode(),
        "Arquivo separado.txt": b"Exportado\n",
    }
    previous = {b"Initial text\n", "Rascunho salvo automaticamente\n".encode()}
    companions = {"._" + name for name in expected}
    archives = set()
    versions = previous | set(expected.values())
    for name, data in rows.items():
        if name.startswith("Mountly-backup-"):
            token = name.removeprefix("Mountly-backup-")
            check(str(uuid.UUID(token)).upper() == token and data in previous,
                  f"{kind} wrong retained document {name!r}")
            previous.remove(data)
            expected[name] = data
            companions.add("._" + name)
        elif name.startswith(".Mountly-save-") and name.endswith("/"):
            token = name[:-1].removeprefix(".Mountly-save-")
            check(str(uuid.UUID(token)).upper() == token and data == b"", f"{kind} editor folder")
            archives.add(name[:-1])
            expected[name] = b""
    check(not previous, f"{kind} missing previous or autosaved bytes")
    editor_history(kind, rows, expected, {path: versions for path in archives | {""}})
    for name in companions:
        data = rows.get(name, b"")
        check(editor_revision(data) == expected[name[2:]], f"{kind} wrong editor attributes {name!r}")
        expected[name] = data
    if kind == "S3":
        check(not archives, f"{kind} unexpected scratch folder")
    else:
        check(len(archives) == 4, f"{kind} wrong number of retained editor folders")
    verify(kind, raw, expected, placeholders="editor")
    print("PASS AppKit documents, prior versions, paired attributes and archives", kind)


def verify_interrupted(kind, target, entries, native):
    complete = b"G" * 3145733
    partial = complete[:131073]
    previous = {"Before.bin": b"", "Prefix.bin": partial}
    for name in (*previous, "Peer.bin"):
        check((target / name).read_bytes() == complete, f"{kind} local source changed in {name}")
    replacing = native and kind in ("WebDAV", "S3")
    expected = {"ready": b"ready", "Empty.bin": b"", "Peer.bin": b"another Mac"}
    expected.update({"Paste.bin": b"one paste", "PastePeer.bin": b"another Mac"})
    expected.update({name: complete if replacing else data for name, data in previous.items()})
    raw = list(entries)
    found = set()
    for key, value in raw:
        if not key.startswith("Mountly-Trash-"):
            continue
        suffix = key.removeprefix("Mountly-Trash-")
        token, name = suffix[:36], suffix[37:]
        check(replacing and str(uuid.UUID(token)).upper() == token and suffix[36:37] == "-"
              and name not in found and previous.get(name) == value,
              f"{kind} invalid retained copy {key!r}")
        expected[key] = value
        found.add(name)
    check(found == (set(previous) if replacing else set()), f"{kind} missing version after retry")
    verify(kind, raw, expected, placeholders="exit-replaced" if replacing else "exit")
    print("PASS independent interrupted copy, original, new version and peer", kind)


def verify_package_races(kind, target, entries):
    expected = {"ready": b"ready"}
    if kind != "S3":
        for case in PACKAGE_RACES:
            folder, name, base = package_paths(case)
            expected[folder + "/"] = b""
            expected[base + "/TXT.rtf"] = b"peer" if case in ("changed", "late") else b"ours"
            expected[base + "/Empty.txt"] = b""
            if case in ("added", "during"):
                expected[base + "/Peer.txt"] = b"peer"
            if case == "occupied":
                expected[name + "/Peer.txt"] = b"peer"
                expected["._" + name] = b"peer"
            if case != "ready":
                for member, content in (("TXT.rtf", b"ours"), ("Empty.txt", b"")):
                    copy = target / f"Recovered-{kind}-{name}-{member}"
                    check(copy.read_bytes() == content, f"{kind} incorrect local copy for {case} {member}")
            package = target / f"Package-{kind}-{name}"
            if case in ("added", "changed", "occupied", "late", "during", "after"):
                verify(f"{kind} restored {case}", observed_disk(package), {"TXT.rtf": b"ours", "Empty.txt": b""})
            else:
                check(not package.exists(), f"{kind} unexpected grouped export {package}")
    rows = list(entries)
    if kind not in ("WebDAV", "S3"):
        # A session reset *after* the rename revokes permission to
        # release the two claims. Neither can belong to another name.
        token = hashlib.sha256(b"AFTER.RTFD").hexdigest()
        pattern = rf"Mountly-lock-{token}-([A-F0-9]{{12}})-([A-F0-9-]{{36}})\.lock/"
        issuers = set()
        ids = set()
        for parent in ("", package_paths("after")[0] + "/"):
            matches = [(key, re.fullmatch(re.escape(parent) + pattern, key)) for key, _ in rows]
            found = [(key, match.groups()) for key, match in matches if match]
            check(len(found) == 1, f"{kind} missing or duplicate interrupted claim at {parent}")
            key, (issuer, number) = found[0]
            check(str(uuid.UUID(number)).upper() == number, f"{kind} bad claim ID")
            expected[key] = b""
            issuers.add(issuer)
            ids.add(number)
        check(len(issuers) == 1 and len(ids) == 2, f"{kind} mismatched package claims")
    verify(kind, rows, expected, placeholders="package-race")
    if kind != "S3":
        print("PASS package conflicts, attachments and exports", kind)


def verify_packages(kind, target, entries):
    # Inspect raw storage including hidden siblings. A wrapper or a .sb-
    # replacement can be invisible to the original client's directory cache.
    folder = "(A Document Being Saved By Example)"
    expected = {"ready": b"ready", folder + "/Another client.txt": b"Keep me"}
    original = dict(observed_disk(target / "Reference-1.rtfd"))
    check(set(original) == {"TXT.rtf", "Nota 1.txt"}, "Missing local RTFD reference")
    for name in ("Source", "Atomic", "Editor"):
        expected.update({f"{name}.rtfd/{leaf}": data for leaf, data in original.items()})
    rows = list(entries)
    if kind != "S3":
        updated = dict(observed_disk(target / "Reference-2.rtfd"))
        check(set(updated) == {"TXT.rtf", "Nota 2.txt"}, "Missing edited local RTFD reference")
        for name in ("New", "SaveAs"):
            expected.update({f"{name}.rtfd/{leaf}": data for leaf, data in updated.items()})
        attr = dict(rows).get("._SaveAs.rtfd", b"")
        check(len(attr) == 4096 and attr[84:88] == b"ATTR", f"{kind} missing Save As sidecar")
        expected["._SaveAs.rtfd"] = attr
    archives = []
    for name, data in rows:
        if name.startswith(".Mountly-save-") and name.endswith("/"):
            archives.append(name)
            suffix = name[:-1].removeprefix(".Mountly-save-")
        elif kind == "S3" and name.startswith(folder + "/.Mountly-save-"):
            archives.append(name)
            suffix = name.removeprefix(folder + "/.Mountly-save-")
        else:
            continue
        check(data == b"" and str(uuid.UUID(suffix)).upper() == suffix,
              f"{kind} invalid retained marker {name}")
        expected[name] = data
    check(len(archives) == (1 if kind == "S3" else 4), f"{kind} package wrappers {archives}")
    verify(kind, rows, expected, placeholders="package")
    print("PASS RTFD original text, attachment and concurrent file", kind)


def verify_document_race(kind, entries, protected):
    # Failing an atomic save also makes Foundation try a reverse rename
    # via another, empty reservation. Neither edit may replace the peer.
    rows = list(entries)
    expected = {"Atomic.txt": b"peer-value", "Report.txt": b"peer-value"}
    folders = set()
    atomic = Counter()
    signed = set()
    cloud = kind in ("S3", "WebDAV")
    for name, content in rows:
        if name in expected:
            continue
        parent, _, item = name.rpartition("/")
        if re.fullmatch(r"\(A Document Being Saved By [^/]+\)/", name):
            folders.add(name[:-1])
            expected[name] = b""
        elif re.fullmatch(r"Atomic\.txt\.sb-[A-Fa-f0-9]{8}-[a-zA-Z0-9]{6}", name):
            atomic[content] += 1
            expected[name] = content
        elif protected and cloud and re.fullmatch(
                r"Mountly-Trash-[0-9A-F-]{36}-Atomic\.txt\.sb-[A-Fa-f0-9]{8}-[a-zA-Z0-9]{6}", name):
            check(str(uuid.UUID(name[14:50])).upper() == name[14:50], f"{kind} invalid retained name")
            atomic[b""] += 1
            expected[name] = b""
        elif kind == "S3" and item.startswith(".Mountly-save-"):
            token = item.removeprefix(".Mountly-save-")
            check(str(uuid.UUID(token)).upper() == token
                  and re.fullmatch(r"\(A Document Being Saved By [^/]+\)", parent),
                  "S3 unexpected private marker")
            folders.add(parent)
            signed.add(name)
            expected[name] = b""
        elif kind != "S3" and re.fullmatch(r"\.Mountly-empty-[0-9A-F-]{36}-[0-9a-f]{64}", item):
            signed.add(name)
            expected[name] = b""
    check(atomic == Counter({b"My new edit of Atomic.txt\n": 1, b"": int(protected)}),
          f"{kind} unexpected staged bytes after save failure")
    check(len(folders) == 1, f"{kind} missing temporary directory")
    folder = next(iter(folders))
    expected[folder + "/Report.txt"] = b"My new edit of Report.txt\n"
    parents = Counter(n.rpartition("/")[0] for n in signed)
    check(parents == ({folder: 1} if kind == "S3" else {folder: 1, "": 1}),
          f"{kind} unexpected reservation inventory after conflict")
    verify(kind, rows, expected)


ATTRIBUTE_CASES = (
    "sidecar", "arrived", "ordinary", "document", "backup", "replay", "closed",
    "reopened", "fresh", "conditional", "session",
)


def verify_attribute_conflicts(kind, target, entries):
    rows = list(entries)
    sample = (target / ("Attributes-" + kind)).read_bytes()
    updated = (target / ("External-" + kind)).read_bytes()
    check(len(sample) == len(updated) == 4096 and sample != updated, f"{kind} conflict input")
    expected = {}
    for case in ATTRIBUTE_CASES:
        base = case + "/"
        backups = [k for k, _ in rows if k.startswith(base + "Mountly-backup-")]
        if case == "fresh":
            check(not backups, f"{kind} unexpected original for a new file")
            expected[base + "Document.txt"] = b"New text"
            expected[base + "._Document.txt"] = updated
            continue
        check(len(backups) == 1, f"{kind} unexpected {case} backups {backups}")
        backup = backups[0]
        key = backup.removeprefix(base + "Mountly-backup-")
        check(str(uuid.UUID(key)).upper() == key, f"{kind} backup name")
        expected[backup] = b"External" if case == "backup" else b"Original"
        expected[base + "Document.txt"] = b"External" if case == "document" else b"New text"
        old = b"An unrelated file" if case == "ordinary" else sample
        replaced = case in ("sidecar", "arrived", "replay", "closed", "reopened", "conditional")
        expected[base + "._Document.txt"] = updated if replaced else old
        if case == "replay":
            expected[base + "._" + backup.removeprefix(base)] = sample
    verify(kind, rows, expected, placeholders="document-tag-conflict")
    print("PASS independent metadata and recovery bodies", kind)


def verify_tagged_documents(target, store, kind, entries):
    # Inspect the sidecars independently of WebDAVFS and its metadata cache.
    # AppKit copies tags and custom attributes, but drops the old resource
    # fork. The previous safe-save versions need the complete AppleDouble.
    raw = list(entries)
    rows = {unicodedata.normalize("NFC", k): v for k, v in raw}
    check(len(raw) == len(rows), f"{kind} duplicate names in saved documents")
    output = target / ("Mac-" + kind)
    saved = {"ready": b"ready"}
    originals = {}
    resource_bytes = b"T" * 262_145
    linked = ("Atômico.txt", "Relatório #1.txt")
    for name in (*linked, "Direto.txt"):
        saved[name] = ("Edited " + name + "\n").encode()
        originals[("Original " + name + "\n").encode()] = name
        check((output / name).read_bytes() == saved[name], f"{kind} edited body {name}")
    if kind == "S3":
        key = "Finder-S3/Direto.txt"
        versions = store.list_object_versions(Bucket=BUCKET, Prefix=key)
        bodies = []
        for version in versions.get("Versions", []):
            if version["Key"] == key and not version["IsLatest"] and version["Size"]:
                obj = store.get_object(Bucket=BUCKET, Key=key, VersionId=version["VersionId"])
                with obj["Body"] as body:
                    bodies.append(body.read())
        check(bodies == [b"Original Direto.txt\n"], "S3 previous direct edit")
        originals.pop(bodies[0])

    def sidecar(name, resource):
        data = rows.get(name, b"")
        check(data.startswith(b"\0\x05\x16\x07\0\2\0\0Mac OS X        \0\2")
              and data[84:88] == b"ATTR" and b"org.mountly.example\0" in data
              and b"com.apple.metadata:_kMDItemUserTags\0" in data and b"\x07\x2a\x05" in data,
              f"{kind} missing tag or custom data in {name}")
        offset = int.from_bytes(data[42:46], "big")
        size = int.from_bytes(data[46:50], "big")
        check(offset + size == len(data) and (data[offset:] == resource_bytes if resource
                                             else len(data) == 4096 and size == 286),
              f"{kind} unexpected resource in {name}")
        saved[name] = data

    sidecar("._Direto.txt", True)
    sidecar("._Relatório #1.txt", False)
    history = Counter()
    archives = set()
    for name, data in rows.items():
        parent, _, leaf = name.rpartition("/")
        if name.startswith("Mountly-backup-"):
            check(str(uuid.UUID(name.removeprefix("Mountly-backup-"))).upper()
                  == name.removeprefix("Mountly-backup-"), f"{kind} invalid original name")
            original = originals.pop(data, None)
            check(original, f"{kind} missing or unexpected prior contents")
            saved[name] = data
            if original in linked:
                sidecar("._" + name, True)
                check((output / ("Previous-" + original)).read_bytes() == data,
                      f"{kind} wrong previous {original} after remount")
        elif name.startswith(".Mountly-save-") and name.endswith("/"):
            suffix = name[:-1].removeprefix(".Mountly-save-")
            check(not data and str(uuid.UUID(suffix)).upper() == suffix, f"{kind} archive")
            archives.add(name[:-1])
            saved[name] = b""
        elif leaf.startswith(".Mountly-metadata-"):
            suffix = leaf.removeprefix(".Mountly-metadata-")
            check(str(uuid.UUID(suffix)).upper() == suffix and data[84:88] == b"ATTR"
                  and (len(data) == 4096 if parent else data.endswith(resource_bytes)),
                  f"{kind} invalid intermediate metadata")
            history[parent] += 1
            saved[name] = data
    check(not originals, f"{kind} missing originals {list(originals.values())}")
    if kind == "S3":
        check(not archives and not history, "S3 unexpected retention")
    else:
        check(len(archives) == 1 and history == {"": 6, next(iter(archives)): 1},
              f"{kind} invalid attribute history {history}")
    verify(kind, raw, saved, placeholders="document-tags")
    print("PASS tagged documents and both complete previous versions", kind)


def verify(scope, entries, expected, *, placeholders=False):
    # The Finder and the Mac file system can return different Unicode forms.
    seen = set()
    retained = Counter()
    backups = Counter()
    archives = set()
    saved = 0
    documents = placeholders in ("document", "document-empty")
    companion = "._Blank.txt" if placeholders == "document-empty" else "._Outro.txt"
    for raw, content in entries:
        name = unicodedata.normalize("NFC", raw)
        check(name not in seen, f"{scope} Finder name collision {raw!r}")
        seen.add(name)
        if name in expected:
            check(content == expected[name], f"{scope} wrong content in {raw!r}, got {len(content)} bytes")
        elif name.endswith("/") and any(key.startswith(name) for key in expected):
            check(content == b"", f"{scope} nonempty directory marker")
        elif placeholders == "occupied" and name.startswith("Mountly-Trash-"):
            suffix = name.removeprefix("Mountly-Trash-")
            check(content == b"Previous remote version\n" and suffix.endswith("-Contrato.txt")
                  and str(uuid.UUID(suffix.removesuffix("-Contrato.txt"))).upper() == suffix.removesuffix("-Contrato.txt"),
                  f"{scope} wrong retained copy {name!r}")
            saved += 1
        elif documents and name == companion:
            check(len(content) == 4096 and content.startswith(b"\x00\x05\x16\x07\x00\x02\0\0Mac OS X        ")
                  and content[24:26] == b"\x00\x02" and content[84:88] == b"ATTR",
                  f"{scope} incomplete Save As AppleDouble")
        elif documents and name.startswith(".Mountly-save-") and name.endswith("/"):
            suffix = name[:-1].removeprefix(".Mountly-save-")
            check(content == b"" and str(uuid.UUID(suffix)).upper() == suffix,
                  f"{scope} malformed retained directory {name!r}")
            archives.add(name[:-1])
        elif (documents or placeholders in ("race", "exit", "exit-replaced")) and name.startswith("Mountly-backup-"):
            suffix = name.removeprefix("Mountly-backup-")
            check(str(uuid.UUID(suffix)).upper() == suffix, f"{scope} invalid backup name")
            backups[content] += 1
        elif placeholders and name.split("/")[-1].startswith(".Mountly-empty-"):
            parent, _, marker = name.rpartition("/")
            suffix = marker.removeprefix(".Mountly-empty-")
            token, _, proof = suffix.rpartition("-")
            check(content == b"" and len(proof) == 64 and set(proof) <= set("0123456789abcdef")
                  and str(uuid.UUID(token)).upper() == token,
                  f"{scope} unexpected placeholder {name!r}")
            retained[parent] += 1
        elif name.split("/")[-1] == ".DS_Store":
            continue
        else:
            raise RuntimeError(f"{scope} unexpected file {raw!r}")
    if documents:
        if placeholders == "document-empty":
            originals = ["Atomic", "AppKit"] + ([] if scope == "S3" else ["Direct"])
            prior = Counter(f"Initial {item}.txt\n".encode() for item in originals)
        else:
            originals = ["Atômico", "Relatório #1"] + ([] if scope == "S3" else ["Direto"])
            prior = Counter(f"Original {item}\n".encode() for item in originals)
        check(backups == prior, f"{scope} missing recovery bytes or unrecognized backup {backups}")
        check(companion in seen, f"{scope} missing AppleDouble from Save As")
        if scope == "S3":
            check(not archives and not retained, "S3 unexpected retained folders")
        elif placeholders == "document-empty":
            check(len(archives) == 2 and set(retained) <= archives and sum(retained.values()) == 1,
                  f"{scope} unrecognized empty-save reservations {retained}")
        else:
            check(len(archives) == 2 and set(retained) == archives | {""}
                  and sorted(retained[folder] for folder in archives) == [1, 2] and retained[""] == 2,
                  f"{scope} unexpected retained folder contents {retained}")
    elif placeholders == "archive-suffix":
        check(retained == {"Extract": 1, "Pending": 1}, f"{scope} unexpected extraction reservations {retained}")
    elif placeholders == "document-tag-conflict":
        reservations = {} if scope == "S3" else {name: 1 for name in ATTRIBUTE_CASES}
        check(retained == reservations, f"{scope} metadata conflict reservations {retained}")
    elif placeholders == "document-tags":
        folders = {n[:-1] for n in expected if n.startswith(".Mountly-save-") and n.endswith("/")}
        reservations = {} if scope == "S3" else {"": 7, next(iter(folders)): 2}
        check(retained == reservations, f"{scope} tagged save reservations {retained}")
    elif placeholders == "document-interrupt":
        # Each ordinary stage overwrites one empty placeholder. So do both
        # revisions of empty.txt and replay.txt. A zero-byte edit skips PUT 2.
        count = len(INTERRUPTED_EDITS) + 2 * 2
        check(retained == {"": count, "(A Document Being Saved By Example)": 1},
              f"{scope} unexpected save reservation count {retained}")
    elif placeholders == "editor-race":
        amounts = {}
        if scope != "S3":
            for label in EDITOR_CONFLICTS:
                amounts[label] = 1
                amounts[label + "/(A Document Being Saved By Mountly Editor)"] = 2
        check(retained == amounts, f"{scope} incorrect editor conflict reservations {retained}")
    elif placeholders == "editor":
        folders = {n[:-1] for n in expected if n.startswith(".Mountly-save-") and n.endswith("/")}
        amounts = {} if scope == "S3" else {"": 1, **{path: 2 for path in folders}}
        check(retained == amounts, f"{scope} incorrect editor reservations {retained}")
    elif placeholders in ("exit", "exit-replaced"):
        # The helper reopened an empty file before writing a prefix.
        # A non-S3 server retains that first unmodified empty file.
        prior = {} if scope == "S3" else {b"": 1}
        # The visible paste has its own verified empty reservation.
        count = 3 if scope == "WebDAV" and placeholders == "exit-replaced" else 1
        markers = {} if scope == "S3" else {"": count}
        check(retained == markers and backups == prior,
              f"{scope} reservation or backup mismatch after interruption")
    elif placeholders == "race":
        check(retained == {"": 2} and backups == {b"": 1, b"from here": 2, b"first edit": 1},
              f"{scope} lost an original or a creation record")
    elif placeholders == "archive":
        amounts = {} if scope == "S3" else {
            "": 1, "Extract/Álbum": 2, "Extract/Álbum/Imagens 📸": 1,
            "Extract/__MACOSX/Álbum": 4, "Extract/__MACOSX/Álbum/Imagens 📸": 2,
        }
        check(retained == amounts, f"{scope} archive reservations {retained}")
    elif placeholders == "sequential":
        check(retained == {"": 2}, f"{scope} wrong sequential reservations {retained}")
    elif placeholders == "same-folder":
        check(retained == {"": 2}, f"{scope} unexpected duplicate reservations {retained}")
    elif placeholders == "gestures":
        amounts = {"": 2 if "Revisado.bin" in expected else 1}
        if "Entrada/" in expected:
            amounts = {"Entrada": 1, "Entrada/Árvore (1)/Dados": 1}
        check(retained == amounts, f"{scope} incorrect gesture reservations {retained}")
    elif placeholders == "attachments":
        check(retained == {"": 2}, f"{scope} unexpected attachment reservations {retained}")
    elif placeholders == "companions":
        check(retained == {"": 1}, f"{scope} unexpected reservations")
    elif placeholders == "occupied":
        check(saved == 1 and retained == ({"": 1} if scope == "WebDAV" else {}),
              f"{scope} unexpected retained copies {saved}, reservations {retained}")
    elif placeholders == "actions":
        check(retained == {"Trabalho": 2}, f"{scope} incorrect duplicate reservations {retained}")
    elif placeholders == "package-race":
        reservations = {} if scope == "S3" else {package_paths(case)[2]: 1 for case in PACKAGE_RACES}
        check(retained == reservations, f"{scope} package conflict reservations {retained}")
    elif placeholders == "package":
        if scope == "S3":
            check(not retained, "unexpected S3 package reservations")
        else:
            for name in ("Source", "Atomic", "Editor", "New", "SaveAs"):
                check(retained.pop(name + ".rtfd", 0) == 2, f"{scope} wrong {name} reservation count")
            check(not retained, f"{scope} extra package reservations {retained}")
    elif placeholders in ("return", "rename"):
        top = "Archive/Novo nome #1" if placeholders == "rename" else "De volta"
        check(retained == {top: 3, top + "/Dados São José": 1, top + "/Rascunho.rtfd": 2},
              f"{scope} wrong server reservations {retained}")
    elif placeholders:
        folders = {"Upload", "Between"}
        check(retained == Counter(folders | {f + "/Árvore (1)/Dados" for f in folders}),
              f"{scope} expected exactly four protected empty placeholders, got {retained}")
    check(not expected.keys() - seen, f"{scope} missing {expected.keys() - seen}")


def previous_version(store, name, original):
    key = "Finder-S3/" + name
    versions = store.list_object_versions(Bucket=BUCKET, Prefix=key)
    earlier = [row for row in versions.get("Versions", [])
               if row["Key"] == key and not row["IsLatest"]]
    check(len(earlier) == 1,
          f"S3 {name} expected one prior version after replacement, found {len(earlier)}")
    check(store.get_object(
        Bucket=BUCKET, Key=key, VersionId=earlier[0]["VersionId"]
    )["Body"].read() == original, f"S3 previous version of {name} has different bytes")


def sources_for_archive():
    # Keep the compressed file larger than a read block too.
    album = {
        "Álbum/Café + 50% #.txt": "Mac → volume → Mac\n".encode(),
        "Álbum/Imagens 📸/Amostra.bin": random.Random(289).randbytes((2 << 20) + 23),
        "Álbum/Imagens 📸/vazio.txt": b"",
        "Álbum/.oculto": b"hidden",
        "Álbum/Sem arquivos/": b"",
    }
    expected = {f"Index/sample-{i:04d}.txt": b"" for i in range(520)}
    return album, {**expected, **album, "Extract/": b""}


def verify_ditto_zip(kind, body, album):
    contents = []
    attributes = {}
    seen = set()
    members = {key.rstrip("/") for key in album}
    members.update(str(Path(key).parent) for key in album)
    with zipfile.ZipFile(io.BytesIO(body)) as archive:
        check(archive.testzip() is None, f"{kind} archive CRC mismatch")
        for item in archive.infolist():
            # ditto can write decomposed UTF-8 without setting language bit 11.
            # zipfile otherwise interprets the exact legacy bytes as CP437.
            name = item.filename
            if not item.flag_bits & 0x800:
                name = name.encode("cp437").decode("utf-8")
            name = unicodedata.normalize("NFC", name)
            check(name not in seen, f"{kind} duplicate ZIP member {name!r}")
            seen.add(name)
            payload = archive.read(item)
            if not name.startswith("__MACOSX/"):
                contents.append((name, payload))
                continue
            relative = Path(name.removeprefix("__MACOSX/"))
            if item.is_dir():
                check(not payload and (relative == Path(".") or str(relative) in members),
                      f"{kind} unexpected ZIP folder {name!r}")
                continue
            paired = (relative.parent / relative.name.removeprefix("._")).as_posix()
            check(relative.name.startswith("._") and paired in members and paired not in attributes
                  and payload.startswith(b"\x00\x05\x16\x07\x00\x02\0\0Mac OS X        ")
                  and payload[84:88] == b"ATTR", f"{kind} unexpected ZIP companion {name!r}")
            attributes[paired] = payload
    verify("ZIP " + kind, contents, album)
    return attributes


def verify_archive(kind, target, entries, guarded):
    raw = list(entries)
    album, expected = sources_for_archive()
    name = "Cópia + #1.zip"
    packed = [body for path, body in raw if unicodedata.normalize("NFC", path) == name]
    check(len(packed) == 1 and len(packed[0]) > 2 << 20, f"{kind} incomplete or missing archive")
    expected[name] = packed[0]
    expected.update({"Extract/" + key: data for key, data in album.items()})
    attributes = verify_ditto_zip(kind, packed[0], album)
    if guarded:
        for paired, payload in attributes.items():
            path = Path(paired)
            scratch = path.parent / ("._" + path.name + "__")
            expected["Extract/__MACOSX/" + scratch.as_posix()] = payload
    expected["Extract/__MACOSX/Álbum/Imagens 📸/"] = b""
    local = {**album, **{key.replace("Álbum/", "Returned/", 1): value for key, value in album.items()}}
    extracted = target / ("Archive-" + kind)
    verify("Archive from " + kind, observed_disk(extracted), local)
    for folder in ("Álbum", "Returned"):
        # Read-only is a property of the source mount. Ordinary copies
        # and folders extracted by ditto must remain owner-writable.
        for item in (folder, folder + "/Café + 50% #.txt"):
            check((extracted / item).stat().st_mode & 0o200, f"{kind} read-only copy {item}")
    verify(kind, raw, expected, placeholders="archive")
    print("PASS CRC, re-extraction, original and returned folder", kind, flush=True)


def prepare_editor(target):
    editor = target / "Mountly Editor"
    source = Path(__file__).resolve().with_name("finder_editor.swift")
    subprocess.run(["xcrun", "swiftc", "-parse-as-library", "-swift-version", "6",
                    source, source.parent.parent / "Sources/MountCore/MacAttributeValue.swift",
                    "-o", editor], check=True, timeout=120)
    subprocess.run([editor], check=True, timeout=75)


def run_finder(target, env, timeout=420):
    command = ["swift", "test", "--filter", "finderRoundTripLab"]
    if env.get("MOUNTLY_THREAD_SANITIZER") == "1":
        command += ["--scratch-path", ".build/tsan-rc", "--sanitize=thread"]
    return subprocess.run(command, env=dict(env, MOUNTLY_ROUNDTRIP_ROOT=str(target)), timeout=timeout)


def check_source_paths(target, root, store, env):
    put_server(root, store, "S3", {"Control.txt": b"original"})
    run_finder(target, env).check_returncode()
    sizes = [*range(0, 769, 16), 56]
    expected = {"Control.txt": b"original"}
    for size in sizes:
        folder = f"Caso-{size}/"
        expected[folder + "Nota.txt"] = f"fixture {size}".encode()
        expected[folder + "Vazia/"] = b""
    verify("S3", observed_server(root, store, "S3"), expected)
    pages = store.get_paginator("list_object_versions").paginate(Bucket=BUCKET, Prefix="Finder-S3/")
    for page in pages:
        check(not page.get("DeleteMarkers"), "Unexpected deletion during a fresh copy")
        for row in page.get("Versions", []):
            key = row["Key"].removeprefix("Finder-S3/")
            check(key in expected or key.endswith("/") and any(name.startswith(key) for name in expected),
                  "Unexpected version created during a fresh copy")
    print("PASS", len(sizes), "source paths, empty folders, originals and S3 history")


def check_spellings(target, root, env):
    # The punctuation and combining mark form one grapheme. Escaping only
    # whole Swift Characters would leave malformed DAV XML.
    names = ["Nota &\u0301 #1.txt", "Sinal <\u0301 + >\u0301.txt", "Vizinho.txt"]
    # More than 512 children exercise the streamed listing, across buffers.
    names.extend(f"Row-{i}-&\u0301.txt" for i in range(512))
    directory = root / "Finder-SFTP" / "Graphemes"
    originals = {name: f"Row {i}".encode() for i, name in enumerate(names)}
    put_disk(directory, originals)
    folders = (("Páginas", 5001), (unicodedata.normalize("NFD", "Canções"), 1))
    for name, count in folders:
        directory = root / "Finder-SFTP" / name
        directory.mkdir(parents=True)
        for i in range(count):
            (directory / f"file-{i:04d}").touch()
    run_finder(target, env).check_returncode()
    verify("combining marks", observed_disk(root / "Finder-SFTP" / "Graphemes"), originals)
    for name, count in folders:
        directory = root / "Finder-SFTP" / name
        names = {path.name for path in directory.iterdir()}
        originals = {f"file-{i:04d}" for i in range(count)}
        check(originals <= names and len(names) == count + 2, "Unexpected spelling inventory")
        check(all(n.startswith(".Mountly-empty-") and (directory / n).stat().st_size == 0
                  for n in names - originals), "Missing or unexpected server reservations")


def verify_gesture_local(folder, expected):
    """Check the entire visible workspace without opening unrelated files."""
    def items(path, prefix=""):
        check(not path.is_symlink() and path.is_dir(), "Missing or replaced gesture folder")
        for child in path.iterdir():
            check(not child.is_symlink(), "Unexpected link in gesture lab")
            name = prefix + unicodedata.normalize("NFC", child.name)
            if child.is_dir():
                name += "/"
                check(any(key.startswith(name) for key in expected), "Unexpected local folder")
                yield name, b""
                yield from items(child, name)
            else:
                check(child.is_file(), "Unexpected special file")
                if child.name == ".DS_Store":
                    continue
                check(name in expected, "Unexpected local file")
                with child.open("rb") as stream:
                    yield name, stream.read(len(expected[name]) + 1)

    verify("Mac", items(folder), expected)


def launch_gestures(target, env, instructions, name=""):
    if env.get("MOUNTLY_GESTURE_CONTROL") != "1":
        print("FINDER STAGE", target / "Volumes", flush=True)
        print("Wait for", target / "ready", flush=True)
        print(instructions, flush=True)
        print("Close only the test window and create", target / "finish", flush=True)
    run_finder(target, dict(env, MOUNTLY_GESTURE_SOURCE=name), timeout=1200).check_returncode()


def retained_name(rows, original):
    parent, _, name = original.rpartition("/")
    prefix = (parent + "/" if parent else "") + "Mountly-Trash-"
    matches = [key for key, _ in rows if key.startswith(prefix) and key.endswith("-" + name)]
    check(len(matches) == 1, f"Expected one retained copy of {original}")
    token = matches[0].removeprefix(prefix).removesuffix("-" + name)
    check(str(uuid.UUID(token)).upper() == token, f"Invalid recovery name for {original}")
    return matches[0]


def gesture_same_folder(target, root, store, env):
    seeds = {}
    for kind in ("S3", "SFTP"):
        data = bytes(range(256)) * 4096 + kind.encode()
        seeds[kind] = {"Colar.bin": data + b"paste", "Duplicar.bin": b"duplicate" + data,
                       f"Controle-{kind}.txt": kind.encode()}
        put_server(root, store, kind, seeds[kind])
    versions = {name: store.head_object(Bucket=BUCKET, Key="Finder-S3/" + name)["VersionId"]
                for name in seeds["S3"]}
    launch_gestures(target, env, "On both volumes, copy and paste Colar.bin into the same folder, "
                    "then select Duplicar.bin and press Command-D.")
    verify_gesture_local(target / "Volumes", {})
    for kind, expected in seeds.items():
        rows = list(observed_server(root, store, kind))
        for stem in ("Colar", "Duplicar"):
            copies = [key for key, _ in rows if re.fullmatch(stem + r" [^/]+\.bin", key)]
            check(len(copies) == 1, f"Expected one duplicate of {stem} on {kind}")
            expected[unicodedata.normalize("NFC", copies[0])] = expected[stem + ".bin"]
        verify(kind, rows, expected, placeholders="same-folder" if kind == "SFTP" else False)
    for name, version in versions.items():
        current = store.head_object(Bucket=BUCKET, Key="Finder-S3/" + name)
        check(current["VersionId"] == version, f"Rewrote original S3 version of {name}")
    print("PASS same-folder Finder paste and duplication, four independent copies and original versions")


def gesture_outbound(target, root, store, env):
    home = target / "Volumes" / "Volta"
    home.mkdir(mode=0o700)
    stems = ("Export", "Switch")
    seeds = {}
    for kind in ("S3", "SFTP"):
        seed = {f"Controle-{kind}.txt": kind.encode()}
        for index, stem in enumerate(stems):
            name = f"{stem}-{kind}.bin"
            seed[name] = name.encode() + bytes(range(256)) * (4096 + index)
        put_server(root, store, kind, seed)
        seeds[kind] = seed
    versions = {name: store.head_object(Bucket=BUCKET, Key="Finder-S3/" + name)["VersionId"]
                for name in seeds["S3"]}
    launch_gestures(target, env, "On both volumes, use Command-C and Option-Command-V to move "
                    "Export to Volta and Switch to the other volume. Immediately copy the newly "
                    "arrived Switch file to Volta before leaving each destination.")
    verify_gesture_local(target / "Volumes",
                         {"Volta/" + key: data for seed in seeds.values() for key, data in seed.items()
                          if key.startswith(("Export-", "Switch-"))})
    for kind, peer in (("S3", "SFTP"), ("SFTP", "S3")):
        name = f"Switch-{peer}.bin"
        expected = {f"Controle-{kind}.txt": kind.encode(), name: seeds[peer][name]}
        rows = list(observed_server(root, store, kind))
        if kind == "S3":
            for original, version in versions.items():
                key = "Finder-S3/" + original
                data = store.get_object(Bucket=BUCKET, Key=key, VersionId=version)["Body"].read()
                check(data == seeds[kind][original], f"Missing previous version of {original}")
                if original.startswith("Controle-"):
                    check(store.head_object(Bucket=BUCKET, Key=key)["VersionId"] == version,
                          "Unrelated object changed")
                    continue
                expected[retained_name(rows, original)] = data
        verify(kind, rows, expected, placeholders="gestures" if kind == "SFTP" else False)
    print("PASS four outbound moves, immediate copies to Mac, exact bytes and both S3 recoveries")


def gesture_conflicts(target, root, store, env):
    local = target / "Volumes"
    incoming = "Versão que chegou do Mac\n".encode()
    move = b"Move this one synthetic file.\n"
    put_disk(local, {"Contrato.txt": incoming, "Mover.txt": move})
    existing = {folder + "/Contrato.txt": ("Original " + folder).encode()
                for folder in ("Cancelar", "Ambos", "Substituir")}
    seed = {"Controle-S3.txt": b"S3", **existing}
    put_server(root, store, "S3", seed)
    revisions = {name: store.head_object(Bucket=BUCKET, Key="Finder-S3/" + name)["VersionId"]
                 for name in existing}
    launch_gestures(target, env, "Paste Contrato.txt into each S3 folder. Stop in Cancelar, keep both "
                    "in Ambos and replace in Substituir. Move Mover.txt to the S3 root.")
    verify_gesture_local(local, {"Contrato.txt": incoming})
    rows = list(observed_server(root, store, "S3"))
    expected = {**seed, "Substituir/Contrato.txt": incoming, "Mover.txt": move}
    copies = [key for key, _ in rows if re.fullmatch(r"Ambos/Contrato[^/]+\.txt", key)]
    check(len(copies) == 1, "Expected one more copy in Ambos")
    expected[copies[0]] = incoming
    original = "Substituir/Contrato.txt"
    expected[retained_name(rows, original)] = existing[original]
    verify("S3 conflicts", rows, expected)
    for name, revision in revisions.items():
        key = "Finder-S3/" + name
        current = store.head_object(Bucket=BUCKET, Key=key)["VersionId"]
        check((revision != current) == name.startswith("Substituir/"), f"Unexpected revision for {name}")
        original = store.get_object(Bucket=BUCKET, Key=key, VersionId=revision)["Body"].read()
        check(original == existing[name], f"Missing original of {name}")
    print("PASS Finder conflict choices, original revisions, retained copy and move")


def check_gesture_versions(store, name, revisions, deleted=0):
    key = "Finder-S3/" + name
    history = store.list_object_versions(Bucket=BUCKET, Prefix=key)
    markers = [item for item in history.get("DeleteMarkers", []) if item["Key"] == key]
    check(not history["IsTruncated"] and len(markers) == deleted, f"Unexpected deletion count for {name}")
    prior = [store.get_object(Bucket=BUCKET, Key=key, VersionId=entry["VersionId"])["Body"].read()
             for entry in history.get("Versions", []) if entry["Key"] == key]
    check(Counter(prior) == Counter(revisions), f"Lost or unexpected history of {name}")


def gesture_browse(target, root, store, env):
    local = {}
    seeds = {}
    block = bytes(range(256)) * 4096
    for kind in ("S3", "SFTP"):
        archive = io.BytesIO()
        with zipfile.ZipFile(archive, "w", zipfile.ZIP_STORED) as zip_file:
            zip_file.writestr("Data.dat", block * 2)
        name = f"Read-{kind}.bin"
        payload = kind.encode() + block * 8
        seed = {f"Controle-{kind}.txt": kind.encode(), name: payload,
                f"Data-{kind}.dat": block * 4,
                f"Archive-{kind}.zip": archive.getvalue(),
                f"Preview-{kind}.txt": ("Mountly " + kind + " teste de leitura.\n").encode() * 2048}
        put_server(root, store, kind, seed)
        seeds[kind] = seed
        local[name] = payload
    print("BROWSE time_ms protocol phase LIST HEAD GET downloaded failures bridge_requests", flush=True)
    launch_gestures(target, env,
                    "On both read-only volumes, open the folder, select Preview, use Quick Look, "
                    "then copy only the Read file to the local Volumes folder.")
    for kind, seed in seeds.items():
        verify(kind, observed_server(root, store, kind), seed)
    verify_gesture_local(target / "Volumes", local)
    print("PASS Finder folder traffic, both read-only sources and both local copies")


def gesture_source_outage(target, root, store, env):
    local = target / "Volumes"
    block = bytes(range(1, 256)) * 32768
    source = {"Controle-SFTP.txt": b"SFTP", "CutLocal.bin": b"Mac" + block,
              "CutRemote.bin": b"S3" + block[::-1]}
    bucket = {"Controle-S3.txt": b"S3"}
    put_server(root, store, "S3", bucket)
    put_server(root, store, "SFTP", source)
    retry = env["MOUNTLY_GESTURE_EXTRA"] == "source-resume"
    next_step = ("Create peer-request next to ready. Wait for peer-ready, then repeat both moves."
                 if retry else "Leave both sources in place.")
    launch_gestures(target, env,
                    "Move CutLocal.bin from SFTP to Volumes and CutRemote.bin from SFTP to S3. "
                    "Dismiss both errors. " + next_step)
    rows = list(observed_server(root, store, "S3"))
    expected = dict(bucket)
    versions = []
    # Finder can reserve a zero-byte key before the first byte arrives.
    # It removes that reservation under the configured trash policy.
    protected = [name for name, _ in rows if name.startswith("Mountly-Trash-")]
    if protected:
        retained = retained_name(rows, "CutRemote.bin")
        expected[retained] = b""
        check_gesture_versions(store, retained, [b""])
        versions.append(b"")
    local_files = {}
    if retry:
        local_files["CutLocal.bin"] = source.pop("CutLocal.bin")
        expected["CutRemote.bin"] = source.pop("CutRemote.bin")
        versions.extend([b"", expected["CutRemote.bin"]])
    verify("SFTP", observed_server(root, store, "SFTP"), source)
    verify_gesture_local(local, local_files)
    verify("S3", rows, expected)
    check_gesture_versions(store, "CutRemote.bin", versions, deleted=len(protected))
    print("PASS SFTP interrupted moves, exact sources and destinations, protected reservations",
          len(protected), "retry", retry)


def gesture_move_errors(target, root, store, env):
    local = target / "Volumes"
    late = b"Mac" + bytes(range(256)) * 12288
    cross = b"SFTP" + bytes(reversed(range(256))) * 12288
    guard = b"Guard" + bytes(range(256)) * 4096
    peers = {"Late.bin": b"another Mac", "Cross.bin": b"another client"}
    source = {"Controle-SFTP.txt": b"SFTP", "Guard.bin": guard, "Cross.bin": cross}
    bucket = {"Controle-S3.txt": b"S3"}
    put_disk(target / "Peers", peers)
    put_disk(local, {"Late.bin": late})
    put_server(root, store, "S3", bucket)
    put_server(root, store, "SFTP", source)
    launch_gestures(target, env,
                    "Move Guard.bin from SFTP to Volumes, Late.bin from Volumes to S3, "
                    "and Cross.bin from SFTP to S3. Close any errors without retrying.")
    for name, data in (("Late.bin", late), ("Cross.bin", cross)):
        rescue = target / ("Recovered-" + name)
        check(not rescue.is_symlink() and rescue.is_file() and rescue.read_bytes() == data,
              f"Recovered edit differs for {name}")
        check_gesture_versions(store, name, [b"", peers[name]])
    verify("SFTP", observed_server(root, store, "SFTP"), source)
    verify("S3", observed_server(root, store, "S3"), {**bucket, **peers})
    kept = {"Guard.bin": guard}
    if (local / "Late.bin").exists():
        kept["Late.bin"] = late
    verify_gesture_local(local, kept)
    print("PASS failed moves, protected SFTP originals, S3 peers and verified exports. Mac kept", sorted(kept))


def gesture_retry(target, root, store, env):
    local = target / "Volumes"
    sources = {name + ".bin": bytes([n]) * 3_145_733
               for n, name in enumerate(("Before", "Prefix", "Peer"), 65)}
    put_disk(local, sources)
    seed = {"Controle-S3.txt": b"S3"}
    if env.get("MOUNTLY_GESTURE_CONTROL") == "1":
        seed["Refresh.bin"] = b"draft"
    put_server(root, store, "S3", seed)
    if "Refresh.bin" in seed:
        seed["Refresh.bin"] = b"another Mac"
    launch_gestures(target, env,
                    "Paste Before.bin twice (Stop, then Keep Both). Replace Prefix.bin. "
                    "With the Peer.bin Replace prompt open, create peer-request beside ready. "
                    "Wait for peer-ready, choose Replace, then close the error.")
    verify_gesture_local(local, sources)
    rows = list(observed_server(root, store, "S3"))
    copies = [key for key, _ in rows if re.fullmatch(r"Before[^/]+\.bin", key)]
    check(len(copies) == 1, "Expected one full retry beside the empty original")
    expected = {**seed, "Before.bin": b"", copies[0]: sources["Before.bin"],
                "Prefix.bin": sources["Prefix.bin"], "Peer.bin": b"another Mac"}
    expected[retained_name(rows, "Prefix.bin")] = sources["Prefix.bin"][:131073]
    verify("S3 retry", rows, expected)
    for name, revisions in {"Before.bin": [b""],
                            "Peer.bin": [b"", sources["Peer.bin"][:131073], b"another Mac"]}.items():
        check_gesture_versions(store, name, revisions)
    print("PASS retry after interruption, retained prefix, rejected stale Replace and peer history")


def run_gestures(target, root, store, env):
    """Compare both server namespaces after a physical Finder interaction."""
    control = env.get("MOUNTLY_GESTURE_CONTROL") == "1"
    extra = env.get("MOUNTLY_GESTURE_EXTRA", "")
    local = target / "Volumes"
    local.mkdir(mode=0o700)
    if extra == "browse":
        return gesture_browse(target, root, store, env)
    if extra in ("source-outage", "source-resume"):
        return gesture_source_outage(target, root, store, env)
    if extra == "move-errors":
        return gesture_move_errors(target, root, store, env)
    if extra == "retry":
        return gesture_retry(target, root, store, env)
    if extra == "outbound":
        return gesture_outbound(target, root, store, env)
    if extra == "same-folder":
        return gesture_same_folder(target, root, store, env)
    if extra == "conflicts":
        return gesture_conflicts(target, root, store, env)
    check(extra in ("", "duplicate", "selection"), "Unknown Finder gesture")
    name = "São + 50% #1.bin"
    data = bytes(range(256)) * 8192 + b"Mountly Finder!"
    multiple = extra == "selection"
    originals = selection("Mac") if multiple else {name: data}
    origin = local / "Origem" if multiple else local
    put_disk(origin, originals)
    (local / "Volta").mkdir(mode=0o700)
    seeds = {kind: {f"Controle-{kind}.txt": kind.encode()} for kind in ("S3", "SFTP")}
    for kind, seed in seeds.items():
        if multiple:
            seed["Entrada/"] = b""
        put_server(root, store, kind, seed)
    instructions = "Copy Mac -> S3 -> SFTP -> Volta."
    if multiple:
        instructions += " Copy all items from Origem via both Entrada folders."
    if extra == "duplicate":
        instructions += " On SFTP duplicate the file and rename the duplicate to Revisado.bin."
    launch_gestures(target, env, instructions, name)
    sources = {("Origem/" if multiple else "") + key: body for key, body in originals.items()}
    copies = {"Volta/" + key: body for key, body in originals.items()}
    verify_gesture_local(local, {**sources, **copies})
    for kind, seed in seeds.items():
        prefix = "Entrada/" if multiple else ""
        expected = {**seed, **{prefix + key: content for key, content in originals.items()}}
        if kind == "SFTP" and extra == "duplicate":
            expected["Revisado.bin"] = data
        verify(kind, observed_server(root, store, kind), expected,
               placeholders="gestures" if kind == "SFTP" else False)
        print("PASS", kind, "after eject", len(expected), "files")
    print("PASS Finder gestures", "control" if control else "interactive", extra,
          sum(map(len, originals.values())),
          "bytes, both servers and original intact")


def run(base, root, store, env):
    # The fixture workspace checks for remaining mounts before cleanup.
    # Never recurse into the mount points from a TemporaryDirectory cleanup.
    target = Path(tempfile.mkdtemp(prefix="mountly-finder-", dir=base))
    mode = env["MOUNTLY_FINDER_ROUNDTRIP"]
    rounds = None
    focus = None
    if mode == "editor":
        focus = env.get("MOUNTLY_EDITOR_FOCUS")
        check(focus is None or focus in DIRECT, "Unknown editor provider")
        if "MOUNTLY_EDITOR_ROUNDS" in env:
            rounds = int(env["MOUNTLY_EDITOR_ROUNDS"])
            check(1 <= rounds <= 40, "Expected 1 to 40 AppKit rounds")
    if mode in ("editor", "editor-race"):
        prepare_editor(target)
    if mode == "continuation":
        continuation = {
            "Block": b"m" * 4096, "Small": b"m" * 4101, "._Report": b"m" * 265955, "Large": b"m" * ((2 << 20) + 283),
            "Changed": b"m" * 265955,
        }
        # This object predates versioning. Its null version must not
        # authorize reuse, even with the same strong ETag and length.
        put_server(root, store, "S3", {"Unversioned": continuation["Large"]})
    bulk = env.get("MOUNTLY_FINDER_BULK_READ")
    if bulk:
        check(mode == "document" and bulk in ("all", *DIRECT), "Expected a bulk document run")
        batch = {f"item-{n:04d}.txt": f"Item {n}\n".encode() for n in range(520)}
    check(mode == "visibility" or mode in ROUNDTRIPS, "Unknown roundtrip")
    if env.get("MOUNTLY_FINDER_S3_UNVERSIONED") == "1":
        check(mode in ("copy", "metadata", "return"), "Unversioned test requires a copy")
    elif mode in ROUNDTRIPS:
        store.put_bucket_versioning(Bucket=BUCKET, VersioningConfiguration={"Status": "Enabled"})
    if mode == "source-paths":
        return check_source_paths(target, root, store, env)
    if mode == "spellings":
        return check_spellings(target, root, env)
    if mode == "gestures":
        return run_gestures(target, root, store, env)
    if mode == "sequential":
        streams = {"Amostra + #1.bin": selection("Mac")["Amostra + #1.bin"],
                   "Outra.bin": bytes(reversed(range(256))) * 8192 + b"second"}
        put_disk(target, streams)
    elif mode == "attachments":
        attachments = {"Áudio + 50% #1.bin": bytes(range(256)) * 8192 + b"!", "Vazio.bin": b""}
        put_disk(target / "Input", attachments)
    elif mode == "copy":
        put_disk(target / "Input", selection("Mac"))
        # A known recent whole minute also covers December during a January run.
        copy_time = (int(time.time()) // 86400 - 2) * 86400 + 12 * 3600 + 17 * 60
        (target / "CopyTime.txt").write_text(str(copy_time), encoding="ascii")
        for name in ("vazio.txt", "Amostra + #1.bin"):
            os.utime(target / "Input" / name, (copy_time, copy_time), follow_symlinks=False)
        # Known fixture lengths let the Swift test distinguish an initial
        # zero-byte PUT from a completed selection, even on Finder errors.
        sizes = {}
        for i, kind in enumerate(DIRECT):
            sizes[kind] = {
                folder + "/" + name: len(body)
                for folder, origin in (("Upload", "Mac"), ("Between", DIRECT[i - 1]))
                for name, body in selection(origin).items() if not name.endswith("/")
            }
        (target / "CopySizes.json").write_text(json.dumps(sizes), encoding="utf-8")
    elif mode in ("return", "rename"):
        put_disk(target / "Original", tree())
        pages = root / "Finder-SFTP-pages"
        pages.mkdir()
        for index in range(5001):
            (pages / f"file-{index:04d}").touch()
    for kind in DIRECT:
        if focus and kind != focus:
            continue
        if mode == "sequential":
            seed = {"ready": b"ready"}
        elif mode == "copy":
            (target / f"Download-{kind}").mkdir()
            seed = {"Upload/": b"", "Between/": b""}
            seed.update({"Remote/" + k: v for k, v in selection(kind).items()})
        elif mode == "archive-suffix":
            seed = {"Extract/": b"", "Pending/": b""}
        elif mode == "archive":
            _, seed = sources_for_archive()
        elif mode == "attachments":
            (target / f"Download-{kind}").mkdir()
            seed = {"Occupied.bin": b"Existing"}
        elif mode == "editor-race":
            seed = {name + "/Report.txt": b"base-value" for name in EDITOR_CONFLICTS}
        elif mode == "editor":
            seed = {"Relatório #1.txt": b"Initial text\n"}
            if rounds:
                seed = {f"Round-{index}/" + name: body
                        for index in range(rounds) for name, body in seed.items()}
        elif mode == "continuation":
            seed = dict(continuation)
            if kind == "S3":
                resumed = b"R" * ((4 << 20) + 13)
                seed.update({"Resumed.bin": resumed, "NoDigest.bin": resumed, "Peer.bin": resumed})
        elif mode == "document-tag-conflict":
            seed = {name + "/Document.txt": b"Original" for name in ATTRIBUTE_CASES if name != "fresh"}
            seed["fresh/"] = b""
            seed["ordinary/._Document.txt"] = b"An unrelated file"
        elif mode == "document-empty":
            seed = {name + ".txt": f"Initial {name}.txt\n".encode()
                    for name in ("Direct", "Atomic", "AppKit", "Source")}
        elif mode == "document-interrupt":
            seed = {key + ".txt": b"Original" for key in INTERRUPTED_EDITS}
            seed.update({"empty.txt": b"", "replay.txt": b"first version"})
            seed.update({key + ".txt": b"Original" for key in INTERRUPTED_EMPTY})
        elif mode == "document-race":
            seed = {"Atomic.txt": b"base-value", "Report.txt": b"base-value"}
        elif mode == "document":
            seed = {name + ".txt": f"Original {name}\n".encode()
                    for name in ("Direto", "Atômico", "Base", "Relatório #1")}
            if bulk in ("all", kind):
                seed.update({"Batch/" + name: body for name, body in batch.items()})
        elif mode == "occupied":
            seed = {"Contrato.txt": b"Previous remote version\n"}
        elif mode == "actions":
            body = ("A copy from " + kind + "\n").encode()
            seed = {"Trabalho/Relatório + #1.txt": body, "Arquivo/": b""}
        elif mode == "rename" and kind != "S3":
            seed = {"ready": b"ready", "Archive/": b""}
        elif mode in ("interrupted-copy", "return", "rename", "package", "package-race", "document-tags", "race", "companions", "conflict", "flush", "move-failure", "metadata"):
            seed = {"ready": b"ready"}
        else:
            seed = {LEAF: b"Finder fixture"}
            if mode == "visibility" and kind == "S3":
                seed["Stalled/Check.txt"] = b"held"
        put_server(root, store, kind, seed)
        if mode == "copy" and kind in ("FTP", "FTPS", "FTPS-Implicit", "SFTP"):
            for name in ("vazio.txt", "Amostra + #1.bin"):
                item = root / f"Finder-{kind}" / "Remote" / name
                os.utime(item, (copy_time, copy_time), follow_symlinks=False)
        if mode == "continuation" and kind != "S3":
            match_finder_timestamp(root / f"Finder-{kind}" / "Changed")
    timeout = 1200 if bulk else 420
    if rounds:
        timeout = max(timeout, 90 + 2 * max(180, rounds * 15) * (1 if focus else len(DIRECT)))
    result = run_finder(target, env, timeout=timeout)
    if result.returncode:
        print(f"Finder {mode} Swift run failed ({result.returncode}). "
              "Checking the remaining server state after an incomplete test.", flush=True)
    # No inspection of mount points, even on failure. Read local destinations
    # and the servers' objects directly, after the Swift process has exited.
    errors = []
    if mode == "attachments":
        verify("Mac originals", observed_disk(target / "Input"), attachments)
    elif mode == "copy":
        verify("Mac input", observed_disk(target / "Input"), selection("Mac"))
    elif mode in ("return", "rename"):
        verify("Original directory", observed_disk(target / "Original"), tree())
    for i, kind in enumerate(DIRECT):
        if focus and kind != focus:
            continue
        replace = (mode == "occupied" and env.get("MOUNTLY_FINDER_NATIVE") == "1"
                   and kind in ("S3", "WebDAV"))
        if mode == "sequential":
            expected = {"ready": b"ready", **streams}
            for name, original in streams.items():
                try:
                    check((target / name).read_bytes() == original, f"Original changed for {name}")
                    check((target / f"{kind}-{name}").read_bytes() == original,
                          f"{kind} immediate copy changed for {name}")
                except (RuntimeError, OSError) as exc:
                    errors.append(str(exc))
        elif mode == "copy":
            expected = {}
            for folder, origin in (("Remote", kind), ("Upload", "Mac"), ("Between", DIRECT[i-1])):
                expected.update({folder + "/" + k: v for k, v in selection(origin).items()})
            for name, origin in ((f"Download-{kind}", kind), (f"Readback-{kind}-Upload", "Mac"),
                                 (f"Readback-{kind}-Between", DIRECT[i-1])):
                try:
                    verify(name, observed_disk(target / name), selection(origin))
                except (RuntimeError, OSError) as exc:
                    errors.append(str(exc))
        elif mode == "archive-suffix":
            expected = {}
            for folder in ("Extract", "Pending"):
                expected[folder + "/"] = b""
                expected[folder + "/Amostra.bin"] = bytes(range(256)) * 16384 + b"!"
                recovered = target / f"{kind}-{folder}-recovered.bin"
                if not recovered.is_file() or recovered.read_bytes() != b"unsaved edit":
                    errors.append(f"{kind} {folder} failed to recover the rejected write")
        elif mode == "archive":
            try:
                verify_archive(kind, target, observed_server(root, store, kind),
                               env.get("MOUNTLY_FINDER_GUARD") == "1")
            except (RuntimeError, OSError, zipfile.BadZipFile) as exc:
                errors.append(str(exc))
            continue
        elif mode == "attachments":
            expected = {**attachments, "Gráfico 📈.bin": "Exportação sob demanda\n".encode(),
                        "Occupied.bin": b"Existing"}
            try:
                verify("Attachments from " + kind, observed_disk(target / f"Download-{kind}"), expected)
            except (RuntimeError, OSError) as exc:
                errors.append(str(exc))
        elif mode == "document-empty":
            expected = {name + ".txt": b"" for name in ("Direct", "Atomic", "AppKit", "New", "Blank")}
            expected["Source.txt"] = b"Initial Source.txt\n"
            if kind == "S3":
                previous_version(store, "Direct.txt", b"Initial Direct.txt\n")
        elif mode == "document-interrupt":
            folder = "(A Document Being Saved By Example)"
            peer = b"W" * 131073
            expected = {"Saved.txt": b"Saved copy", folder + "/Peer.bin": peer,
                        folder + "/Before.bin": peer, folder + "/Move.bin": peer}
            for case in INTERRUPTED_EMPTY:
                name = case + ".txt"
                expected[name] = b"Modified" if case == "zero-target" else b"Original"
                expected[name + ".sb-12345678-Abc012"] = peer if case == "zero-stage" else b""
                try:
                    check((target / f"Restored-{kind}-{name}").read_bytes() == b"",
                          f"{kind} expected an empty export for {name}")
                except (RuntimeError, OSError) as exc:
                    errors.append(str(exc))
            names = ("empty.txt", "replay.txt")
            expected.update({name: ("second edit of " + name).encode() for name in names})
            for index, key in enumerate(INTERRUPTED_EDITS):
                name = key + ".txt"
                edit = bytes([index + 1]) * len(peer)
                expected[name] = b"Original"
                expected[name + ".sb-12345678-abc123"] = peer if key == "stage" else edit
                try:
                    check((target / f"Restored-{kind}-{name}").read_bytes() == edit,
                          f"{kind} wrong edit recovered for {name}")
                except (RuntimeError, OSError) as exc:
                    errors.append(str(exc))
            rows = list(observed_server(root, store, kind))
            originals = Counter([b"", b"first version"] + [("first edit of " + n).encode() for n in names])
            for key, body in rows:
                if key.startswith("Mountly-backup-"):
                    token = key.removeprefix("Mountly-backup-")
                    check(str(uuid.UUID(token)).upper() == token, f"{kind} invalid backup name")
                    originals[body] -= 1
                    expected[key] = body
            if any(originals.values()):
                errors.append(f"{kind} wrong retained versions {originals}")
            if kind == "S3":
                keys = [name for name, _ in rows if name.startswith(folder + "/.Mountly-save-")]
                if len(keys) == 1:
                    expected[keys[0]] = b""
                else:
                    errors.append("S3 failed cleanup must retain its own marker")
            try:
                verify(kind, rows, expected, placeholders=None if kind == "S3" else mode)
            except RuntimeError as exc:
                errors.append(str(exc))
            continue
        elif mode == "document-race":
            try:
                verify_document_race(kind, observed_server(root, store, kind),
                                     env.get("MOUNTLY_FINDER_GUARD") == "1")
            except (RuntimeError, ValueError) as exc:
                errors.append(str(exc))
            for name in ("Atomic.txt", "Report.txt"):
                try:
                    actual = target / f"Recovered-{kind}-{name}"
                    check(actual.read_bytes() == f"My new edit of {name}\n".encode(),
                          f"{kind} wrong recovery for {name}")
                except (RuntimeError, OSError) as exc:
                    errors.append(str(exc))
            continue
        elif mode == "document":
            expected = {name + ".txt": f"Conteúdo de {name} · edição nova\n".encode()
                        for name in ("Direto", "Novo", "Atômico", "Outro", "Relatório #1")}
            expected["Base.txt"] = b"Original Base\n"
            if bulk in ("all", kind):
                expected.update({"Batch/" + name: body for name, body in batch.items()})
                try:
                    verify("Mac batch from " + kind, observed_disk(target / ("Batch-" + kind)), batch)
                except (RuntimeError, OSError) as exc:
                    errors.append(str(exc))
            if kind == "S3":
                previous_version(store, "Direto.txt", b"Original Direto\n")
        elif mode == "editor-race":
            try:
                verify_editor_race(kind, target, observed_server(root, store, kind))
            except (RuntimeError, OSError) as exc:
                errors.append(str(exc))
            continue
        elif mode == "editor":
            try:
                rows = list(observed_server(root, store, kind))
                if rounds:
                    prefixes = [f"Round-{index}/" for index in range(rounds)]
                    check(all(name.startswith(tuple(prefixes)) for name, _ in rows),
                          f"{kind} unexpected file outside an AppKit round")
                    for prefix in prefixes:
                        verify_editor(kind, [(name.removeprefix(prefix), data)
                                             for name, data in rows
                                             if name.startswith(prefix) and name != prefix])
                else:
                    verify_editor(kind, rows)
            except (RuntimeError, OSError) as exc:
                errors.append(str(exc))
            continue
        elif mode == "interrupted-copy":
            try:
                verify_interrupted(kind, target, observed_server(root, store, kind),
                                   env.get("MOUNTLY_FINDER_NATIVE") == "1")
            except (RuntimeError, OSError) as exc:
                errors.append(str(exc))
            continue
        elif mode == "occupied":
            check((target / "Contrato.txt").read_bytes() == b"The incoming version, a new text.\n",
                  "Local source changed during name conflict")
            expected = {"Contrato.txt": (b"The incoming version, a new text.\n" if replace
                                         else b"Previous remote version\n")}
        elif mode == "actions":
            body = ("A copy from " + kind + "\n").encode()
            expected = {"Trabalho/Relatório + #1.txt": body, "Trabalho/Outra cópia.txt": body,
                        "Arquivo/Relatório d'hoje \"2\".txt": body, "Arquivo/": b""}
        elif mode in ("return", "rename"):
            moved = mode == "rename" and kind != "S3"
            returned = tree("Novo nome #1") if moved else tree()
            expected = {"ready": b"ready", **tree("Archive/Novo nome #1")} if moved else {"ready": b"ready", **returned}
            try:
                verify("Mac return from " + kind, observed_disk(target / f"Returned-{kind}"), returned)
            except (RuntimeError, OSError) as exc:
                errors.append(str(exc))
        elif mode in ("package", "package-race"):
            inspect = verify_package_races if mode == "package-race" else verify_packages
            try:
                inspect(kind, target, observed_server(root, store, kind))
            except (RuntimeError, OSError) as exc:
                errors.append(str(exc))
            continue
        elif mode == "continuation":
            expected = dict(continuation)
            original = expected["Changed"]
            expected["Changed"] = original[:12] + b"l" + original[13:]
            if kind == "FTP" and env.get("MOUNTLY_NATIVE_REVALIDATION") == "1":
                check((target / "Date-copy-FTP").read_bytes() == expected["Changed"],
                      "Stale FTP copy after macOS cache expiry")
            if kind == "S3":
                rows = list(observed_server(root, store, kind))
                retained = retained_name(rows, "Resumed.bin")
                expected.update({"Unversioned": continuation["Large"],
                                 retained: resumed, "NoDigest.bin": resumed,
                                 "Peer.bin": resumed[:16] + b"S" + resumed[17:]})
        elif mode == "document-tag-conflict":
            try:
                verify_attribute_conflicts(kind, target, observed_server(root, store, kind))
            except (RuntimeError, OSError) as exc:
                errors.append(str(exc))
            continue
        elif mode == "document-tags":
            try:
                verify_tagged_documents(target, store, kind, observed_server(root, store, kind))
            except (RuntimeError, OSError) as exc:
                errors.append(str(exc))
            continue
        elif mode == "metadata":
            name = "Notas + #.txt"
            payload = b"a document with Mac metadata"
            rows = list(observed_server(root, store, kind))
            try:
                fork = next((data for key, data in rows if key == "._" + name), None)
                check(fork is not None and b"T" * 70001 in fork and b"org.mountly.example" in fork
                      and b"com.apple.metadata:_kMDItemUserTags" in fork,
                      f"{kind} missing resource fork, custom attribute or Finder tag")
                check((target / ("Mac-" + kind) / name).read_bytes() == payload,
                      f"{kind} missing payload after eject")
                check(any(key == name and data == payload for key,data in rows), f"{kind} wrong server payload")
                counts = {"empty": 0, "metadata": 0}
                for key, data in rows:
                    if key in ("ready", name, "._" + name):
                        continue
                    if key.startswith(".Mountly-empty-") and data == b"":
                        counts["empty"] += 1
                    elif key.startswith(".Mountly-metadata-") and b"T" * 70001 in data:
                        counts["metadata"] += 1
                    else:
                        raise RuntimeError(f"{kind} unexpected extra file {key!r} ({len(data)} bytes)")
                print("Metadata companions", kind, counts)
            except (RuntimeError, OSError) as exc:
                errors.append(str(exc))
            continue
        elif mode in ("conflict", "flush", "move-failure"):
            expected = {"ready": b"ready", "Writing.bin": b"from another Mac"}
            if mode != "conflict":
                recovered = target / f"Recovered-{kind}.bin"
                try:
                    check(recovered.read_bytes() == b"b" * 131073, f"{kind} recovery bytes changed")
                except (RuntimeError, OSError) as exc:
                    errors.append(str(exc))
        elif mode == "companions":
            expected = {"ready": b"ready", "._Peer": b"changes elsewhere", "._Empty": b"",
                        "Created.txt": b"copied"}
            kept = ("Document", "Mixed", "WithInfo", "WithResource", "UnknownSize")
            expected.update({x + "/": b"" for x in ("Progress", "Empty", "Peer", *kept)})
            for name in kept:
                path = target / f"{name}-{kind}.expected"
                if path.is_file():
                    expected["._" + name] = path.read_bytes()
                else:
                    errors.append(f"{kind} missing independent expectation for {name}")
        elif mode == "race":
            expected = {"ready": b"ready", "document": b"saved", "woke-up": b"",
                        "reviewed-update": b"second edit"}
            expected.update({key: b"from peer" for key in (
                "occupied", "before-lock", "during-lock", "after-close", "existing", "second-flush",
                "unlocked-MOVE", "unlocked-DELETE", "moved-from", "moved-to", "changed-since-read",
                "without-lock", "peer-after-preview")})
        else:
            expected = {LEAF: b"Finder fixture"}
            if mode == "visibility" and kind == "S3":
                expected["Stalled/Check.txt"] = b"held"
        try:
            reservations = kind != "S3" and mode in (
                "archive-suffix", "attachments", "actions", "return", "rename", "race", "copy", "sequential", "companions",
            )
            verify(kind, observed_server(root, store, kind), expected,
                   placeholders=mode if mode in ("document", "document-empty") or replace or reservations else None)
        except RuntimeError as exc:
            errors.append(str(exc))
    check(not errors, "\n".join(errors))
    result.check_returncode()
    if mode == "archive-suffix":
        print("PASS Finder archive-suffix", len(DIRECT), "providers, original and recovered edit")
    elif mode == "package-race":
        print("PASS Finder package-race", len(DIRECT) - 1, "providers, S3 untouched")
    elif mode == "editor" and (focus or rounds):
        print("PASS Finder editor", focus or "all providers", rounds or 1, "rounds per provider")
    else:
        print("PASS Finder", mode, len(DIRECT), "providers, all bytes and empty folders after eject")
