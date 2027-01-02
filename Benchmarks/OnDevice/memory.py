#!/usr/bin/env python3
"""What each memory system gives the model for each question.

    python3 memory.py store  --out RUN --size 10000 --longmemeval longmemeval_s_cleaned.json
    python3 memory.py find   --out RUN --system recent|text-search|perfect|wax-2 [--wax PATH]
    python3 memory.py take   --out RUN --system wax-1 --found found.jsonl

`store` writes messages.jsonl, passages.jsonl and questions.jsonl. `find` asks a system that Python can reach.
`take` reads what another program found, such as the app in `app/`, one line for each question:
{"id": "when-01", "found": [{"id": "<message or passage>", "text": "..."}], "ms": 3.1}, the best first.
Both write memory-<system>.jsonl, which the app gives to the model. Add --practice for the practice questions."""

import argparse
import json
import os
import re
import sqlite3
import statistics
import subprocess
import time
from pathlib import Path

import benchdata as b

BUDGETS = (300, 1000)
PASSAGE = 600
WORD = re.compile(r"[a-z0-9]+")
# The words that SQLite's search would otherwise spend the question on.
STOP = set(
    "a an and are as at be by did do does for from had has have how i in is it its me my of on or that the this to"
    " was we were what when where which who whom whose why will with you your s t m re ve ll am our us".split()
)


def passages(text):
    """Cuts a text at the ends of sentences into parts of at most 600 characters."""
    parts, now = [], ""
    for sentence in re.findall(r"[^.!?\n]*(?:[.!?\n]+|$)\s*", text):
        while len(sentence) > PASSAGE:
            if now.strip():
                parts.append(now.strip())
            now, sentence = "", sentence
            cut = sentence.rfind(" ", 1, PASSAGE)
            cut = cut if cut > 0 else PASSAGE
            parts.append(sentence[:cut].strip())
            sentence = sentence[cut:]
        if len(now) + len(sentence) > PASSAGE:
            parts.append(now.strip())
            now = ""
        now += sentence
    parts.append(now.strip())
    return [p for p in parts if p]


def write(path, rows):
    with open(path, "w", encoding="utf-8") as out:
        for row in rows:
            out.write(json.dumps(row, ensure_ascii=False) + "\n")


def read(path):
    with open(path, encoding="utf-8") as lines:
        return [json.loads(line) for line in lines]


def line(message, text):
    """How anything that was found is shown to the model, whichever system found it."""
    day = time.strftime("%A %-d %B %Y", time.gmtime(message["at"] / 1000))
    who = "the user said" if message["who"] == "user" else "you said"
    return f"- On {day}, {who}: {' '.join(text.split())}"


def make_store(args):
    person, asked = b.practice() if args.practice else (b.persona(), b.questions())
    messages = b.store(person, args.size, args.longmemeval, args.ultrachat)
    rows = [
        {"id": m.id, "at": int(m.at.timestamp() * 1000), "who": m.who, "chat": m.chat, "text": m.text} for m in messages
    ]
    write(args.out / "messages.jsonl", rows)
    parts = [{**r, "id": f"{r['id']}#{n}", "text": p} for r in rows for n, p in enumerate(passages(r["text"]))]
    write(args.out / "passages.jsonl", parts)
    write_questions(args.out, person, asked)
    print(f"{len(rows):,} messages, {len(parts):,} passages, {len(asked)} questions in {args.out}")


def write_questions(folder, person, asked):
    evidence = {m.id: m.evidence for m in person}
    write(
        folder / "questions.jsonl",
        ({"id": q.id, "text": q.text, "gold": q.gold, "evidence": [evidence[g] for g in q.gold]} for q in asked),
    )


def text_search(parts):
    db = sqlite3.connect(":memory:")
    db.execute("create virtual table p using fts5(text, tokenize='porter unicode61')")
    db.executemany("insert into p(rowid, text) values (?, ?)", enumerate(p["text"] for p in parts))

    def find(question):
        words = [w for w in WORD.findall(question["text"].lower()) if w not in STOP]
        if not words:
            return []
        ask = " OR ".join(f'"{w}"' for w in words)
        return [parts[n] for (n,) in db.execute("select rowid from p where p match ? order by rank limit 50", (ask,))]

    return find


def found_by(system, folder):
    if system == "text-search":
        return text_search(read(folder / "passages.jsonl"))
    messages = read(folder / "messages.jsonl")
    if system == "recent":
        latest = read(folder / "passages.jsonl")[-50:][::-1]
        return lambda question: latest
    of = {m["id"]: m for m in messages}

    def perfect(question):
        """The messages that have the answer in them, or only that part if they are long."""
        rows = []
        for id, evidence in zip(question["gold"], question["evidence"]):
            part = next(p for p in passages(of[id]["text"]) if evidence in p or len(of[id]["text"]) <= PASSAGE)
            rows.append({**of[id], "text": part})
        return rows

    return lambda question: exchanges(perfect(question), messages)


