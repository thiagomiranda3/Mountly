"""A replayable plan and independent byte-level oracle for a loopback S3 fixture."""

from collections import Counter, defaultdict
from concurrent.futures import ThreadPoolExecutor
import json
import random

BUCKET = "mountly-version-lab"


def plan(s3, base, count, seed, collisions=False, faults=False):
    if not 1 <= count <= 50000:
        raise ValueError("MOUNTLY_LAB_STEPS must be between 1 and 50000")
    s3.create_bucket(Bucket=BUCKET)
    s3.put_bucket_versioning(Bucket=BUCKET, VersioningConfiguration={"Status": "Enabled"})
    assert s3.get_bucket_versioning(Bucket=BUCKET).get("Status") == "Enabled"
    rng = random.Random(seed)
    names = [f"slot-{i:02}.bin" for i in range(16)]
    active = set()
    injected = {}
    if faults:
        if not collisions:
            raise ValueError("Use MOUNTLY_LAB_PAIR=1 for mixed faults")
        import version_faults
        injected = version_faults.positions(rng, count)
    steps = []
    for index in range(count):
        present = sorted(active)
        free = sorted(set(names) - active)
        choices = ["update", "reset", "damage", "full", "reopen", "duel"]
        if present:
            choices.extend(["delete", "stale", "update"])
        if present and free:
            choices.extend(["copy", "move"])
            if collisions:
                choices.extend(["race-copy", "race-move", "race-delete"])
        if free:
            choices.extend(["create", "create"])
        op = injected.get(index) or rng.choice(choices)
        source = rng.choice(present if op.startswith("race-") or op in ("copy", "delete", "move", "stale") else
                            free if op == "create" else names)
        target = rng.choice(free) if op in ("move", "copy", "race-copy", "race-move") else ""
        if op in ("create", "update", "duel", "exit-after", "lose-reply", "pause"):
            active.add(source)
        if op in ("move", "delete"):
            active.remove(source)
        if target:
            active.add(target)
        steps.append(dict(op=op, source=source, target=target, client=rng.randrange(2),
                          text=f"{seed}-{index:06d}-" + rng.randbytes(rng.choice([1, 32, 1024])).hex()))
    path = base / "plan.json"
    path.write_text(json.dumps(steps))
    print(f"Version lab seed={seed} steps={count} operations={dict(Counter(s['op'] for s in steps))}", flush=True)
    return path, steps


def verify(s3, base, steps):
    winners = json.loads((base / "winners.json").read_text())
    peer = base / "winners-peer.json"
    if peer.exists():
        import sqlite3
        assert winners == json.loads(peer.read_text()), "Writer disagreement"
        for index, winner in winners.items():
            step = steps[int(index)]
            loser = 1 - winner
            pending = list((base / f"pending-{index}-{loser}").glob("*/*/journal.sqlite"))
            assert len(pending) == 1, "Missing losing writer"
            with sqlite3.connect(pending[0].as_uri() + "?mode=ro", uri=True) as db:
                assert db.execute("SELECT state,path FROM upload").fetchall() == [("conflict", step["source"])]
            assert pending[0].with_name("upload.data").read_bytes() == (step["text"] + str(loser)).encode()
            assert not list((base / f"pending-{index}-{winner}").glob("*/*/journal.sqlite"))
        print(f"PASS independent processes, {len(winners)} intact losing edits after exit", flush=True)
    if any(step["op"] == "tiny" for step in steps):
        import version_faults
        version_faults.verify(base, steps)
    current, history = {}, defaultdict(list)
    deleted = Counter()
    for index, step in enumerate(steps):
        source, target, op = step["source"], step["target"], step["op"]
        if op in ("create", "update", "duel", "exit-after", "lose-reply", "pause"):
            writer = winners[str(index)] if op == "duel" else step["client"]
            assert writer in (0, 1)
            body = (step["text"] + str(writer)).encode()
            current[source] = body
            history[source].append(body)
        if op.startswith("race-"):
            # The independent writer wins after the first client inspected
            # the source and before it can publish or remove anything.
            key = source if op == "race-delete" else target
            body = (step["text"] + str(1 - step["client"])).encode()
            current[key] = body
            history[key].append(body)
        if op in ("move", "copy"):
            current[target] = current[source]
            history[target].append(current[source])
        if op in ("delete", "move"):
            del current[source]
            deleted[source] += 1

    versions, markers = [], Counter()
    for page in s3.get_paginator("list_object_versions").paginate(Bucket=BUCKET):
        versions.extend(page.get("Versions", []))
        markers.update(v["Key"] for v in page.get("DeleteMarkers", []))
    assert markers == deleted, (markers, deleted)
    assert len(versions) == sum(map(len, history.values())), "Missing or extra object version"

    def read(v):
        record = s3.get_object(Bucket=BUCKET, Key=v["Key"], VersionId=v["VersionId"])
        return v["Key"], v["IsLatest"], record["Body"].read()

    observed, live = defaultdict(list), {}
    with ThreadPoolExecutor(max_workers=4) as pool:
        for key, latest, body in pool.map(read, versions):
            observed[key].append(body)
            if latest:
                live[key] = body
    assert live.keys() == current.keys(), "Unexpected set of live objects"
    for key, body in current.items():
        assert live[key] == body, f"Wrong current bytes for {key}"
    for key, values in history.items():
        assert Counter(observed[key]) == Counter(values), f"Version mismatch for {key}"
    uploads = s3.list_multipart_uploads(Bucket=BUCKET)
    assert not uploads.get("Uploads"), "Abandoned multipart upload"
    print(f"PASS version lab {len(steps)} steps, {len(versions)} versions, "
          f"{sum(markers.values())} deletions, {len(live)} live files, {len(winners)} races", flush=True)


async def pair(env):
    import asyncio
    import contextlib
    from pathlib import Path
    import uuid

    root = Path(env["MOUNTLY_LAB_PLAN"]).parent
    mixed = env.get("MOUNTLY_LAB_FAULTS") == "1"
    manager = contextlib.nullcontext(env)
    if mixed:
        import version_faults
        manager = version_faults.environments(env)

    async def worker(role, settings):
        command = ["swift", "test", "--scratch-path", f".build/version-pair-{role}",
                   "--filter", "versionLaboratory"]
        job = dict(settings, MOUNTLY_LAB_ROLE=str(role), MOUNTLY_LAB_ID=str(uuid.uuid4()))
        restarting = root / f"restart-{role}.json"
        last = -1
        while True:
            process = await asyncio.create_subprocess_exec(*command, env=job)
            code = await process.wait()
            if code == 0:
                if restarting.exists():
                    raise RuntimeError("Skipped an interrupted publication")
                return 0
            if not mixed or not restarting.is_file():
                (root / "failed").touch()
                return code
            index = json.loads(restarting.read_text())["index"]
            if index <= last or not (root / f"step-{index}-{role}-exit").exists():
                (root / "failed").touch()
                return code
            last = index
            print(f"Restarting writer {role} after controlled exit at {index}", flush=True)
            if "--skip-build" not in command:
                command.append("--skip-build")

    with manager as settings:
        results = await asyncio.gather(*(worker(i, settings) for i in (0, 1)),
                                       return_exceptions=True)
    for result in results:
        if isinstance(result, BaseException):
            raise result
    return int(any(results))
