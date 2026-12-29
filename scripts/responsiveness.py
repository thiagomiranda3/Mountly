"""Independent endpoints and byte checks for Finder reads during an upload."""

import os

from fixture_protocols import DIRECT

BUCKET = "mountly-test"
ORIGINALS = {
    "Viewing/note.txt": b"local view",
    "Incoming/keep.txt": b"keep",
    "Large/video.bin": b"V" * ((2 << 20) + 7),
}


def prepare(root, s3):
    for kind in DIRECT:
        for path, body in ORIGINALS.items():
            key = f"Interactive-{kind}/{path}"
            if kind == "S3":
                s3.put_object(Bucket=BUCKET, Key="prefix/" + key, Body=body)
            else:
                target = root / key
                target.parent.mkdir(exist_ok=True, parents=True)
                target.write_bytes(body)


def verify(root, s3):
    for kind in DIRECT:
        expected = dict(ORIGINALS)
        count = (16 << 20) + 5 if kind == "S3" else (1 << 20) + 5
        reset = os.getenv("MOUNTLY_RESPONSIVE_RESET") == "1"
        if not reset:
            expected["Incoming/upload.bin"] = b"A" * count
        path = "Interactive-" + kind
        if kind == "S3":
            prefix = "prefix/" + path + "/"
            keys = s3.list_objects_v2(Bucket=BUCKET, Prefix=prefix)["Contents"]
            actual = {item["Key"][len(prefix):]: s3.get_object(
                Bucket=BUCKET, Key=item["Key"])["Body"].read() for item in keys}
        else:
            directory = root / path
            actual = {str(file.relative_to(directory)): file.read_bytes()
                      for file in directory.rglob("*") if file.is_file()}
            if reset:
                stages = [k for k in actual if k.startswith("Incoming/Mountly-upload-")
                          and k.endswith(".partial")]
                assert len(stages) == 1, (kind, actual.keys())
                expected[stages[0]] = b"A" * count
        assert actual == expected, (kind, actual.keys())
        print("PASS independent interactive read and remote bytes", kind,
              "reset" if reset else "published", flush=True)
