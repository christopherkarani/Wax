#!/usr/bin/env python3
"""Judges a log.jsonl written by WaxLockCheck. Exits 0 only when the check passed.

    check_log.py locked  log.jsonl [--min-rounds 20]
    check_log.py suspend log.jsonl --cycles N            # the app must survive every cycle
    check_log.py suspend log.jsonl --cycles N --control  # iOS must have ended the app
"""
import argparse
import json
import sys

DEFAULT_STORES = ["own-default", "own-reopened", "group-default"]


def check_locked(events, min_rounds):
    problems = []
    sealed = [e for e in events if e["event"] == "round" and e["protectedData"] == "sealed"]
    for store in DEFAULT_STORES:
        rounds = [e for e in sealed if e["store"] == store]
        good = [e for e in rounds if e.get("recalled") == "true"]
        modes = sorted({e.get("mode", "-") for e in rounds})
        print(f"{store}: {len(good)}/{len(rounds)} saved and recalled while locked, search {modes}")
        if len(rounds) < min_rounds:
            problems.append(f"{store}: only {len(rounds)} locked rounds, need {min_rounds}")
        if len(good) != len(rounds):
            problems.append(f"{store}: {[e for e in rounds if e not in good][:3]}")
    control = [e for e in sealed if e["store"] == "own-complete"]
    failed = [e for e in control if "error" in e]
    print(f"own-complete (control): {len(failed)}/{len(control)} refused while locked")
    if not control or len(failed) != len(control):
        problems.append("the sealed control store kept working, so the phone was not really locked")
    if any(e["event"] == "fatal" for e in events):
        problems.append("the app reported a fatal error")
    if sum(e["event"] == "launch" for e in events) != 1:
        problems.append("the app was launched more than once")
    return problems


def check_suspend(events, cycles, control):
    launches = [e for e in events if e["event"] == "launch"]
    phases = [e["phase"] for e in events if e["event"] == "phase"]
    failures = [e for e in events if e["event"] in ("save-failed", "fatal")]
    backgrounds = phases.count("background")
    # A gap between two lines of one process shows that it really was suspended.
    gaps = 0
    for before, after in zip(events, events[1:]):
        if before["pid"] == after["pid"] and seconds(after) - seconds(before) > 5:
            gaps += 1
    print(f"launches {len(launches)}, backgrounded {backgrounds}, suspended and resumed {gaps}, "
          f"failures {len(failures)}")
    if control:
        return [] if len(launches) > 1 else ["the control was never ended, so this setup proves nothing"]
    problems = []
    if len(launches) != 1:
        problems.append(f"the app was ended and relaunched {len(launches) - 1} times")
    if backgrounds < cycles or gaps < cycles:
        problems.append(f"need {cycles} suspensions")
    if failures:
        problems.append(f"failures: {failures[:3]}")
    return problems


def seconds(event):
    from datetime import datetime
    return datetime.fromisoformat(event["time"].replace("Z", "+00:00")).timestamp()


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("check", choices=["locked", "suspend"])
    parser.add_argument("log")
    parser.add_argument("--min-rounds", type=int, default=20)
    parser.add_argument("--cycles", type=int, default=1)
    parser.add_argument("--control", action="store_true")
    args = parser.parse_args()
    with open(args.log, encoding="utf-8") as handle:
        events = [json.loads(line) for line in handle if line.strip()]
    if args.check == "locked":
        problems = check_locked(events, args.min_rounds)
    else:
        problems = check_suspend(events, args.cycles, args.control)
    for problem in problems:
        print(f"FAIL: {problem}")
    print("FAILED" if problems else "PASSED")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
