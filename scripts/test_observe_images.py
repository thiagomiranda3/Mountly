"""Exercise the external sampler without inspecting or creating mounts."""
import unittest

from observe_images import counters, cpu_seconds, image_pids, memory


class DiskCounters(unittest.TestCase):
    def test_only_this_users_local_images(self):
        url = "http://127.0.0.1:13000/12345678-abcd-0123-4567-ab0123456789/Mountly.dmg"
        own = {"owner-uid": 501, "hdid-pid": 123, "image-path": url}
        self.assertEqual(image_pids([own, {}, {**own, "owner-uid": 502},
                                    *[{**own, "image-path": x} for x in (
                                        url.replace("127.0.0.1", "other"),
                                        url.replace("http://", "file:///"),
                                        url + "?x", url.replace("-abcd", ""))]], 501), [123])
        with self.assertRaises(ValueError):
            image_pids([own, own], 501)
        for value in [None, False, 1, "123"]:
            with self.assertRaises(ValueError):
                image_pids([{**own, "hdid-pid": value}], 501)

    def test_ps_time_and_identity(self):
        data = " 111 0:01.23  512 /usr/libexec/diskimagesiod\n222 01:00.00 3072 /usr/libexec/diskimagesiod"
        self.assertEqual(counters(data, [111, 222]), {111: (1.23, .5), 222: (60, 3)})
        self.assertAlmostEqual(cpu_seconds("1-01:02:03.45"), 90123.45)
        with self.assertRaises(RuntimeError):
            counters(data, [111])
        with self.assertRaises(RuntimeError):
            counters(data.replace("diskimagesiod", "other"), [111, 222])

    def test_memory_requires_every_expected_process(self):
        data = ("PID COMMAND MEM CMPRS\n10 diskimagesiod 15M 128K\n12 diskimagesiod 1G 0B\n"
                "100 other 300K 0B\n")
        self.assertEqual(memory(data, [10, 12]), {10: (15, .125), 12: (1024, 0)})
        with self.assertRaises(RuntimeError):
            memory(data, [10, 12, 18])
        with self.assertRaises(RuntimeError):
            memory(data, [100])


if __name__ == "__main__":
    unittest.main()