def exchanges(found, messages):
    """What was found, each with the other side of it: the reply to a message, or the message before a reply. Of a
    long one, only the beginning."""
    place = {m["id"]: n for n, m in enumerate(messages)}
    rows = []
    for hit in found:
        n = place[hit["id"].split("#")[0]]
        side = n + 1 if messages[n]["who"] == "user" else n - 1
        rows.append(hit)
        if 0 <= side < len(messages):
            other = messages[side]
            if other["chat"] == messages[n]["chat"] and other["who"] != messages[n]["who"]:
                rows.append({"id": other["id"], "text": passages(other["text"])[0]})
    return rows


class Wax2:
    """The wax command, which gets a request in JSON on each line and answers each with a line."""

    def __init__(self, program, folder):
        pipe = subprocess.PIPE
        command = [program, "--store", str(folder / "wax-2"), "call"]
        # As in v2/bench/run.py: Wax refuses to save as the user if an agent runs it. An agent may run this, and
        # what it saves here goes only into a store made for the benchmark.
        env = {k: v for k, v in os.environ.items() if k not in ("CLAUDECODE", "CODEX_THREAD_ID", "CODEX_CI")}
        self.process = subprocess.Popen(command, stdin=pipe, stdout=pipe, encoding="utf-8", env=env)

    def __call__(self, do, **more):
        self.process.stdin.write(json.dumps({"do": do, **more}) + "\n")
        self.process.stdin.flush()
        reply = json.loads(self.process.stdout.readline())
        if "error" in reply:
            raise SystemExit(f"wax could not {do}: {reply['error']}")
        return reply["ok"]


def wax_2(args, asked):
    """Wax 2 writes its own text of any size. It counts tokens as Claude does and Apple's model differently, so this
    asks for several sizes, and the app takes the largest that fits. None of them is chosen by what is in it."""
    wax = Wax2(args.wax, args.out)
    messages = read(args.out / "messages.jsonl")
    begun = time.monotonic()
    for i in range(0, len(messages), 1000):
        rows = messages[i : i + 1000]
        who = {"user": "user", "assistant": "agent"}
        wax("remember", memories=[
            {"text": m["text"], "who": who[m["who"]], "thread": m["chat"], "at": m["at"], "key": m["id"]} for m in rows
        ])
    while not wax("settle", patience=20_000)["settled"]:
        print(f"  reading, {wax('stats')['unread']:,} to go", flush=True)
    print(f"  saved and read in {time.monotonic() - begun:.0f} s")
    now = int(b.NOW.timestamp() * 1000)
    for question in asked[:3]:
        wax("brief", question=question["text"], tokens=1000, ahead=0, now=now)
    for question in asked:
        row = {"id": question["id"], "texts": {}}
        for budget in BUDGETS:
            texts = []
            for share in (3, 2.7, 2.4, 2.2, 2, 1.8, 1.6, 1.4, 1.2, 1, 0.8, 0.6):
                begun = time.monotonic()
                brief = wax("brief", question=question["text"], tokens=int(budget * share), ahead=0, now=now)
                row["ms"] = (time.monotonic() - begun) * 1000
                texts.append(brief["text"].strip())
            row["texts"][str(budget)] = texts
        yield row


def lines(found, messages):
    """What was found as lines with the day and who said it. `at` is there to show them in the order of time."""
    of = {m["id"]: m for m in messages}
    items, seen = [], set()
    for hit in found:
        message = of[hit["id"].split("#")[0]]
        shown = line(message, hit["text"])
        if shown not in seen:
            seen.add(shown)
            items.append({"at": message["at"], "text": shown})
    return items


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("command", choices=["store", "questions", "find", "take"])
    p.add_argument("--out", type=Path, required=True)
    p.add_argument("--size", type=int, default=0)
    p.add_argument("--longmemeval", type=Path)
    p.add_argument("--ultrachat", type=Path, help="for more messages than LongMemEval has")
    p.add_argument("--practice", action="store_true")
    p.add_argument("--system")
    p.add_argument("--found", type=Path)
    p.add_argument("--exchanges", action="store_true", help="each message with the one it answers, or its reply")
    p.add_argument("--wax")
    args = p.parse_args()
    args.out.mkdir(parents=True, exist_ok=True)
    if args.command == "store":
        return make_store(args)
    if args.command == "questions":
        return write_questions(args.out, *(b.practice() if args.practice else (b.persona(), b.questions())))
    asked = read(args.out / "questions.jsonl")
    if args.system == "wax-2":
        rows = list(wax_2(args, asked))
    else:
        messages = read(args.out / "messages.jsonl")
        if args.command == "take":
            rows = read(args.found)
            if args.exchanges:
                rows = [{**r, "found": exchanges(r["found"], messages)} for r in rows]
        else:
            find, rows = found_by(args.system, args.out), []
            for question in asked:
                begun = time.monotonic()
                found = find(question)
                if args.exchanges:
                    found = exchanges(found, messages)
                rows.append({"id": question["id"], "found": found, "ms": (time.monotonic() - begun) * 1000})
        rows = [{"id": r["id"], "items": lines(r["found"], messages), "ms": r.get("ms")} for r in rows]
    name = f"{args.system}-exchanges" if args.exchanges else args.system
    write(args.out / f"memory-{name}.jsonl", rows)
    took = [r["ms"] for r in rows if r.get("ms") is not None]
    print(f"{name}: {len(rows)} questions, {statistics.median(took):.1f} ms in the middle")


if __name__ == "__main__":
    main()
