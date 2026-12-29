"""Test deterministic partial replays without servers, processes or volumes."""

from contextlib import redirect_stdout
import io
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import Mock

import version_faults
import version_lab


class VersionLabPlanTests(unittest.TestCase):
    def test_prefix_preserves_both_clients_and_fault_schedule(self):
        s3 = Mock()
        s3.get_bucket_versioning.return_value = {"Status": "Enabled"}
        with TemporaryDirectory() as folder, redirect_stdout(io.StringIO()):
            def build(length):
                path, steps = version_lab.plan(s3, Path(folder), 2000, 81173, collisions=True,
                                               faults=True, prefix=length)
                self.assertEqual(steps, json.loads(path.read_bytes()))
                return steps

            full = build(None)
            first_fault = next(i for i, step in enumerate(full) if step["op"] in version_faults.FAULTS)
            for stop in (1, 9, first_fault + 1, len(full)):
                self.assertEqual(build(stop), full[:stop])
            self.assertEqual((full[8]["op"], full[8]["source"]), ("duel", "slot-03.bin"))

    def test_invalid_prefix_fails_before_setting_up_bucket(self):
        for prefix in (-1, 0, 11):
            s3 = Mock()
            with self.assertRaises(ValueError):
                version_lab.plan(s3, None, 10, 7, prefix=prefix)
            self.assertFalse(s3.mock_calls)


if __name__ == "__main__":
    unittest.main()
