"""Disposable macOS network mounts, with independent server-side checks."""
from pathlib import Path
import subprocess
import tempfile

from fixture_protocols import DIRECT
from vault_fixture import check

BUCKET = "mountly-test"
LEAF = "Studio/Localização + #1.txt"


def run(base, root, store, env):
    # The fixture workspace checks for remaining mounts before cleanup.
    # Never recurse into the mount points from a TemporaryDirectory cleanup.
    target = Path(tempfile.mkdtemp(prefix="mountly-finder-", dir=base))
    for kind in DIRECT:
        name = f"Finder-{kind}/" + LEAF
        payload = b"Finder fixture"
        if kind == "S3":
            store.put_object(Bucket=BUCKET, Key=name, Body=payload)
        else:
            path = root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(payload)
    cmd = ["swift", "test", "--filter", "finderRoundTripLab"]
    if env.get("MOUNTLY_THREAD_SANITIZER") == "1":
        cmd.extend(["--scratch-path", ".build/tsan-rc", "--sanitize=thread"])
    subprocess.run(cmd, env=dict(env, MOUNTLY_ROUNDTRIP_ROOT=str(target)), check=True, timeout=300)
    for kind in DIRECT:
        name = f"Finder-{kind}/" + LEAF
        if kind == "S3":
            body = store.get_object(Bucket=BUCKET, Key=name)["Body"].read()
        else:
            body = (root / name).read_bytes()
        check(body == b"Finder fixture", f"Source changed for {kind}")
    print("PASS volume visibility and path round trips", len(DIRECT), "providers")
