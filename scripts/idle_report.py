"""Read aggregate benchmark output. No process mappings, filenames or credentials."""
import argparse
import json
import math
from pathlib import Path
import re


def mib(value):
    unit = re.fullmatch(r"([\d.]+)([BKMGT]?)", value)
    if unit is None:
        raise ValueError(f"Unknown vmmap size {value}")
    return round(float(unit[1]) * 1024 ** ("BKMGT".index(unit[2] or "B") - 2), 4)


def resources(fields):
    if "io" not in fields:
        return None
    i, c, b, p = (fields.index(key) for key in ("io", "connected", "cache", "peak"))
    try:
        return dict(read_bytes=int(fields[i+1]), written_bytes=int(fields[i+2]),
                    logical_writes=int(fields[i+3]), peak_footprint_bytes=int(fields[p+1]),
                    channels=tuple(int(fields[c+n]) for n in (1, 2)),
                    cached_bytes=tuple(int(fields[b+n]) for n in (1, 2)))
    except IndexError as exc:
        raise ValueError("Incomplete process sample") from exc


def parse(text):
    rows, samples = [], []
    stage = None
    heap = False
    for line in text.splitlines():
        values = line.split()
        if not values:
            continue
        tag = values[0]
        if tag == "IDLE":
            # benchmark.sh prints sampled rows first, then the original log.
            # The latter starts with a second START and no vmmap beneath it.
            if not samples and rows and not rows[-1]["START"] and "END" not in rows[-1]:
                rows.pop()
            stage = None
            samples.append(values)
        elif not samples and tag in {"START", "END", "DETACHED"}:
            if tag == "START":
                # Ignore the first copied line of the raw process log at the
                # end. A genuine duplicate lacks matching IDLE samples.
                if rows and "DETACHED" in rows[-1] and "cycle" in values and int(values[values.index("cycle") + 1]) == 1:
                    stage = None
                    continue
                if "cycle" in values and int(values[values.index("cycle") + 1]) != len(rows) + 1:
                    raise ValueError("Sampler lost or duplicated a cycle")
                rows.append({"volumes": int(values[1]), "automatic": int(values[3]),
                             "condition": values[values.index("pressure") + 1] if "pressure" in values else "system",
                             "seconds_requested": int(values[-1]) if "duration" in values else 0})
            if not rows or tag in rows[-1]:
                raise ValueError("Unexpected sample " + tag)
            if tag == "END" and int(values[1]) != rows[-1]["volumes"]:
                raise ValueError("Number of mounted disks changed")
            if tag == "DETACHED" and int(values[1]) != len(rows):
                raise ValueError("Detached sample belongs to a different cycle")
            stage = rows[-1][tag] = {}
            heap = False
            if tag == "DETACHED":
                stage.update(footprint_bytes=int(values[3]), rss_bytes=int(values[5]))
        elif stage is not None:
            if line.startswith("MALLOC ZONE"):
                heap = True
            elif tag == "TOTAL":
                if heap:
                    stage.update(heap_resident=mib(values[2]), heap_dirty=mib(values[3]),
                                 allocated=mib(values[6]), fragmentation=mib(values[7]),
                                 allocations=int(values[5]))
                else:
                    stage.update(dirty=mib(values[3]), regions=int(values[-1]))
            elif line.startswith("mapped file "):
                stage["mapped_resident"] = mib(values[3])
            elif tag in ("Malloc", "MALLOC") and len(values) > 5 and values[2] == "(empty)":
                stage["empty_" + values[1].lower() + "_dirty"] = mib(values[5])
            elif tag in ("Stack", "VM_ALLOCATE", "IOKit", "CoreAnimation") and values[1] != "Guard":
                stage[tag] = mib(values[2])
    if not samples or len(rows) != len(samples):
        raise ValueError("Missing interval or sampler output")
    for row, v in zip(rows, samples):
        row.update(seconds=float(v[1]), cpu_pct=float(v[5]), requests=int(v[-4]), bytes=int(v[-1]),
                   interrupt_wakeups=int(v[14]), package_wakeups=int(v[18]))
        usage = resources(v)
        if usage:
            for key in ("channels", "cached_bytes"):
                for stage, value in zip(("START", "END"), usage.pop(key)):
                    if stage not in row:
                        raise ValueError("Missing " + stage)
                    row[stage][key] = value
            row.update(usage)
        if any(not math.isfinite(row[k]) or row[k] < 0 for k in ("seconds", "cpu_pct")):
            raise ValueError("Invalid duration or CPU time")
        if row["seconds"] < row["seconds_requested"] or row["requests"] or row["bytes"]:
            raise ValueError("Interval too short or remote traffic detected")
        for step, i in (("START", 0), ("END", 1)):
            if step not in row:
                raise ValueError("Missing " + step)
            row[step].update(footprint_bytes=int(v[7 + i]), rss_bytes=int(v[10 + i]))
        for step in ("START", "END", "DETACHED"):
            if "allocated" not in row.get(step, {}):
                raise ValueError("Missing vmmap summary for " + step)
    return rows


