"""Read cumulative counters for this user's local Mountly disk image helpers.

No privileged access. Never log image URLs, mount names or process arguments.
"""
import argparse
import os
import plistlib
import re
import subprocess
import time


IMAGE = re.compile(r"http://127\.0\.0\.1:[0-9]+/[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}/Mountly\.dmg")


def image_pids(images, uid):
    result = set()
    for item in images:
        if item.get("owner-uid") != uid or not IMAGE.fullmatch(item.get("image-path", "")):
            continue
        pid = item.get("hdid-pid")
        if type(pid) is not int or pid <= 1 or pid in result:
            raise ValueError("Expected one distinct process per local image")
        result.add(pid)
    return sorted(result)


def current():
    data = subprocess.check_output(["/usr/bin/hdiutil", "info", "-plist"], timeout=15)
    return image_pids(plistlib.loads(data)["images"], os.getuid())


def cpu_seconds(clock):
    hms = re.fullmatch(r"(?:(\d+)-)?(?:(\d+):)?(\d+):(\d+\.\d+)", clock)
    if not hms:
        raise ValueError("Unsupported ps time")
    days, hours, minutes, seconds = hms.groups("0")
    return ((int(days) * 24 + int(hours)) * 60 + int(minutes)) * 60 + float(seconds)


def mib(value):
    size = re.fullmatch(r"([\d.]+)([BKMG]?)", value)
    if not size:
        raise ValueError("Unsupported top size")
    return float(size[1]) * 1024 ** ("BKMG".index(size[2] or "B") - 2)


def counters(data, pids):
    values = {}
    for row in data.splitlines():
        pid, clock, rss, executable = row.split(None, 3)
        if executable != "/usr/libexec/diskimagesiod":
            raise RuntimeError("Unexpected process for local image")
        values[int(pid)] = cpu_seconds(clock), int(rss) / 1024
    if sorted(values) != pids:
        raise RuntimeError("A local image process changed")
    return values


def memory(data, pids):
    values = {}
    for line in data.splitlines():
        columns = line.split()
        if columns and columns[0].isdigit() and int(columns[0]) in pids:
            if len(columns) != 4 or columns[1] != "diskimagesiod":
                raise RuntimeError("Unexpected top columns")
            values[int(columns[0])] = mib(columns[2]), mib(columns[3])
    if sorted(values) != pids:
        raise RuntimeError("Missing local image memory sample")
    return values


def sample(pids):
    cmd = ["/bin/ps", "-p", ",".join(map(str, pids)), "-o", "pid=,time=,rss=,comm="]
    stamp = time.clock_gettime_ns(time.CLOCK_MONOTONIC_RAW)
    cpu = counters(subprocess.check_output(cmd, text=True, env={"LC_ALL": "C"}, timeout=10), pids)
    top = ["/usr/bin/top", "-l", "1", "-stats", "pid,command,mem,cmprs"]
    for pid in pids:
        top.extend(["-pid", str(pid)])
    mem = memory(subprocess.check_output(top, text=True, env={"LC_ALL": "C"}, timeout=10), pids)
    if current() != pids:
        raise RuntimeError("The set of local disks changed")
    print("IMAGES", stamp, "count", len(pids),
          "cpu_s", round(sum(u for u, _ in cpu.values()), 2),
          "MEM_MiB", round(sum(m for m, _ in mem.values()), 3),
          "compressed_MiB", round(sum(c for _, c in mem.values()), 3),
          "rss_MiB", round(sum(r for _, r in cpu.values()), 3), flush=True)
    return stamp, cpu


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("disks", type=int, help="Expected count of all current user's local Mountly disks")
    parser.add_argument("seconds", type=int, nargs="?", default=0, help="Optional second sample after N seconds")
    args = parser.parse_args()
    if args.disks < 1 or not 0 <= args.seconds <= 86400:
        parser.error("Expected at least one disk and 0...86400 seconds")
    pids = current()
    if len(pids) != args.disks:
        parser.error(f"Found {len(pids)} local image processes")
    start, before = sample(pids)
    if args.seconds:
        time.sleep(args.seconds)
        end, after = sample(pids)
        duration = (end - start) / 1e9
        delta = [after[pid][0] - before[pid][0] for pid in pids]
        if min(delta) < 0:
            raise RuntimeError("CPU counter reset")
        print("DELTA", round(duration, 3), "cpu_s", round(sum(delta), 2),
              "cpu_pct", round(sum(delta) * 100 / duration, 4), "active", sum(x > 0 for x in delta))


if __name__ == "__main__":
    main()
