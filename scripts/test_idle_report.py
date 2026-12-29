"""Exercise the idle gates without opening any network or mounting a disk."""

from contextlib import redirect_stdout
from io import StringIO
import unittest

from idle_report import idle_connections, parse, read_coverage, verify_released


START = "START 1 automatic 0 cycle 1 pressure system pool 33554432 duration 5\n"
MAP = ("mapped file 278.3M 13.3M 240K 0K 0K 0K 0K 32\n"
       "Malloc Large (empty) 32.0M 32.0M 28.0M 0K 0K 0K 0K 5\n"
       "TOTAL 388.8G 836.6M 32.9M 0K 0K 368K 0K 6272\n"
       "MALLOC ZONE SIZE SIZE SIZE SIZE COUNT ALLOCATED FRAG SIZE % FRAG COUNT\n"
       "TOTAL 82.2M 28.3M 25.0M 0K 63942 14.9M 10.1M 41% 83\n")
VM = START + MAP + "END 1\n" + MAP + "DETACHED 1 footprint 9200 rss 12000\n" + MAP
BASE = ("IDLE 5.2 s, CPU % 0.004 footprint 9200 9200 RSS 11000 12000 "
        "interrupt wakeups 2 package idle wakeups 0 ")
TAIL = "remote requests 0 remote bytes 0\n"
ROW = (BASE + "io 1 2 3 connected 0 0 cache 0 0 peak 9800 window 2000000000 7200000000 " + TAIL)


class IdleReportTests(unittest.TestCase):
    def test_actual_bytes_at_the_server_include_overlapping_reads(self):
        cycle = "LOAD 0.1 seconds requests 2 bytes 100 cpu_us 50 window_KiB 0\n" + ROW
        second = cycle.replace("2000000000 7200000000", "9000000000 14200000000")
        traces = [(50, [(60, 100)]), (130, [(0, 25), (25, 75)]), (8_000_000_000, [(0, 100)])]
        self.assertEqual(read_coverage(cycle + second, traces, 100),
                         [(2, 115, 15, 100), (1, 100, 0, 100)])
        for ranges in [[(0, 49), (50, 100), (10, 11)], [(0, 101)], [(0, 99)], [(-1, 100)], []]:
            with self.subTest(ranges=ranges), self.assertRaises(ValueError):
                read_coverage(cycle, [(100, ranges)], 100)
        for stamp in [2_000_000_000, 3_000_000_000, 7_200_000_000, 19_000_000_000]:
            with self.assertRaises(ValueError):
                read_coverage(cycle + second, traces + [(stamp, [])], 100)
        for received in (99, 116):
            with self.subTest(received=received), self.assertRaises(ValueError):
                read_coverage(cycle.replace("bytes 100", f"bytes {received}"), traces[:2], 100)
        with self.assertRaises(ValueError):
            read_coverage(ROW, traces, 100)

    def test_process_totals_and_old_logs(self):
        old, = parse(VM + START + BASE + TAIL)
        self.assertNotIn("channels", old["START"])
        new, = parse(VM + START + ROW)
        self.assertEqual(new["peak_footprint_bytes"], 9800)
        self.assertEqual(new["read_bytes"], 1)
        self.assertEqual(new["written_bytes"], 2)
        self.assertEqual(new["logical_writes"], 3)
        self.assertEqual(new["START"]["cached_bytes"], 0)
        self.assertEqual(new["END"]["channels"], 0)
        self.assertEqual(new["END"]["mapped_resident"], 13.3)
        self.assertEqual(new["END"]["empty_large_dirty"], 28)
        self.assertEqual(new["DETACHED"]["allocated"], 14.9)
        self.assertEqual(new["DETACHED"], old["DETACHED"])

    def test_bad_intervals_fail(self):
        for raw in (ROW.replace("5.2", "4.95"), ROW.replace("5.2", "nan"),
                    ROW.replace("requests 0", "requests 1"), ROW.replace("bytes 0", "bytes 16")):
            with self.subTest(raw=raw), self.assertRaises(ValueError):
                parse(VM + START + raw)
        with self.assertRaises(ValueError):
            parse(VM + START)
        for raw in (ROW + ROW, ROW.replace("5.2", "8.2"), ROW.replace("5.2", "nan"),
                    ROW.replace("7200000000", "1000000"), BASE + TAIL):
            with self.subTest(raw=raw), self.assertRaises(ValueError):
                idle_connections(raw, [])
        with self.assertRaises(ValueError):
            idle_connections(ROW, [(10, 2)])

    def test_lingering_new_and_transient_connections(self):
        for spans, counts in (([], (0, 0, 0)), ([(0, 2_000_000_000)], (0, 0, 0)),
                              ([(0, None)], (1, 0, 1)), ([(0, 3_000_000_000)], (1, 0, 0)),
                              ([(3_000_000_000, None)], (0, 1, 1)),
                              ([(2_000_000_000, 2_000_000_001)], (0, 1, 0)),
                              ([(7_200_000_001, None)], (0, 0, 0))):
            with self.subTest(spans=spans):
                self.assertEqual(idle_connections(ROW, spans), [counts])

    def test_release_requires_both_process_and_server_evidence(self):
        spans = [(500, 900)]
        with redirect_stdout(StringIO()):
            verify_released("S3", ROW, spans, 1)
            for raw, connections in [
                (ROW, []), (ROW, [(500, None)]), (ROW, [(2_100_000_000, 2_200_000_000)]),
                (ROW.replace("cache 0 0", "cache 4 0"), spans),
                (ROW.replace("connected 0 0", "connected 0 1"), spans),
                (ROW.replace("requests 0", "requests 1"), spans),
                (BASE + "window 2000000000 7200000000 " + TAIL, spans), ("", spans)
            ]:
                with self.subTest(raw=raw, spans=connections), self.assertRaises(RuntimeError):
                    verify_released("SSH", raw, connections, 1)
            with self.assertRaises(RuntimeError):
                verify_released("SSH", ROW, spans, 2)


if __name__ == "__main__":
    unittest.main()
