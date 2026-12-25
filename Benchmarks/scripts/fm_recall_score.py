#!/usr/bin/env python3
"""Score wax-fm-bench answers.

    python3 -I fm_recall_score.py --data fm-recall.json [--failures] answers.jsonl [more.jsonl ...]

An answer is right when it matches every group in the question's `accept` (any pattern in a
group counts) and nothing in `reject`. For `unknown` questions, right means the model says it
does not know. Patterns are case-insensitive regular expressions, so read the failures too.
"""
import argparse
import json
import re
import statistics
from collections import defaultdict

ABSTAIN = re.compile(
    r"don't know|do not know|don't have|do not have|not sure|no information|no record|unknown"
    r"|haven't (told|mentioned|shared)|(isn't|is not|not|wasn't) (mentioned|provided|specified|known|available|listed|recorded)"
    r"|do(es)?(n't| not) (say|mention|specify|include|list|recall|provide)"
    r"|(can't|cannot|couldn't|could not) (find|recall|tell|provide|determine|access|confirm)"
    r"|\bno (specific )?[a-z ]*(is|was) provided"
    r"|\bno (memory items|memories|items) (directly )?(mention|indicate|say|show)"
    r"|unable to|need more|could you (tell|provide|share)|please (tell|provide|share)"
)
# "My dog is called Biscuit": the model speaks of the user's facts as its own.
FIRST_PERSON = re.compile(r"^\W*(my|our|i)\b(?! (don't|do not|can't|cannot|recall|remember|see|think|recommend|would))")


def normalize(text):
    return text.lower().replace("\u2019", "'").replace("\u202f", " ").replace("\u00a0", " ")


def is_right(question, answer):
    text = normalize(answer)
    if any(re.search(pattern, text) for pattern in question["reject"]):
        return False
    if question["category"] == "unknown":
        return bool(ABSTAIN.search(text))
    return all(any(re.search(p, text) for p in group) for group in question["accept"])


def percent(part, whole):
    return f"{100 * part / whole:.0f}% ({part}/{whole})" if whole else "-"


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--data", required=True)
    parser.add_argument("--failures", action="store_true", help="print every wrong answer")
    parser.add_argument("answers", nargs="+")
    args = parser.parse_args()

    with open(args.data, encoding="utf-8") as handle:
        questions = {q["id"]: q for q in json.load(handle)["questions"]}

    for path in args.answers:
        with open(path, encoding="utf-8") as handle:
            rows = [json.loads(line) for line in handle]
        if not rows:
            print(f"\n{path}: no rows")
            continue
        for row in rows:
            row["right"] = row.get("error") is None and is_right(questions[row["id"]], row["answer"])
        answered = [r for r in rows if r["gold"]]
        shown = [r for r in answered if set(r["gold_shown"]) == set(r["gold"])]
        by_category = defaultdict(list)
        for row in rows:
            by_category[row["category"]].append(row)

        first = rows[0]
        print(f"\n{path}: {first['condition']}, {first['model']} model, {first['noise']} noise turns, "
              f"{first['sampling']} sampling, at most {first['items']} items and {first['characters']} characters")
        print(f"  right answers             {percent(sum(r['right'] for r in rows), len(rows))}")
        print(f"  right, memory questions   {percent(sum(r['right'] for r in answered), len(answered))}")
        print(f"  facts reached the model   {percent(len(shown), len(answered))}")
        print(f"  search miss / model miss  {sum(not r['right'] for r in answered if r not in shown)} / {sum(not r['right'] for r in shown)}")
        print(f"  right when they did       {percent(sum(r['right'] for r in shown), len(shown))}")
        top10 = [r for r in answered if r["gold_ranks"] and all(r["gold_ranks"])]
        print(f"  facts in search top 10    {percent(len(top10), len(answered))}")
        own = [r for r in answered if r["right"]]
        print(f"  right but in first person {percent(sum(bool(FIRST_PERSON.search(normalize(r['answer']))) for r in own), len(own))}")
        print(f"  errors                    {sum(r.get('error') is not None for r in rows)}")
        for key, label in (("shown_tokens", "memory tokens"), ("search_ms", "search ms"), ("total_ms", "whole response ms")):
            values = sorted(r[key] for r in rows)
            print(f"  {label}: median {statistics.median(values):.0f}, p95 {values[int(0.95 * (len(values) - 1))]:.0f}")
        for category, group in by_category.items():
            got = [r for r in group if set(r["gold_shown"]) == set(r["gold"])]
            reach = f"  reached {len(got)}/{len(group)}" if group[0]["gold"] else ""
            print(f"    {category:<12} right {sum(r['right'] for r in group)}/{len(group)}{reach}")
        passes = sorted({r["pass"] for r in rows})
        if len(passes) > 1:
            print("  right by pass: " + ", ".join(
                str(sum(r["right"] for r in rows if r["pass"] == p)) for p in passes))
        if args.failures:
            for row in rows:
                if not row["right"]:
                    missing = sorted(set(row["gold"]) - set(row["gold_shown"]))
                    print(f"  WRONG {row['id']} pass {row['pass']}: {row['question']}")
                    print(f"        answer: {row.get('error') or row['answer']}")
                    if missing:
                        print(f"        not shown: {', '.join(missing)}; ranks {row['gold_ranks']}")


if __name__ == "__main__":
    main()
