#!/usr/bin/env python3
"""Runs the benchmarks: how much of what an answer needs is in a brief of so many tokens, and how fast.

    python3 bench/run.py                          all three, with the briefs only
    python3 bench/run.py locomo --sample 10       every tenth question
    python3 bench/run.py beam --tokens 8000 --answers claude-sonnet-5-6
                                                  also has Claude answer from the briefs and judge it
    python3 bench/run.py locomo --answers claude-sonnet-5-6 --judge-with "ollama run qwen3"
                                                  has another model judge the answers of Claude
    python3 bench/run.py beam --notes claude-sonnet-5-6
                                                  has Claude first write notes, as `wax notes` does

What is missing in the folder for the data is downloaded, or it says how to get it. Stores, answers and
results stay in the folder for the work, so that a run that was stopped goes on where it was. The first
run of LongMemEval takes hours, because the model has to read 250,000 messages."""

import argparse
import hashlib
import json
import os
import re
import shlex
import statistics
import subprocess
import sys
import threading
import time
import urllib.request
import zlib
from collections import defaultdict
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

sys.dont_write_bytecode = True
from benchmarks import ALL, Prompt, mean

HERE = Path(__file__).resolve().parent
CACHE = Path(os.environ.get("XDG_CACHE_HOME") or Path.home() / ".cache") / "wax-bench"


class Wax:
    """The wax command, which gets a request in JSON on each line and answers each with a line."""

    def __init__(self, program, store):
        command = [program, "--store", store, "call"]
        # An agent may run the benchmarks. What it saves here as the user goes only into stores made for them.
        env = {k: v for k, v in os.environ.items() if k not in ("CLAUDECODE", "CODEX_THREAD_ID", "CODEX_CI")}
        pipe = subprocess.PIPE
        self.process = subprocess.Popen(command, stdin=pipe, stdout=pipe, encoding="utf-8", env=env)

    def __call__(self, do, **more):
        self.process.stdin.write(json.dumps({"do": do, **more}) + "\n")
        self.process.stdin.flush()
        reply = json.loads(self.process.stdout.readline() or '{"error": "the wax command stopped"}')
        if "error" in reply:
            raise SystemExit(f"wax could not {do}: {reply['error']}")
        return reply["ok"]

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.process.stdin.close()
        self.process.wait()


def data(benchmark, folder):
    """Makes sure that the data of a benchmark is there."""
    path = folder / benchmark.file
    if path.exists():
        return benchmark(folder)
    if not benchmark.url.endswith(".json"):
        raise SystemExit(f"{path} is missing. Get it with:\n  git clone {benchmark.url} {path}")
    print(f"Downloading {benchmark.url}")
    folder.mkdir(parents=True, exist_ok=True)
    part = path.with_suffix(".part")
    try:
        urllib.request.urlretrieve(benchmark.url, part)
    except OSError as e:
        raise SystemExit(f"{e}. Download it yourself to {path}") from e
    part.rename(path)
    return benchmark(folder)


def fill(benchmark, questions, program, store):
    """Puts the conversations that the questions are about into the store, and waits until it has read
    them. Those that are there already are not saved again."""
    begun = time.monotonic()
    with Wax(program, store) as wax:
        new = 0
        for space in dict.fromkeys(q.space for q in questions):
            memories = list(benchmark.memories(space))
            for i in range(0, len(memories), 1000):
                new += wax("remember", memories=memories[i : i + 1000])["new"]
        while not wax("settle", patience=20_000)["settled"]:
            left, spent = wax("stats")["unread"], time.monotonic() - begun
            print(f"  reading, {left:,} to go after {spent / 60:.0f} minutes", flush=True)
        stats = wax("stats")
    if new:
        print(f"  read {new:,} messages in {(time.monotonic() - begun) / 60:.1f} minutes")
    return {"memories": stats["current"], "bytes": stats["log_bytes"] + stats["index_bytes"]}


