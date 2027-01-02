#!/usr/bin/env python3
"""Waits until Spotlight also finds by meaning, which begins long after it finds the words.

    python3 spotlight.py RUN APP [--hours 24]

The app puts the made-up messages of data/probes.txt among the others when it fills the index. This asks for each in
other words every five minutes and writes what was found to RUN/spotlight.jsonl. It is ready when the same ones were
found for half an hour, some of them at the beginning, in the middle and at the end, and the processes that read for
the meaning are quiet. Then it takes them out: first most of them, to see that the rest is still found, then the rest."""

import argparse
import json
import subprocess
import time
from pathlib import Path

STEP, STABLE, QUIET = 300, 1800, 0.1  # seconds, seconds, share of one processor core
WORKERS = ("/spotlightknowledged", "/spotlightknowledged.updater")


def third(probe, all):
    return probe * 3 // all


def ready(rows, all):
    """Whether the last half hour of rows shows that Spotlight has read everything that it will."""
    if not rows or rows[-1]["seconds"] - rows[0]["seconds"] < STABLE:
        return False
    first = max(i for i, r in enumerate(rows) if rows[-1]["seconds"] - r["seconds"] >= STABLE)
    late = rows[first:]
    found = late[-1]["found"]
    if {third(p, all) for p in found} != {0, 1, 2}:
        return False
    # How busy it was is measured since the row before, so the first row says nothing about this half hour.
    return all_same(late) and max(r["busy"] for r in late[1:]) < QUIET


def all_same(rows):
    return all(r["found"] == rows[0]["found"] for r in rows)


def worked(listing=None):
    """The processor time in seconds of the processes that read for the meaning."""
    total = 0.0
    if listing is None:
        listing = subprocess.run(["ps", "-Axo", "time,comm"], capture_output=True, text=True, check=True).stdout
    for line in listing.splitlines():
        spent, _, name = line.strip().partition(" ")
        if name.strip().endswith(WORKERS):
            for part, unit in zip(reversed(spent.split(":")), (1, 60, 3600)):
                total += float(part) * unit
    return total


class App:
    def __init__(self, app, run):
        self.app, self.run = app, run

    def __call__(self, command, *more):
        for _ in range(4):
            try:
                done = subprocess.run([self.app, command, "--run", self.run, *more], capture_output=True, text=True, timeout=600)
            except subprocess.TimeoutExpired:
                print(f"  {command} did not end in ten minutes", flush=True)
                continue
            if done.returncode:
                raise SystemExit(f"{command}: {done.stderr[-500:]}")
            return json.loads(done.stdout.splitlines()[-1])
        raise SystemExit(f"{command} never ended")


def wait(app, path, hours, begun):
    rows, spent, at = [], worked(), time.time()
    while True:
        seen = app("probe")
        time.sleep(1)
        now, total = time.time(), worked()
        # It may have been started anew, and then counts from zero.
        busy = (total - spent if total >= spent else total) / (now - at)
        spent, at = total, now
        rows.append({"seconds": round(now - begun), "found": seen["found"], "busy": round(busy, 3)})
        with open(path, "a", encoding="utf-8") as out:
            out.write(json.dumps(rows[-1]) + "\n")
        print(f"  {len(seen['found'])} of {seen['all']} by meaning after {(now - begun) / 3600:.1f} h, busy {busy:.0%}", flush=True)
        if ready(rows, seen["all"]):
            return "ready", seen
        if now - begun > hours * 3600:
            return "limit", seen
        time.sleep(STEP)


def take_out(app, seen):
    found, all = seen["found"], seen["all"]
    keep = [next(p for p in found if third(p, all) == n) for n in sorted({third(p, all) for p in found})]
    left = app("unprobe", "--keep", ",".join(map(str, keep)))
    if left["there"] != keep:
        raise SystemExit(f"probes {left['there']} are in the index and not {keep}")
    still = app("probe")["found"]
    gone = app("unprobe")
    if gone["there"]:
        raise SystemExit(f"probes {gone['there']} are still in the index")
    return {"kept": keep, "still_found": still}


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("run", type=Path)
    p.add_argument("app")
    p.add_argument("--hours", type=float, default=24)
    args = p.parse_args()
    begun = (args.run / "indexed").stat().st_mtime
    app = App(args.app, args.run)
    state, seen = wait(app, args.run / "spotlight.jsonl", args.hours, begun)
    result = {"state": state, "hours": round((time.time() - begun) / 3600, 2), "found": seen["found"], "all": seen["all"]}
    result |= take_out(app, seen)
    (args.run / "ready.json").write_text(json.dumps(result) + "\n", encoding="utf-8")
    print(f"  {state} after {result['hours']} h: {result}")


if __name__ == "__main__":
    main()
