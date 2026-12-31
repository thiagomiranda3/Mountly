"""Disposable macOS mounts, with independent server-side checks."""
from collections import Counter
from pathlib import Path
import subprocess
import tempfile
import unicodedata
import uuid

from fixture_protocols import DIRECT
from vault_fixture import check

BUCKET = "mountly-test"
LEAF = "Studio/Localização + #1.txt"
EMPTY = "Árvore (1)/Pasta vazia/"


def tree():
    return {"De volta/" + key: value for key, value in {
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


def verify(scope, entries, expected, *, placeholders=False):
    # The Finder and the Mac file system can return different Unicode forms.
    seen = set()
    retained = Counter()
    backups = Counter()
    saved = 0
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
        elif placeholders == "race" and name.startswith("Mountly-backup-"):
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
    if placeholders == "race":
        check(retained == {"": 2} and backups == {b"": 1, b"from here": 2, b"first edit": 1},
              f"{scope} lost an original or a creation record")
    elif placeholders == "companions":
        check(retained == {"": 1}, f"{scope} unexpected reservations")
    elif placeholders == "occupied":
        check(saved == 1 and retained == ({"": 1} if scope == "WebDAV" else {}),
              f"{scope} unexpected retained copies {saved}, reservations {retained}")
    elif placeholders == "actions":
        check(retained == {"Trabalho": 2}, f"{scope} incorrect duplicate reservations {retained}")
    elif placeholders == "return":
        check(retained == {"De volta": 3, "De volta/Dados São José": 1, "De volta/Rascunho.rtfd": 2},
              f"{scope} wrong server reservations {retained}")
    elif placeholders:
        folders = {"Upload", "Between"}
        check(retained == Counter(folders | {f + "/Árvore (1)/Dados" for f in folders}),
              f"{scope} expected exactly four protected empty placeholders, got {retained}")
    check(not expected.keys() - seen, f"{scope} missing {expected.keys() - seen}")


def run(base, root, store, env):
    # The fixture workspace checks for remaining mounts before cleanup.
    # Never recurse into the mount points from a TemporaryDirectory cleanup.
    target = Path(tempfile.mkdtemp(prefix="mountly-finder-", dir=base))
    mode = env["MOUNTLY_FINDER_ROUNDTRIP"]
    check(mode in ("occupied", "actions", "copy", "return", "visibility", "race", "companions", "conflict", "flush", "move-failure", "metadata"), "Unknown roundtrip")
    if env.get("MOUNTLY_FINDER_S3_UNVERSIONED") == "1":
        check(mode in ("copy", "metadata", "return"), "Unversioned test requires a copy")
    elif mode in ("occupied", "actions", "copy", "return", "race", "companions", "conflict", "flush", "move-failure", "metadata"):
        store.put_bucket_versioning(Bucket=BUCKET, VersioningConfiguration={"Status": "Enabled"})
    if mode == "copy":
        put_disk(target / "Input", selection("Mac"))
    elif mode == "return":
        put_disk(target / "Original", tree())
        pages = root / "Finder-SFTP-pages"
        pages.mkdir()
        for index in range(5001):
            (pages / f"file-{index:04d}").touch()
    for kind in DIRECT:
        if mode == "copy":
            (target / f"Download-{kind}").mkdir()
            seed = {"Upload/": b"", "Between/": b""}
            seed.update({"Remote/" + k: v for k, v in selection(kind).items()})
        elif mode == "occupied":
            seed = {"Contrato.txt": b"Previous remote version\n"}
        elif mode == "actions":
            body = ("A copy from " + kind + "\n").encode()
            seed = {"Trabalho/Relatório + #1.txt": body, "Arquivo/": b""}
        elif mode in ("return", "race", "companions", "conflict", "flush", "move-failure", "metadata"):
            seed = {"ready": b"ready"}
        else:
            seed = {LEAF: b"Finder fixture"}
        put_server(root, store, kind, seed)
    cmd = ["swift", "test", "--filter", "finderRoundTripLab"]
    if env.get("MOUNTLY_THREAD_SANITIZER") == "1":
        cmd.extend(["--scratch-path", ".build/tsan-rc", "--sanitize=thread"])
    result = subprocess.run(cmd, env=dict(env, MOUNTLY_ROUNDTRIP_ROOT=str(target)), timeout=420)
    # No inspection of mount points, even on failure. Read local destinations
    # and the servers' objects directly, after the Swift process has exited.
    errors = []
    if mode == "copy":
        verify("Mac input", observed_disk(target / "Input"), selection("Mac"))
    elif mode == "return":
        verify("Original directory", observed_disk(target / "Original"), tree())
    for i, kind in enumerate(DIRECT):
        replace = (mode == "occupied" and env.get("MOUNTLY_FINDER_NATIVE") == "1"
                   and kind in ("S3", "WebDAV"))
        if mode == "copy":
            expected = {}
            for folder, origin in (("Remote", kind), ("Upload", "Mac"), ("Between", DIRECT[i-1])):
                expected.update({folder + "/" + k: v for k, v in selection(origin).items()})
            try:
                verify("Mac from " + kind, observed_disk(target / f"Download-{kind}"), selection(kind))
            except RuntimeError as exc:
                errors.append(str(exc))
        elif mode == "occupied":
            check((target / "Contrato.txt").read_bytes() == b"The incoming version, a new text.\n",
                  "Local source changed during name conflict")
            expected = {"Contrato.txt": (b"The incoming version, a new text.\n" if replace
                                         else b"Previous remote version\n")}
        elif mode == "actions":
            body = ("A copy from " + kind + "\n").encode()
            expected = {"Trabalho/Relatório + #1.txt": body, "Trabalho/Outra cópia.txt": body,
                        "Arquivo/Relatório d'hoje \"2\".txt": body, "Arquivo/": b""}
        elif mode == "return":
            expected = {"ready": b"ready", **tree()}
            try:
                verify("Mac return from " + kind, observed_disk(target / f"Returned-{kind}"), tree())
            except (RuntimeError, OSError) as exc:
                errors.append(str(exc))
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
            expected.update({x + "/": b"" for x in ("Progress", "Document", "Empty", "Mixed", "Peer")})
            for name in ("Document", "Mixed"):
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
                "without-lock")})
        else:
            expected = {LEAF: b"Finder fixture"}
        try:
            reservations = mode in ("actions", "return", "race", "copy", "companions") and kind != "S3"
            verify(kind, observed_server(root, store, kind), expected,
                   placeholders=mode if replace or reservations else None)
        except RuntimeError as exc:
            errors.append(str(exc))
    check(not errors, "\n".join(errors))
    result.check_returncode()
    print("PASS Finder", mode, len(DIRECT), "providers, all bytes and empty folders after eject")