def write_notes(program, store, model, workers, folder, sure):
    """Has Claude write notes about the conversations, as long as some are wanted."""
    folder.mkdir(parents=True, exist_ok=True)
    claude, lock = Claude(model, folder / "notes.jsonl"), threading.Lock()
    with Wax(program, store) as wax:

        def call(*args, **more):
            with lock:
                return wax(*args, **more)

        def save(ticket, answer):
            try:
                call("save_note", ticket=ticket, answer=answer)
            except SystemExit as e:
                # If the computer slept, somebody else may have been asked for the same one in the meantime.
                if "somebody has written it" not in str(e):
                    raise

        wanted = call("notes_wanted")["wanted"]
        if wanted and not sure and input(f"  {wanted:,} notes are wanted. Ask Claude? [y/N] ").strip().lower() != "y":
            raise SystemExit("stopped")

        def write(_):
            # One at a time for each, because what was asked for is not wanted again for a while.
            while note := call("next_note")["note"]:
                ticket, answer = note["ticket"], None
                # Only this differs when the same is asked again.
                text = note["prompt"].replace(f"=== {ticket[-12:]}", "=== 5d0c8a71f3be")
                prompt = Prompt(ticket, text, "You write notes about conversations.")
                try:
                    if claude.asked(prompt) not in claude.known:
                        claude.one(prompt)
                    answer = claude.known[claude.asked(prompt)]
                    save(ticket, answer)
                    answer = ticket = None
                finally:
                    # Without an answer that is a note, it goes back, and Wax gives it up after the second time.
                    if ticket:
                        save(ticket, None)

        with ThreadPoolExecutor(workers) as pool:
            list(pool.map(write, range(workers)))
        while not call("settle", patience=20_000)["settled"]:
            pass
        print(f"  wrote {wanted - call('notes_wanted')['wanted']:,} notes")


def briefs(questions, tokens, program, store):
    """A brief for each question. Asks from as many processes as there are cores, up to four."""
    local, all = threading.local(), []

    def begin():
        local.wax = Wax(program, store)
        all.append(local.wax)

    def one(q):
        return local.wax("brief", question=q.text, spaces=[q.space], tokens=tokens, ahead=0, now=q.now)

    with ThreadPoolExecutor(min(4, os.cpu_count() or 1), initializer=begin) as pool:
        found = list(pool.map(one, questions))
    for wax in all:
        wax.__exit__()
    return found


