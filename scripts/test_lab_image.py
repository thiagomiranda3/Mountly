"""Guard rails for disk pressure tests. No real mounts or disk commands here."""
import os
from pathlib import Path
import plistlib
import tempfile
import unittest
from unittest.mock import patch
from uuid import uuid4

from finder_space import fill_journal
from lab_image import LabImage, attached_device


class ImageTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name).resolve()
        self.point = self.root / "disk"
        self.point.mkdir()
        self.path = self.root / "test.dmg"
        patcher = patch.dict(os.environ, MOUNTLY_LAB_FILESYSTEM="APFS")
        patcher.start()
        self.addCleanup(patcher.stop)

    def create(self):
        return LabImage(self.path, 48, "Test")

    def fake_image(self):
        with patch("lab_image.subprocess.run", side_effect=lambda *a, **kw: self.path.touch()):
            return self.create()

    def test_controls_cannot_change_the_capacity_fixture(self):
        with patch("lab_image.subprocess.run") as run:
            for kind, size in [("ExFAT", 48), ("HFSX", 192), ("custom", 256), (None, 256)]:
                with self.assertRaises(RuntimeError):
                    LabImage(self.path, size, "Test", catalog=kind)
            with patch.dict(os.environ, MOUNTLY_LAB_FILESYSTEM="ExFAT"), self.assertRaises(RuntimeError):
                self.create()
            run.assert_not_called()

    def test_no_mount_no_ballast(self):
        with self.assertRaises(RuntimeError):
            fill_journal(self.root, self.point)
        self.assertEqual(list(self.point.iterdir()), [])

    def test_occupied_image_or_dangling_link(self):
        with patch("lab_image.subprocess.run") as run:
            self.path.write_bytes(b"previous")
            with self.assertRaises(RuntimeError):
                self.create()
            self.assertEqual(self.path.read_bytes(), b"previous")
            self.path.unlink()
            self.path.symlink_to(self.root / "missing")
            with self.assertRaises(RuntimeError):
                self.create()
            run.assert_not_called()

    def test_image_substitution_and_occupied_mount(self):
        image = self.fake_image()
        with patch("lab_image.subprocess.check_output") as run:
            (self.point / "other").touch()
            with self.assertRaises(RuntimeError), image.attached(self.point):
                self.fail("unexpectedly mounted")
            self.path.rename(self.root / "old")
            self.path.touch()
            with self.assertRaises(RuntimeError), image.attached(self.root / "elsewhere"):
                self.fail("unexpectedly mounted")
            run.assert_not_called()

    def test_single_matching_volume_required(self):
        row = {"dev-entry": "/dev/disk4s1", "mount-point": str(self.point)}
        self.assertEqual(attached_device({"system-entities": [row]}, self.point), "disk4s1")
        for fields in ([], [row, row], [dict(row, **{"mount-point": "/"})],
                       [dict(row, **{"dev-entry": "/dev/disk0"})]):
            with self.assertRaises(RuntimeError):
                attached_device({"system-entities": fields}, self.point)

    def test_never_eject_after_substitution(self):
        image = self.fake_image()
        info = {"VolumeUUID": str(uuid4()), "VolumeName": "Test", "FilesystemType": "apfs",
                "DeviceIdentifier": "disk4s1", "TotalSize": 48 << 20, "MountPoint": str(self.point)}
        data = {"system-entities": [{"dev-entry": "disk4s1", "mount-point": str(self.point)}]}
        replies = [plistlib.dumps(d) for d in (data, info, dict(info, VolumeUUID=str(uuid4())))]
        with patch("lab_image.subprocess.check_output", side_effect=replies), \
                patch("lab_image.subprocess.run") as run, patch.object(Path, "is_mount", side_effect=[False, True, True]), \
                patch("lab_image.identity", return_value=(-1, 0)):
            image.file_id = (-1, 0)
            entered = False
            with self.assertRaisesRegex(RuntimeError, "Unexpected test volume"), image.attached(self.point):
                entered = True
            self.assertTrue(entered)
            run.assert_not_called()


if __name__ == "__main__":
    unittest.main()
