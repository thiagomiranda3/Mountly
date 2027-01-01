"""Exercise resource warnings without mounting disks or stressing the kernel."""

from contextlib import redirect_stderr
import errno
from io import StringIO
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import unittest
from unittest.mock import patch

from test_resources import ACTIVE, Trend, parse_zprint, fixture_scratch, fixture_workspace, sample, watching


ROW = "Per-task.ledger             1568  0K   0K    0   0   17068   0K    0\n"


class ResourceWatchTests(unittest.TestCase):
    def test_successful_workspace_and_ordinary_errors_are_cleaned(self):
        for failure in (True, False):
            with self.subTest(failure=failure):
                try:
                    with fixture_workspace(preserve_on_error=not failure) as folder:
                        path = Path(folder)
                        (path / "probe").write_bytes(b"private")
                        if failure:
                            raise ValueError("expected")
                except ValueError:
                    self.assertTrue(failure)
                self.assertFalse(path.exists())

    def test_interactive_errors_preserve_the_entire_workspace(self):
        with tempfile.TemporaryDirectory() as parent, redirect_stderr(StringIO()) as log:
            with fixture_scratch(parent), self.assertRaises(KeyboardInterrupt):
                with fixture_workspace(preserve_on_error=True) as folder:
                    sample = Path(folder) / "incoming"
                    sample.write_bytes(b"important")
                    raise KeyboardInterrupt
            self.assertEqual(sample.read_bytes(), b"important")
            self.assertIn(str(sample.parent), log.getvalue())

    def test_known_mount_empty_table_and_replaced_folder_prevent_cleanup(self):
        with tempfile.TemporaryDirectory() as parent, redirect_stderr(StringIO()):
            with fixture_scratch(parent), patch.object(sys, "platform", "darwin"):
                for problem in ("root", "nested", "unknown", "replaced"):
                    with self.subTest(problem=problem), patch.object(subprocess, "check_output") as listing:
                        with self.assertRaisesRegex(RuntimeError, "Preserved"):
                            with fixture_workspace() as folder:
                                path = Path(folder)
                                if problem == "replaced":
                                    path.rename(path.with_suffix(".moved"))
                                    path.mkdir()
                                (path / "notes").write_bytes(b"original")
                                suffix = "/volume" if problem == "nested" else ""
                                if problem == "unknown":
                                    listing.return_value = b""
                                elif problem == "replaced":
                                    listing.return_value = b"disk on / (apfs)"
                                else:
                                    listing.return_value = os.fsencode(f"test on {path.resolve()}{suffix} (webdav)")
                        self.assertEqual((path / "notes").read_bytes(), b"original")

    def test_fixture_scratch_restores_python_and_preserves_swift_locks(self):
        with tempfile.TemporaryDirectory() as parent:
            previous = (os.environ.get("TMPDIR"), tempfile.tempdir)
            with self.assertRaisesRegex(ValueError, "fixture failure"):
                with fixture_scratch(parent):
                    folder = Path(tempfile.gettempdir())
                    self.assertEqual(folder.parent, Path(parent))
                    self.assertEqual(folder.stat().st_mode & 0o777, 0o700)
                    self.assertEqual(os.environ.get("TMPDIR"), previous[0])
                    with tempfile.TemporaryDirectory() as test:
                        self.assertEqual(Path(test).parent, folder)
                    raise ValueError("fixture failure")
            self.assertEqual(previous, (os.environ.get("TMPDIR"), tempfile.tempdir))
            self.assertFalse(folder.exists())

    def test_scratch_preserves_leftovers_and_replacement(self):
        with tempfile.TemporaryDirectory() as parent, redirect_stderr(StringIO()) as log:
            with fixture_scratch(parent):
                folder = Path(tempfile.gettempdir())
                (folder / "notes").write_bytes(b"recover")
            self.assertEqual((folder / "notes").read_bytes(), b"recover")
            self.assertIn("Preserved scratch", log.getvalue())
            with fixture_scratch(parent):
                previous = Path(tempfile.gettempdir())
                previous.rename(Path(parent) / "relocated")
                previous.mkdir()
            self.assertTrue(previous.is_dir())
            self.assertIn("Preserved relocated", log.getvalue())

    @unittest.skipUnless(sys.platform == "darwin", "macOS scratch path")
    def test_nested_watch_redirects_only_default_temp(self):
        with patch.dict(os.environ, {ACTIVE: "1"}):
            with patch.object(tempfile, "tempdir", "/private/var/folders/aa/fixture/T"):
                with watching(read=lambda: self.fail("extra sampler")):
                    folder = Path(tempfile.gettempdir())
                    self.assertEqual(folder.parent, Path("/private/tmp"))
                    with watching():
                        self.assertEqual(folder, Path(tempfile.gettempdir()))
                self.assertFalse(folder.exists())
            with patch.object(tempfile, "tempdir", "/custom/tmp"):
                with watching():
                    self.assertEqual(tempfile.tempdir, "/custom/tmp")

    @unittest.skipUnless(sys.platform == "darwin", "macOS scratch path")
    def test_monitored_child_keeps_compiler_directory(self):
        script = Path(__file__).resolve().with_name("test_resources.py")
        original = "/private/var/folders/aa/fixture/T"
        code = (
            "import os, tempfile; from test_resources import watching, ACTIVE\n"
            "assert os.environ[ACTIVE] == '1'\n"
            "tempfile.tempdir = os.environ['TMPDIR']\n"
            "with watching(): print(tempfile.gettempdir(), os.environ['TMPDIR'])"
        )
        env = dict(os.environ, TMPDIR=original)
        env.pop(ACTIVE, None)
        result = subprocess.run(
            [sys.executable, str(script), "--", sys.executable, "-c", code],
            cwd=script.parent, capture_output=True, text=True, env=env, check=True, timeout=20,
        )
        path, inherited = result.stdout.split()
        self.assertEqual(Path(path).parent, Path("/private/tmp"))
        self.assertEqual(inherited, original)
        self.assertFalse(Path(path).exists())
        self.assertEqual(result.stderr.count(" start "), 1)
        self.assertEqual(result.stderr.count(" end "), 1)

    def test_real_layout(self):
        other = "proc_task  3728   0K   0K    0   0   1050   0K    0\n"
        self.assertEqual(parse_zprint("zone name\n" + other + ROW), (17068, 1050))
        self.assertEqual(parse_zprint(ROW.replace("17068", "1151")), (1151, None))

    def test_unknown_is_not_zero(self):
        for invalid in ("", "Per-thread.ledger 1 0K 0K 0 0 300", ROW + ROW,
                        ROW.replace("17068", "0"), ROW.replace("17068", "-")):
            with self.assertRaises(ValueError):
                parse_zprint(invalid)
        log = StringIO()
        data = Trend()
        with redirect_stderr(log):
            sample(data, "start", lambda: (2400, None))
            sample(data, "during", lambda: parse_zprint(""))
            sample(data, "end", lambda: (2450, None))
        self.assertIn("level=unknown", log.getvalue())
        self.assertIn("delta=+50 peak=2450", log.getvalue())

    def test_sustained_and_absolute_notices(self):
        series = Trend()
        for n in [1100, 1300, 1550]:
            self.assertIn("level=ok", series.observe(n, 900))
        self.assertIn("level=watch", series.observe(1670, 900))
        self.assertIn("level=ok", series.observe(1250, 900))
        self.assertIn("level=watch", series.observe(2300, 900))
        self.assertIn("level=watch", Trend().observe(8000, 850))
        log = StringIO()
        with redirect_stderr(log):
            sample(Trend(), "start", lambda: (17068, 1050))
        self.assertIn("level=high", log.getvalue())
        self.assertIn("ALERT", log.getvalue())

    def test_eagain_and_enomem(self):
        for code in (errno.EAGAIN, errno.ENOMEM):
            def fail():
                raise OSError(code, "synthetic")
            log = StringIO()
            with redirect_stderr(log):
                sample(Trend(), "start", fail)
            self.assertIn(f"errno={code}", log.getvalue())
            self.assertNotIn("synthetic", log.getvalue())

    def test_nested_run_and_exception_leave_no_worker(self):
        seen = threading.Event()
        def read():
            if threading.current_thread().name == "mountly-test-resources":
                seen.set()
            return 1151, 880
        log = StringIO()
        with patch.dict(os.environ, {}), redirect_stderr(log):
            os.environ.pop(ACTIVE, None)
            with self.assertRaisesRegex(RuntimeError, "fixture failure"):
                with watching(interval=0.01, read=read):
                    with watching(read=lambda: self.fail("extra sampler")):
                        self.assertTrue(seen.wait(3))
                        raise RuntimeError("fixture failure")
            self.assertNotIn(ACTIVE, os.environ)
        self.assertNotIn("mountly-test-resources", [t.name for t in threading.enumerate()])
        self.assertEqual(log.getvalue().count(" start "), 1)
        self.assertIn(" during ", log.getvalue())
        self.assertEqual(log.getvalue().count(" end "), 1)

    def test_wrapper_preserves_child_status_and_stdout(self):
        script = Path(__file__).with_name("test_resources.py")
        env = dict(os.environ)
        env.pop(ACTIVE, None)
        result = subprocess.run(
            [sys.executable, str(script), "--", sys.executable, "-c",
             "print('fixture'); raise SystemExit(37)"],
            capture_output=True, text=True, env=env, timeout=20,
        )
        self.assertEqual(result.returncode, 37)
        self.assertEqual(result.stdout, "fixture\n")
        self.assertIn(" end ", result.stderr)


if __name__ == "__main__":
    unittest.main()
