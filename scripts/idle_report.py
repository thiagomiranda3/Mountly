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
            elif tag in ("Stack", "VM_ALLOCATE", "IOKit", "CoreAnimation") and values[1] != "Guard":
                stage[tag] = mib(values[2])
    if not samples or len(rows) != len(samples):
        raise ValueError("Missing interval or sampler output")
    for row, v in zip(rows, samples):
        row.update(seconds=float(v[1]), cpu_pct=float(v[5]), requests=int(v[-4]), bytes=int(v[-1]),
                   interrupt_wakeups=int(v[14]), package_wakeups=int(v[18]))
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


def main():
    p = argparse.ArgumentParser()
    p.add_argument("log", type=Path)
    p.add_argument("--json", action="store_true")
    p.add_argument("--cycles", type=int)
    p.add_argument("--volumes", type=int)
    p.add_argument("--automatic", type=int)
    p.add_argument("--final-seconds", type=int)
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
