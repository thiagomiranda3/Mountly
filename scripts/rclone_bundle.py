"""Include an optional, pinned rclone in offline builds. No network or PATH lookup."""

from hashlib import sha256
from io import BytesIO
from pathlib import Path
import shutil
import subprocess
from zipfile import ZipFile


VERSION = "1.76.1"
STEM = "rclone-v" + VERSION + "-osx-arm64"
# https://downloads.rclone.org/v1.76.1/SHA256SUMS
SHA256 = "f8a11796fca19cf93e8f2ea9975c63ce976b48975af3f3ccf734441479eac292"


def prepare(archive, contents):
    """Copy only the verified executable and its own license, never extract the zip tree."""
    with Path(archive).open("rb") as file:
        data = file.read(64 << 20)
    if sha256(data).hexdigest() != SHA256:
        raise ValueError(f"Expected the official {STEM}.zip with SHA-256 {SHA256}")
    with ZipFile(BytesIO(data)) as package:
        readme = package.read(STEM + "/README.txt").decode("utf-8")
        notice = readme.split("\nLicense\n", 1)[1].split("\nAuthors and contributors\n", 1)[0]
        if "Permission is hereby granted" not in notice or "THE SOFTWARE." not in notice:
            raise ValueError("Missing rclone license")
        helpers = contents / "Helpers"
        helpers.mkdir(exist_ok=True)
        client = helpers / "rclone"
        with package.open(STEM + "/rclone") as binary, client.open("xb") as target:
            shutil.copyfileobj(binary, target)
        license_file = contents / "Resources/Licenses/rclone.txt"
        with license_file.open("x", encoding="utf-8") as out:
            out.write(f"rclone v{VERSION}\nhttps://github.com/rclone/rclone/tree/v{VERSION}\n")
            out.write(notice)
    subprocess.run(["/usr/bin/lipo", "-verify_arch", "arm64", client], check=True)
    client.chmod(0o755)
    return client