def speed(questions, tokens, program, store):
    """How many milliseconds a brief takes in the middle, and at the 95th of 100. One is asked for after
    the other, and those of the first few questions do not count, because they also open the store."""
    times = []
    with Wax(program, store) as wax:
        for q in questions[:10] + questions[:: len(questions) // 200 + 1]:
            begun = time.monotonic()
            wax("brief", question=q.text, spaces=[q.space], tokens=tokens, ahead=0, now=q.now)
            times.append((time.monotonic() - begun) * 1000)
    times = sorted(times[10:])
    return {"ms_p50": statistics.median(times), "ms_p95": times[int(len(times) * 0.95)]}


def evidence(questions, found):
    """How much of the evidence is in the briefs, over the questions for which it is known: how many of its
    messages, how often every one of them, and how much of their text."""

    def told(source):
        long = len(source["entry"]["text"].encode())
        return sum(end - start for start, end in source["parts"]) / long

    some, all, text = [], [], []
    for q, brief in zip(questions, found):
        if q.evidence:
            there = {s["entry"]["key"]: told(s) for s in brief["sources"]}
            share = mean([key in there for key in q.evidence])
            some.append(share)
            all.append(float(share == 1))
            text.append(mean([there.get(key, 0) for key in q.evidence]))
    return {
        "questions": len(some),
        "evidence": mean(some),
        "all_evidence": mean(all),
        "evidence_text": mean(text),
        "tokens": mean([b["tokens"] for b in found]),
    }


class Model:
    """Asks a language model through a command, and keeps every answer in a file."""

    def __init__(self, name, file):
        self.name, self.file, self.lock = name, file, threading.Lock()
        lines = file.read_text().splitlines() if file.exists() else []
        # By what was asked, because another version of Wax makes other briefs of the same question.
        self.known = {a["asked"]: a["answer"] for a in map(json.loads, lines)}

    @staticmethod
    def asked(prompt):
        return hashlib.sha256(f"{prompt.system}\0{prompt.text}".encode()).hexdigest()

    def ask(self, prompts, workers):
        """The answers to prompts by their ids. Asks only for those that it does not have."""
        new = [p for p in prompts if self.asked(p) not in self.known]
        with ThreadPoolExecutor(workers) as pool:
            for n, _ in enumerate(pool.map(self.one, new), 1):
                if n % 100 == 0 or n == len(new):
                    print(f"  {n:,} of {len(new):,} answers", flush=True)
        return {p.id: self.known[self.asked(p)] for p in prompts}

    def one(self, prompt):
        for attempt in range(7):
            if attempt:
                time.sleep(min(5 * 2**attempt, 300))
            try:
                answer = self.answer(prompt)
                break
            except (ValueError, KeyError, subprocess.SubprocessError) as e:
                trouble = e
        else:
            raise SystemExit(f"{self.name} did not answer: {trouble}")
        with self.lock, self.file.open("a") as file:
            asked = self.asked(prompt)
            file.write(json.dumps({"id": prompt.id, "asked": asked, "answer": answer}) + "\n")
            self.known[asked] = answer

    def run(self, command, text, folder=None):
        return subprocess.run(command, input=text, capture_output=True, encoding="utf-8", timeout=600, cwd=folder)

    def answer(self, prompt):
        """Any command that reads what is asked and prints the answer."""
        done = self.run(shlex.split(self.name), f"{prompt.system}\n\n{prompt.text}")
        if done.returncode:
            raise ValueError(f"it ended with {done.returncode}: {done.stderr.strip()[-500:]}")
        # Some print first what they think, and not all of them where that begins.
        if said := re.split(r"</think>|\.\.\.done thinking\.", done.stdout)[-1].strip():
            return said
        raise ValueError("it printed nothing")


class Claude(Model):
    """Asks a model of Claude through the claude command."""

    def answer(self, prompt):
        # Without settings, tools or a project, so that it knows nothing but the prompt.
        command = ["claude", "-p", "--model", self.name, "--system-prompt", prompt.system, "--tools", ""]
        command += ["--setting-sources", "", "--strict-mcp-config", "--disable-slash-commands"]
        command += ["--no-session-persistence", "--output-format", "json"]
        # Not in the folder of a project.
        reply = json.loads(self.run(command, prompt.text, self.file.parent).stdout)
        if reply["is_error"]:
            raise ValueError(reply.get("result"))
        # Another one would make the numbers mean something else.
        if not any(used.startswith(self.name) for used in reply.get("modelUsage", [self.name])):
            raise SystemExit(f"{', '.join(reply['modelUsage'])} answered instead of {self.name}")
        return reply["result"]


def answers(benchmark, questions, found, model, judge, workers, folder):
    """Has Claude answer from the briefs alone, and Claude or another judge say which answers are right."""
    folder.mkdir(parents=True, exist_ok=True)
    if judge:
        # Each judge has a file of its own.
        judge = Model(judge, folder / f"judged-{file_name(judge)}.jsonl")
        try:
            judge.answer(Prompt("", "Is water wet? Answer with yes or no."))
        except (OSError, ValueError, subprocess.SubprocessError) as e:
            raise SystemExit(f"{judge.name} does not work as a judge: {e}") from None
    asked = [benchmark.ask(q, b["text"]) for q, b in zip(questions, found)]
    given = Claude(model, folder / "answers.jsonl").ask(asked, workers)
    judged = []
    for q in questions:
        for p in benchmark.judge(q, given[q.id]):
            p.id = f"{q.id}#{p.id}"
            judged.append(p)
    judge = judge or Claude(model, folder / "judged.jsonl")
    said = judge.ask(judged, workers)
    of = defaultdict(dict)
    for id, answer in said.items():
        q, _, part = id.rpartition("#")
        of[q][part] = answer
    scores = defaultdict(list)
    for q in questions:
        scores[q.kind].append(benchmark.score(q, given[q.id], of[q.id]))
    kinds = {kind: mean(s) for kind, s in sorted(scores.items())}
    return {"score": benchmark.total(scores), "kinds": kinds, "answers_by": model, "judged_by": judge.name}


def file_name(command):
    return re.sub(r"\W+", "-", command)[:40] + f"-{zlib.crc32(command.encode()):08x}"


def number_of_calls(benchmark, questions):
    """About how often Claude is asked for one size of brief."""
    lines = 6  # An answer about the order of events has about as many, and each is judged for each event.
    judged = (len(list(benchmark.judge(q, "\n" * (lines - 1)))) for q in questions)
    return len(questions) + sum(judged)


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("benchmarks", nargs="*", metavar="benchmark", help=", ".join(ALL) + " [default: all]")
    p.add_argument("--tokens", type=int, nargs="+", default=[2000, 4000, 8000], help="sizes of the briefs")
    p.add_argument("--sample", type=int, default=1, metavar="N", help="only every Nth question")
    p.add_argument("--answers", metavar="MODEL", help="have this model of Claude answer and judge")
    p.add_argument("--judge-with", metavar="COMMAND", help="have this command judge the answers, not Claude")
    p.add_argument("--notes", metavar="MODEL", help="have this model of Claude write notes first")
    p.add_argument("--workers", type=int, default=8, help="how many to ask at the same time")
    p.add_argument("--yes", action="store_true", help="do not ask before using Claude")
    p.add_argument("--data", type=Path, default=CACHE / "data", help="[default: %(default)s]")
    p.add_argument("--work", type=Path, default=CACHE / "work", help="[default: %(default)s]")
    p.add_argument("--wax", type=Path, default=HERE.parent / "target/release/wax", help="the command to test")
    args = p.parse_args()
    if unknown := set(args.benchmarks) - set(ALL):
        p.error(f"there is no benchmark called {unknown.pop()}")
    if args.judge_with and not args.answers:
        p.error("--judge-with needs --answers, to have something to judge")
    if not args.wax.exists():
        p.error(f"{args.wax} is missing. Build it with: cargo build --release -p wax-cli")
    args.work.mkdir(parents=True, exist_ok=True)

    expected = json.loads((HERE / "expected.json").read_text())
    results, worse = {}, []
    for name in args.benchmarks or ALL:
        benchmark = data(ALL[name], args.data)
        questions = list(benchmark.questions())
        if args.sample > 1:
            # In an order that has nothing to do with what they are about.
            questions = sorted(questions, key=lambda q: zlib.crc32(q.id.encode()))[:: args.sample]
        print(f"{name}: {len(questions):,} questions", flush=True)
        if args.answers and not args.yes:
            calls = number_of_calls(benchmark, questions) * len(args.tokens)
            asked = len(questions) * len(args.tokens)
            whom = f"Claude about {calls:,}"
            if args.judge_with:
                whom = f"Claude {asked:,} times and the judge about {calls - asked:,}"
            if input(f"  This asks {whom} times. Go on? [y/N] ").strip().lower() != "y":
                raise SystemExit("stopped")
        # Those that were filled before the messages of BEAM had their real days are of no use any more.
        made = f"{name}-dated" if name == "beam" else name
        store = args.work / (f"{made}-notes-{args.notes}.wax" if args.notes else f"{made}.wax")
        size = fill(benchmark, questions, args.wax, store)
        if args.notes:
            folder = args.work / f"{name}-notes-{args.notes}"
            write_notes(args.wax, store, args.notes, args.workers, folder, args.yes)
        print(f"  {size['memories']:,} messages, {size['bytes'] / 1e6:,.0f} MB")
        print("  tokens  evidence found  all of it  its text  p50 ms  p95 ms" + "  answers" * bool(args.answers))
        for tokens in args.tokens:
            found = briefs(questions, tokens, args.wax, store)
            r = evidence(questions, found) | speed(questions, tokens, args.wax, store)
            line = f"  {tokens:6}  {r['evidence']:14.1%}  {r['all_evidence']:9.1%}  {r['evidence_text']:8.1%}"
            line += f"  {r['ms_p50']:6.0f}  {r['ms_p95']:6.0f}"
            if args.answers:
                folder = args.work / f"{name}-{tokens}-{args.answers}"
                r |= answers(benchmark, questions, found, args.answers, args.judge_with, args.workers, folder)
                line += f"  {r['score']:7.1%}"
            print(line, flush=True)
            results[f"{name} {tokens}"] = r
            before = expected.get(f"{name} {tokens}")
            # Notes take the place of messages, so with them only the answers count.
            if args.sample == 1 and not args.notes and before and r["evidence"] < before - 0.01:
                worse.append(f"{name} with {tokens} tokens finds {r['evidence']:.1%}, and it was {before:.1%}")
        results[name] = size
    # What another judge says does not take the place of this.
    of = f"-judged-{file_name(args.judge_with)}" if args.judge_with else ""
    (args.work / f"results{of}.json").write_text(json.dumps(results, indent=2) + "\n")
    if worse:
        raise SystemExit("Worse than before:\n  " + "\n  ".join(worse))


if __name__ == "__main__":
    main()