def idle_connections(log, spans):
    if any(a < 0 or (b is not None and b < a) for a, b in spans):
        raise ValueError("Invalid connection lifetime")
    rows = []
    previous = 0
    for line in log.splitlines():
        if not line.startswith("IDLE "):
            continue
        fields = line.split()
        i = fields.index("window")
        start, end = map(int, fields[i+1:i+3])
        seconds = float(fields[1])
        if (not math.isfinite(seconds) or seconds <= 0 or start < previous or end <= start
                or abs((end - start) / 1e9 - seconds) > 1):
            raise ValueError("Inconsistent idle clocks")
        previous = end
        before = sum(a < start and (b is None or b > start) for a, b in spans)
        opened = sum(start <= a <= end for a, _ in spans)
        after = sum(a <= end and (b is None or b > end) for a, b in spans)
        rows.append((before, opened, after))
    return rows


def bench_log(env):
    tag = env.get("MOUNTLY_BENCH_TAG", "")
    if not re.fullmatch(r"[a-zA-Z0-9_-]*", tag):
        raise ValueError("Invalid benchmark tag")
    log = Path(__file__).resolve().parents[1] / ".build" / f"bench{tag}.log"
    return log.read_text()


def require_released(kind, env, spans):
    verify_released(kind, bench_log(env), spans, len(env["MOUNTLY_BENCH_COUNTS"].split(",")))


def read_coverage(log, traces, length):
    """Count the bytes read at the origin, including data ahead of a requested range."""
    idle_connections(log, [])  # Check ordering and duration of every window.
    idle = [row.split() for row in log.splitlines() if row.startswith("IDLE ")]
    loads = [row.split() for row in log.splitlines() if row.startswith("LOAD ")]
    if not loads or len(idle) != len(loads) or length < 1:
        raise ValueError("Missing mounted read or idle window")
    reports = []
    previous = consumed = 0
    for fields, load in zip(idle, loads):
        i = fields.index("window")
        start, end = map(int, fields[i+1:i+3])
        files = [ranges for tick, ranges in traces if previous <= tick < start]
        consumed += len(files)
        previous = end + 1
        delivered = int(load[load.index("bytes")+1])
        cursor = served = 0
        for low, high in sorted(span for ranges in files for span in ranges):
            if not 0 <= low < high <= length or low > cursor:
                raise ValueError("Invalid interval or gap in mounted file")
            served += high - low
            cursor = max(cursor, high)
        if cursor != length or not length <= delivered <= served:
            raise ValueError("Incomplete or inconsistent mounted read")
        reports.append((len(files), served, served - length, delivered))
    if consumed != len(traces):
        raise ValueError("Unexpected open outside a mounted read")
    return reports


def verify_released(kind, log, spans, expected):
    windows = idle_connections(log, spans)
    if not spans or not windows or len(windows) != expected:
        raise RuntimeError("Expected remote connections and complete idle windows")
    for i, (before, opened, after) in enumerate(windows, 1):
        print(kind + "_IDLE", i, "start", before, "new", opened, "end", after, flush=True)
    if any(any(window) for window in windows):
        raise RuntimeError(f"{kind} connection active during the quiet period")
    for line in log.splitlines():
        if line.startswith("IDLE "):
            fields = line.split()
            usage = resources(fields)
            if not usage or any(usage["channels"]) or any(usage["cached_bytes"]):
                raise RuntimeError("Missing samples or channels/cache still in use")
            if int(fields[-4]) or int(fields[-1]):
                raise RuntimeError("Remote traffic during the quiet period")


def main():
    p = argparse.ArgumentParser()
    p.add_argument("log", type=Path)
    p.add_argument("--json", action="store_true")
    p.add_argument("--cycles", type=int)
    p.add_argument("--volumes", type=int)
    p.add_argument("--automatic", type=int)
    p.add_argument("--final-seconds", type=int)
    p.add_argument("--released", action="store_true",
                   help="Require zero cached RAM blocks and zero active channels")
    args = p.parse_args()
    rows = parse(args.log.read_text())
    if args.cycles is not None and len(rows) != args.cycles:
        p.error("Missing or unexpected cycles")
    for field in ("volumes", "automatic"):
        expected = getattr(args, field)
        if expected is not None and any(row[field] != expected for row in rows):
            p.error("Unexpected count for " + field)
    if args.final_seconds is not None and rows[-1]["seconds"] < args.final_seconds:
        p.error("Final measurement was too short")
    if args.released:
        for row in rows:
            for step in ("START", "END"):
                if row[step].get("channels") != 0 or row[step].get("cached_bytes") != 0:
                    p.error("Missing samples or channels/cache still in use")
    if args.json:
        print(json.dumps(rows, indent=2))
        return
    print("cycle condition seconds cpu% ΔRSS_MiB Δphysical_MiB detachedRSS_MiB detachedPhys_MiB heap_MiB fragmentation_MiB mapped_MiB")
    for index, row in enumerate(rows, 1):
        start, end, after = row["START"], row["END"], row["DETACHED"]
        print(index, row["condition"], round(row["seconds"], 2), round(row["cpu_pct"], 4),
              round((end["rss_bytes"] - start["rss_bytes"]) / 2**20, 3),
              round((end["footprint_bytes"] - start["footprint_bytes"]) / 2**20, 3),
              round(after["rss_bytes"] / 2**20, 3), round(after["footprint_bytes"] / 2**20, 3),
              after["allocated"], after["fragmentation"], after.get("mapped_resident"))


if __name__ == "__main__":
    main()
