#!/usr/bin/env python3
"""Scores the answers of a run and compares the systems.

    python3 score.py RUN [RUN ...] [--json results.json] [--wrong SYSTEM]
    python3 score.py RUN [RUN ...] --check 200 > check.jsonl     answers to read, without saying whose they are
"""
import argparse
import json
import random
import statistics
import sys
from collections import defaultdict
from math import comb, sqrt
from pathlib import Path

import benchdata as b


def interval(right, all):
    """Wilson's 95% interval."""
    if not all:
        return 0.0, 0.0
    z, p = 1.96, right / all
    middle, half = p + z * z / (2 * all), z * sqrt(p * (1 - p) / all + z * z / (4 * all * all))
    return (middle - half) / (1 + z * z / all), (middle + half) / (1 + z * z / all)


def sign_test(a, b):
    """How likely a difference like this is by chance: an exact two-sided sign test over the questions that only one
    of the two has right."""
    few, all = min(a, b), a + b
    return min(1.0, 2 * sum(comb(all, k) for k in range(few + 1)) / 2**all) if all else 1.0


def load(run):
    """The answers in a run by system and budget."""
    found = {}
    for path in sorted(Path(run).glob("answers-*.jsonl")):
        rows = [json.loads(line) for line in path.read_text(encoding="utf-8").splitlines()]
        if rows:
            found[rows[0]["system"], rows[0]["budget"]] = {r["id"]: r for r in rows}
    return found


def reached(question, asked, row):
    """Whether the part that answers the question was in what the model got."""
    memory = " ".join(b.normal(row["memory"]).split())
    # Wax 1 adds dates in brackets, so the start of each part has to do.
    return all(" ".join(b.normal(e).split())[:25] in memory for e in asked["evidence"])


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("runs", nargs="+", type=Path)
    p.add_argument("--practice", action="store_true")
    p.add_argument("--json", type=Path)
    p.add_argument("--wrong")
    p.add_argument("--check", type=int)
    args = p.parse_args()
    questions = b.practice()[1] if args.practice else b.questions()
    results, pool = [], {}
    for run in args.runs:
        asked = {r["id"]: r for r in map(json.loads, (run / "questions.jsonl").read_text().splitlines())}
        size = sum(1 for _ in open(run / "messages.jsonl", encoding="utf-8"))
        answers, right = load(run), {}
        for key, rows in answers.items():
            there = [q for q in questions if q.id in rows]
            good = {q.id: not rows[q.id].get("error") and b.is_right(q, rows[q.id]["answer"]) for q in there}
            right[key] = good
            with_answer = [q for q in there if q.gold]
            kinds = defaultdict(list)
            for q in there:
                kinds[q.kind].append(good[q.id])
                pool[q.text, rows[q.id]["answer"]] = good[q.id]
            low, high = interval(sum(good.values()), len(good))
            results.append({
                "messages": size, "system": key[0], "budget": key[1], "questions": len(there),
                "right": sum(good.values()), "low": low, "high": high,
                "reached": sum(reached(q, asked[q.id], rows[q.id]) for q in with_answer), "answerable": len(with_answer),
                "tokens": statistics.median(rows[q.id]["memoryTokens"] for q in there),
                "answer_ms": statistics.median(rows[q.id]["ms"] for q in there),
                "errors": sum(bool(rows[q.id].get("error")) for q in there),
                "kinds": {k: [sum(v), len(v)] for k, v in kinds.items()},
                "model": next(iter(rows.values()))["model"],
            })
            if args.wrong == key[0]:
                for q in there:
                    if not good[q.id]:
                        row = rows[q.id]
                        got = "had it" if reached(q, asked[q.id], row) else "did not get it"
                        print(f"{size} {key[1]} {q.id} ({got}) {q.text}\n    {row.get('error') or row['answer']}")
        if args.check or args.wrong:
            continue
        print(f"\n{size:,} messages")
        for r in sorted((r for r in results if r["messages"] == size), key=lambda r: -r["right"]):
            share = f"{100 * r['right'] / r['questions']:.1f}% ({100 * r['low']:.0f} to {100 * r['high']:.0f})"
            kinds = " ".join(f"{k} {v[0]}/{v[1]}" for k, v in r["kinds"].items())
            print(
                f"  {r['system']:<20} {r['budget']:>5}  {r['right']:>3}/{r['questions']} {share:<20} reached "
                f"{r['reached']}/{r['answerable']}, {r['tokens']:.0f} tokens, {r['answer_ms']:.0f} ms, {r['errors']} errors\n"
                f"      {kinds}"
            )
        for (system, budget), good in right.items():
            other = right.get(("wax-2", budget or 1000))
            if other and system != "wax-2" and good.keys() == other.keys():
                mine = sum(other[i] and not good[i] for i in good)
                theirs = sum(good[i] and not other[i] for i in good)
                print(f"  wax-2 {budget or 1000} against {system}: only wax-2 {mine}, only the other {theirs}, "
                      f"p = {sign_test(mine, theirs):.3g}")
    if args.check:
        pick = random.Random(7).sample(sorted(pool), min(args.check, len(pool)))
        for question, answer in pick:
            sys.stdout.write(json.dumps({"question": question, "answer": answer, "scored": pool[question, answer]}) + "\n")
    if args.json:
        args.json.write_text(json.dumps(results, indent=1) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
