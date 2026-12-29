"""Model lost and torn local writes on an isolated test volume. Never power off the host."""
from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import uuid


@contextmanager
def attached(root):
    point = root / "disk"
    point.mkdir(exist_ok=True)
    subprocess.run(["diskutil", "image", "attach", "--mountOptions", "nobrowse",
                    "--mountPoint", point, root / "state.dmg"], check=True)
    try:
        assert point.is_mount() and point.stat().st_dev != root.stat().st_dev
        yield point
    finally:
        subprocess.run(["diskutil", "eject", point], check=True)
        assert not point.is_mount()


def digest(path):
    return hashlib.sha256(path.read_bytes()).digest()


def test(root):
    identity = str(uuid.uuid4()).upper()
    for name in ("local", "out", "original"):
        (root / name).mkdir()
    keys = ["complete", "missing", "torn", "cutoff", "replaced", "receipt", "before", "hot"]
    for key in keys:
        (root / "local" / key).write_bytes(os.urandom(128 * 1024 + 29))
        (root / "original" / key).write_bytes(os.urandom(128 * 1024 + 29))
    original = {key: digest(root / "original" / key) for key in keys}
    env = dict(os.environ, MOUNTLY_POWER_ROOT=str(root), MOUNTLY_POWER_PROFILE=identity)
    command = ["swift", "test", "--filter", "recoveryPowerCut"]
    subprocess.run(["hdiutil", "create", "-size", "192m", "-volname", "MountlyCrashTest",
                    "-fs", "HFS+", root / "state.dmg"], check=True)
    with attached(root):
        subprocess.run(["swift", "test", "--filter", "unlinkedUploadLimitedSpace"],
                       env=env, check=True, timeout=300)
        stage = subprocess.run(command, env=dict(env, MOUNTLY_POWER_PHASE="stage"), timeout=300,
                               stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        if stage.returncode == 0 or not (root / "map.json").exists():
            raise RuntimeError(stage.stdout.decode(errors="replace")[-1600:])
    mapping = json.loads((root / "map.json").read_text())
    assert set(mapping) == set(keys)
    assert all(str(uuid.UUID(value)).upper() == value for value in mapping.values())
    with attached(root) as disk:
        folders = {key: disk / identity / value for key, value in mapping.items()}
        for key in keys:
            assert digest(folders[key] / "upload.data") == digest(root / "local" / key)
        # Lose a directory entry, part of a page, or only the external receipt.
        (folders["missing"] / "journal.sqlite").unlink()
        os.truncate(folders["torn"] / "journal.sqlite", 779)
        os.truncate(folders["receipt"] / "journal.sqlite", 0)
        os.truncate(folders["receipt"] / "payload.plist", 24)
        os.truncate(folders["cutoff"] / "upload.data", 16383)
        (folders["replaced"] / "upload.data").write_bytes(os.urandom(128 * 1024 + 29))
        # Interrupt a real SQLite write transaction after dirty pages were spilled.
        db = folders["hot"] / "journal.sqlite"
        program = """
import os, sqlite3, sys
db = sqlite3.connect(sys.argv[1])
db.execute("PRAGMA journal_mode=DELETE")
db.execute("PRAGMA cache_size=2")
db.execute("PRAGMA synchronous=EXTRA")
db.execute("BEGIN EXCLUSIVE")
db.execute("UPDATE upload SET state='confirmed'")
db.execute("CREATE TABLE transient (payload BLOB)")
db.execute("INSERT INTO transient VALUES(zeroblob(1048576))")
os._exit(82)
"""
        result = subprocess.run([sys.executable, "-c", program, db], timeout=30)
        assert result.returncode == 82 and db.with_name("journal.sqlite-journal").stat().st_size > 512

        def retained():
            return {path.relative_to(disk): digest(path)
                    for folder in folders.values() for path in folder.iterdir() if path.is_file()}

        before = retained()
        payloads = {key: digest(folders[key] / "upload.data") for key in keys}
    with attached(root):
        subprocess.run(command + ["--skip-build"], env=dict(env, MOUNTLY_POWER_PHASE="recover"),
                       check=True, timeout=90)
        assert before == retained(), "Recovery modified the damaged source"
    assert {key: digest(root / "out" / key) for key in keys} == payloads
    assert {key: digest(root / "original" / key) for key in keys} == original
    print("PASS 8 remounted local failure states, 8 exports, no pending data altered")


if __name__ == "__main__":
    base = Path(tempfile.mkdtemp(prefix="mountly-power-model-")).resolve()
    try:
        test(base)
    finally:
        if (base / "disk").is_mount():
            raise RuntimeError(f"Test disk still mounted in {base}")
        shutil.rmtree(base)
