"""Verify a private restore or match ciphertext against a separately saved vault ID. No network or writes."""

import argparse
import hashlib
import os
import re
import stat
import sys
import unicodedata

SINGLE = "Mountly.sha256"
COLLECTION = "Mountly.collection"
FLAGS = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK


def require(test):
    if not test:
        raise ValueError("unverified vault")


def stamp(item):
    return (item.st_dev, item.st_ino, item.st_mode, item.st_nlink, item.st_size,
            item.st_mtime_ns, item.st_ctime_ns)


def file_hash(fd, size, small):
    digest = hashlib.sha256()
    record = b"" if small and size <= 210 else None
    remaining = size
    while remaining:
        block = os.read(fd, min(remaining, 1 << 20))
        require(block)
        digest.update(block)
        remaining -= len(block)
        if record is not None:
            record += block
    require(not os.read(fd, 1))
    return digest.hexdigest(), record


def scan(root, read, *, encrypted=False):
    """Anchor each lookup to an open parent. Keep at most one file open per level."""
    device = os.fstat(root).st_dev
    entries = {}
    folded = set()
    digests = {}
    markers = {}

    def visit(parent, prefix, depth):
        before = stamp(os.fstat(parent))
        with os.scandir(parent) as rows:
            for row in rows:
                info = os.stat(row.name, dir_fd=parent, follow_symlinks=False)
                directory = stat.S_ISDIR(info.st_mode)
                require(info.st_dev == device)
                require(directory or (stat.S_ISREG(info.st_mode) and info.st_nlink == 1))
                if row.name == ".DS_Store" and not directory:
                    continue
                name = unicodedata.normalize("NFC", row.name)
                path = prefix + name
                key = unicodedata.normalize("NFC", path.casefold())
                if encrypted:
                    require(re.fullmatch(r"[0-9a-v]{26,255}", row.name))
                    require(directory or info.st_size > 0)
                else:
                    require(1 <= len(name.encode()) <= 143)
                require(len(path.encode()) <= 1023)
                require(depth <= 32 and len(entries) < 4097 and key not in folded)
                require(not any(c in name for c in ("\r", "\n", "\\")))
                folded.add(key)
                expected = stamp(info)
                entries[path] = (row.name, expected, None if directory else info.st_size)
                if directory or read:
                    fd = os.open(row.name, FLAGS | (os.O_DIRECTORY if directory else 0),
                                 dir_fd=parent)
                    try:
                        require(stamp(os.fstat(fd)) == expected)
                        if directory:
                            visit(fd, path + "/", depth + 1)
                        else:
                            digest, data = file_hash(fd, info.st_size, path in (SINGLE, COLLECTION))
                            digests[path] = digest
                            if data is not None:
                                markers[path] = data
                        require(stamp(os.fstat(fd)) == expected)
                    finally:
                        os.close(fd)
        require(stamp(os.fstat(parent)) == before)

    visit(root, "", 1)
    return entries, digests, markers


def inventory(folder, *, encrypted=False):
    root = os.open(folder, FLAGS | os.O_DIRECTORY)
    try:
        identity = stamp(os.fstat(root))
        entries, hashes, markers = scan(root, True, encrypted=encrypted)
        require(entries == scan(root, False, encrypted=encrypted)[0])
        require(stamp(os.fstat(root)) == identity)
        require(stamp(os.stat(folder, follow_symlinks=False)) == identity)
    finally:
        os.close(root)

    return entries, hashes, markers


def verify_id(folder, expected):
    """Match an existing trusted ID against ciphertext. Does not decrypt anything."""
    require(re.fullmatch(r"MV1-[a-f0-9]{64}", expected))
    entries, hashes, _ = inventory(folder, encrypted=True)
    require(len(entries) >= 2 and hashes)
    proof = hashlib.sha256(b"Mountly sealed 1\n")
    for path, (_, _, size) in sorted(entries.items()):
        line = f"D {path}\n" if size is None else f"F {size} {hashes[path]} {path}\n"
        proof.update(line.encode("ascii"))
    require(expected == "MV1-" + proof.hexdigest())


def verify(folder):
    """Return (entries, bytes). The receipt must come from the same trusted restore."""
    entries, hashes, markers = inventory(folder)
    if len(entries) == len(hashes) == 2 and SINGLE in markers:
        name = next(k for k in hashes if k != SINGLE)
        require(markers[SINGLE] == f"{hashes[name]}  {name}\n".encode())
        return 1, entries[name][2]

    require(COLLECTION in markers and 2 <= len(entries) <= 4097)
    del entries[COLLECTION]
    total = 0
    receipt = hashlib.sha256()
    for path, (_, _, size) in sorted(entries.items()):
        if size is None:
            row = f"D {path}\n"
        else:
            total += size
            row = f"F {size} {hashes[path]} {path}\n"
        receipt.update(row.encode())
    expected = f"Mountly collection 1\n{len(entries)} {total}\n{receipt.hexdigest()}\n"
    require(markers[COLLECTION] == expected.encode())
    return len(entries), total


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("folder", type=os.path.normpath)
    parser.add_argument("--id", dest="expected", metavar="MV1-…",
                        help="check an encrypted folder against a separately kept ID")
    args = parser.parse_args()
    if args.expected is not None:
        try:
            verify_id(args.folder, args.expected)
        except (OSError, ValueError):
            print("Could not verify the vault ID. Keep both copies.", file=sys.stderr)
            return 1
        print("Encrypted vault matches the saved ID.")
        return 0
    try:
        count, size = verify(args.folder)
    except (OSError, ValueError):
        print("Unverified restore. Keep the originals and check the complete folder.",
              file=sys.stderr)
        return 1
    print(f"Verified {count} item(s), {size} bytes")
    return 0


if __name__ == "__main__":
    sys.exit(main())
