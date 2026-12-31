"""Competing writers during a read-only vault download, all under the lab directory."""
import os
from vault_fixture import check

NEW = b"Saved independently"


class DownloadFaults:
    def __init__(self, base, remote):
        self.base = base
        self.remote = remote
        self.injected = set()
        self.changed = None
        self.uploaded = None

    def inject(self, phase, kind, reads):
        if phase in self.injected:
            return
        parent = self.base / phase
        dest = parent / "output"
        if phase in ("save-race", "save-link") and kind == "GET":
            if phase == "save-race":
                dest.mkdir()
                (dest / "other").write_bytes(NEW)
            else:
                dest.symlink_to(self.base / "outside", target_is_directory=True)
            self.injected.add(phase)
        elif phase == "save-change" and kind in ("probe", "LIST") and reads == 2:
            # Both payloads arrived, the Mac checked the local hash, and
            # the final listing is held. Replace a staged file with a
            # different inode of the same length and modification time.
            stages = list(parent.glob(".Mountly-*.vault.noindex"))
            check(len(stages) == 1 and not stages[0].is_symlink(), "No private workspace")
            files = list(stages[0].iterdir())
            check(len(files) == 2 and all(f.is_file() and not f.is_symlink() for f in files),
                  "Did not reach the final check")
            old = min(files, key=lambda f: f.stat().st_size)
            info = old.stat()
            other = stages[0] / "incoming"
            self.changed = b"Q" * info.st_size
            with other.open("xb") as output:
                output.write(self.changed)
            os.utime(other, ns=(info.st_atime_ns, info.st_mtime_ns))
            os.replace(other, old)
            self.injected.add(phase)

    def edit_after_read(self, relative, size):
        if self.uploaded is None:
            self.uploaded = relative
            self.remote.write(relative, b"P" * size)

    def exercise(self, run, traffic, writes):
        outside = self.base / "outside"
        outside.mkdir()
        (outside / "keep").write_bytes(NEW)
        for phase in ("save-race", "save-link", "save-change", "save-cancel",
                      "save-session", "save-wrong", "save-late"):
            parent = self.base / phase
            parent.mkdir()
            run(phase)
            count = 1 if phase in ("save-session", "save-cancel") else 2
            check(traffic[phase, "GET"] == count, f"Unexpected reads during {phase}")
            dest = parent / "output"
            if phase == "save-race":
                check((dest / "other").read_bytes() == NEW and len(list(dest.iterdir())) == 1,
                      "A competing local folder was overwritten")
            elif phase == "save-link":
                check(dest.is_symlink() and dest.resolve() == outside, "Link replaced")
            else:
                check(not os.path.lexists(dest), "Unverified vault published")
            if phase == "save-change":
                stages = list(parent.glob(".Mountly-*.vault.noindex"))
                check(len(stages) == 1 and not stages[0].is_symlink(), "Lost competing writer")
                kept = list(stages[0].iterdir())
                check(len(kept) == 1 and kept[0].read_bytes() == self.changed,
                      "Replaced data removed, or original temporary files left behind")
            else:
                check(not list(parent.glob(".Mountly-*.vault.noindex")), "Unexpected temporary data")
        check(self.injected == {"save-link", "save-race", "save-change"}, "Missing races")
        check((outside / "keep").read_bytes() == NEW and len(list(outside.iterdir())) == 1,
              "Write escaped into link target")
        check(self.uploaded and self.remote.read(self.uploaded) == b"P" * len(writes[self.uploaded]),
              "Independent upload lost")
        print("PASS saved local folder, symlink, external changes, wrong ID, cancel and reset",
              flush=True)
