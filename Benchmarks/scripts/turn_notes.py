#!/usr/bin/env python3
"""Short notes written once per message, so a small budget holds more messages.

A model rewrites each message when it is stored; answering needs no extra model call. The notes
replace the message text in memory_budget.py's candidates, which are then packed in the order
retrieval gave them.

  requests  --data locomo10.json --conversations 0,1,2 --out notes.requests.jsonl
            one request per run of messages, for llm_run.py
  collect   --requests notes.requests.jsonl --responses notes.responses.jsonl --out notes.jsonl
            {"conv", "id", "note"} per message; "" when the message states nothing
  apply     --candidates candidates.jsonl --notes notes.jsonl [--original 0] --out candidates.notes.jsonl
            the best-ranked `--original` messages keep their own words
"""
import argparse
import json
import re
from pathlib import Path

import locomo

SYSTEM = (
    "You shorten chat messages for a memory. For each numbered message, write the shortest note that keeps every "
    "fact in it: what happened, names, places, numbers, titles, times, plans, reasons, opinions and feelings.\n"
    "- The reader sees who wrote each message, so leave out the writer's name and \"I\".\n"
    "- Use as few words as possible, no full sentences: \"kettle broke Tuesday, wants a steel one\".\n"
    "- Say what \"it\", \"that\", \"they\" and \"there\" stand for.\n"
    "- Keep the exact words for things, names and numbers. Keep \"yesterday\" or \"last week\" as written.\n"
    "- Keep small facts too, also those in passing.\n"
    "- Leave out greetings, thanks, praise, encouragement and questions. When nothing is left, write -\n"
    "- Never add anything the message does not say. An answer to a question may use the question to make sense.\n"
    "Reply with one line per message and nothing else: its number, a colon, the note."
)
LINE = re.compile(r"^\s*\[?(\d+)\]?\s*[:.]\s*(.*)$")


def requests(args: argparse.Namespace) -> None:
    wanted = {int(number) for number in args.conversations.split(",")}
    with open(args.data) as handle:
        samples = json.load(handle)
    with open(args.out, "w") as out:
        for conv, sample in enumerate(samples):
            if conv not in wanted:
                continue
            by_date = {}
            for turn in locomo.conversation_turns(sample):
                by_date.setdefault(turn["date"], []).append(turn)
            for number, turns in enumerate(by_date.values()):
                for start in range(0, len(turns), args.turns):
                    before = turns[max(0, start - 4):start]
                    current = turns[start:start + args.turns]
                    lines = ["Earlier messages, only to understand the new ones:"] if before else []
                    lines += [f"{turn['speaker']}: {turn['text']}" for turn in before] + ["", "Messages:"]
                    lines += [f"{i}. {turn['speaker']}: {turn['text']}".replace("\n", " ") for i, turn in enumerate(current, 1)]
                    out.write(json.dumps({
                        "id": f"conv{conv}_{number}_{start}", "conv": conv, "turns": [turn["id"] for turn in current],
                        "system": SYSTEM, "prompt": "\n".join(lines).strip(),
                    }) + "\n")


def collect(args: argparse.Namespace) -> None:
    responses = {entry["id"]: entry for entry in locomo.load_jsonl(args.responses) if not entry.get("error")}
    missing = written = empty = 0
    with open(args.out, "w") as out:
        for request in locomo.load_jsonl(args.requests):
            notes = {}
            for line in responses.get(request["id"], {}).get("response", "").splitlines():
                match = LINE.match(line)
                if match:
                    notes[int(match.group(1))] = match.group(2).strip()
            speakers = dict(re.findall(r"^(\d+)\. ([^:\n]+):", request["prompt"].split("Messages:\n")[-1], re.M))
            for index, turn_id in enumerate(request["turns"], 1):
                if index not in notes:
                    missing += 1  # apply keeps the message's own words
                    continue
                # The packer writes the name in front already.
                note = re.sub(rf"^{re.escape(speakers[str(index)])}(:\s*|\s+(?!and\b|&))", "", notes[index])
                note = "" if note in {"-", "–", "—"} else note
                written += bool(note)
                empty += not note
                out.write(json.dumps({"conv": request["conv"], "id": turn_id, "note": note}) + "\n")
    print(json.dumps({"notes": written, "nothing_to_note": empty, "missing": missing}))


def apply(args: argparse.Namespace) -> None:
    notes = {(entry["conv"], entry["id"]): entry["note"] for entry in locomo.load_jsonl(args.notes)}
    before = after = 0
    with open(args.out, "w") as out:
        for row in locomo.load_jsonl(args.candidates):
            conv = int(re.search(r"\d+", row["qid"].split("_")[0]).group())
            if not any(key[0] == conv for key in notes):
                continue
            docs = []
            for doc in row["docs"]:
                note = notes.get((conv, doc["id"]))
                before += sum(map(len, doc["sentences"]))
                if note is not None and doc["rank"] >= args.original:
                    doc = {**doc, "sentences": [note] if note else []}
                after += sum(map(len, doc["sentences"]))
                if doc["sentences"]:
                    docs.append(doc)
            out.write(json.dumps({**row, "docs": docs}) + "\n")
    print(json.dumps({"length_kept": round(after / max(1, before), 3)}))


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    p = sub.add_parser("requests")
    p.add_argument("--data", required=True, type=Path)
    p.add_argument("--conversations", default="0,1,2")
    p.add_argument("--turns", type=int, default=12)
    p.add_argument("--out", required=True)
    p = sub.add_parser("collect")
    p.add_argument("--requests", required=True)
    p.add_argument("--responses", required=True)
    p.add_argument("--out", required=True)
    p = sub.add_parser("apply")
    p.add_argument("--candidates", required=True)
    p.add_argument("--notes", required=True)
    p.add_argument("--original", type=int, default=0)
    p.add_argument("--out", required=True)
    args = parser.parse_args()
    {"requests": requests, "collect": collect, "apply": apply}[args.command](args)


if __name__ == "__main__":
    main()
