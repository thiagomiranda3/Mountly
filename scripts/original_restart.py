"""Exit while exporting a local original. All data lives in a temporary directory."""

import os
from pathlib import Path
import random
import subprocess
import tempfile


def run(root, phase):
    result = subprocess.run(
        ["swift", "test", "--skip-build", "--no-parallel", "--filter", "originalRestartWorker"],
        env=dict(os.environ, MOUNTLY_ORIGINAL_RESTART=str(root), MOUNTLY_ORIGINAL_STEP=phase),
        stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=90,
    )
    markers = {
        "prepare": b"STOP while preparing local original folders",
        "exit": b"STOP with local original in progress",
    }
    stopped = phase in markers
    if (b"originalRestartWorker" not in result.stdout
            or (stopped and markers[phase] not in result.stdout)
            or bool(result.returncode) != stopped):
        raise RuntimeError(result.stdout.decode(errors="replace")[-1800:])


def change_byte(path, offset):
    with path.open("r+b") as file:
        file.seek(offset)
        byte, = file.read(1)
        file.seek(offset)
        file.write(bytes([byte ^ 1]))


def check(root):
    data = random.Random(3107).randbytes((24 << 20) + 37)
    (root / "A").write_bytes(b"original")
    (root / "B").write_bytes(data)
    run(root, "prepare")
    output = root / "output"
    dest = output / "Result"
    skeleton, = output.glob(".Mountly-*.preparing")
    assert set(output.iterdir()) == {skeleton}
    assert (skeleton / "progress").read_bytes() == b""
    assert not list((skeleton / "contents").iterdir())
    # The next process must not adopt or delete an unidentified directory.
    sentinel = skeleton / "contents" / "mine"
    sentinel.write_bytes(b"independent change")
    run(root, "exit")
    partial, = output.glob(".Mountly-*.batch")
    first = partial / "contents" / "A"
    first_id = first.stat().st_ino
    journal = partial / "progress"
    receipt = journal.read_bytes()
    content = partial / "content"
    file_id = content.stat().st_ino
    offset = content.stat().st_size
    assert offset == 18 << 20 and content.read_bytes() == data[:offset]
    assert first.read_bytes() == b"original" and not dest.exists()

    def reject():
        previous = content.read_bytes()
        record = journal.read_bytes()
        run(root, "reject")
        assert not dest.exists() and first.read_bytes() == b"original"
        assert previous == content.read_bytes() and record == journal.read_bytes()

    # The same name, size and bytes under a different inode do not authorize a write.
    held = root / "held"
    content.rename(held)
    content.write_bytes(held.read_bytes())
    reject()
    content.unlink()
    held.rename(content)
    change_byte(journal, len(receipt) - 1)
    reject()
    change_byte(journal, len(receipt) - 1)
    change_byte(content, offset - 1)
    reject()
    change_byte(content, offset - 1)
    assert journal.read_bytes() == receipt

    # An interrupted write need not end on a block boundary.
    with content.open("ab") as file:
        file.write(data[offset:offset + 137])
    run(root, "resume")
    assert set(output.iterdir()) == {dest, skeleton}
    assert sentinel.read_bytes() == b"independent change"
    print("PASS interrupted folder preparation, same destination, unrelated contents preserved")
    assert set(dest.iterdir()) == {dest / "A", dest / "B"}
    assert (dest / "A").stat().st_ino == first_id
    assert (dest / "B").stat().st_ino == file_id
    assert (dest / "A").read_bytes() == b"original"
    assert (dest / "B").read_bytes() == data
    print("PASS local original restart, replaced file, damaged receipt and prefix,",
          offset + 137, "bytes reused")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="mountly-original-restart-") as temp:
        check(Path(temp))
