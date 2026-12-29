"""Check each new archive with the system decoder outside the app process."""
import asyncio
import subprocess
import unicodedata
from pathlib import Path
from fixture_protocols import DIRECT


async def run(base, root, s3, env):
    work = base / "MacFiles"
    work.mkdir(mode=0o700)
    servers = DIRECT
    for kind in servers:
        if kind != "S3":
            (root / ("Portable-" + kind)).mkdir()
    process = await asyncio.create_subprocess_exec(
        "swift", "test", "--filter", "macArchiveLaboratory",
        env=dict(env, MOUNTLY_MAC_FILE_ROOT=str(work)),
    )
    if await process.wait():
        return 1

    def xattr(*args):
        return subprocess.check_output(["/usr/bin/xattr", *args])

    source = work / "Ação.txt"
    for kind in servers:
        local = work / (kind + ".aar")
        if kind == "S3":
            obj, = s3.list_objects_v2(Bucket="mountly-test", Prefix="Portable-S3/")["Contents"]
            payload = s3.get_object(Bucket="mountly-test", Key=obj["Key"])["Body"].read()
        else:
            remote, = (root / ("Portable-" + kind)).iterdir()
            payload = remote.read_bytes()
        assert payload == local.read_bytes()
        extracted = work / (kind + "-result")
        extracted.mkdir()
        subprocess.run(["/usr/bin/aa", "extract", "-t", "1", "-i", local, "-d", extracted], check=True)
        file, = extracted.iterdir()
        assert unicodedata.normalize("NFC", file.name) == source.name and file.read_bytes() == b"mac file"
        assert file.stat().st_mtime_ns == source.stat().st_mtime_ns
        assert file.stat().st_birthtime == source.stat().st_birthtime
        assert sorted(xattr(file).splitlines()) == sorted(xattr(source).splitlines())
        for key in xattr(source).splitlines():
            if key == b"com.apple.ResourceFork":
                assert Path(str(file) + "/..namedfork/rsrc").read_bytes() == b"T" * 70001
            else:
                assert xattr("-p", key, file) == xattr("-p", key, source)
        print("PASS independent Apple Archive dates, tags, custom attribute, resource fork", kind)
    return 0
