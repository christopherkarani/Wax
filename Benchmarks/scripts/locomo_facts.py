#!/usr/bin/env python3
"""LoCoMo with facts a language model wrote from the conversations, under a token budget.

Compares, for the same questions, reader and judge as locomo.py:
  text         the best-ranked conversation turns that fit the budget
  facts        only the best-ranked facts that fit
  facts+text   facts up to a share of the budget, original turns in the rest

Both arms use the same context layout (one heading per session date), the same
ranking pipeline and the same budget, so only the content differs. Tokens are
characters / 4, as in the published reports; the reader's real input token counts
come out of llm_run.py.

Tune on `--split dev` (conversations 0-2). `--split heldout` is conversations 3-9.

Steps:
  windows  --data locomo10.json --out windows.jsonl [--turns 10 | --per-message] [--json-reply]
           one request per window of a session, for wax-fact-bench or llm_run.py
  ground   --windows windows.jsonl --raw facts.raw.jsonl --out facts.jsonl --dropped dropped.jsonl [--strict]
           keeps only facts whose quote is in a turn and whose names and numbers are in the source;
           --strict also drops those that may be about the wrong person
  merge    --facts facts.jsonl --out merge.jsonl
           one request per person: write related facts as one line per topic, for llm_run.py
  merged   --facts facts.jsonl --raw merge.responses.jsonl --out merged.jsonl
           those lines as facts with several source turns, without the ones that add names or numbers
  similar  --facts facts.jsonl --jobs similar.jobs.jsonl
           wax-bench retrieve input: every fact as a question to the facts of its conversation
  joined   --facts facts.jsonl --ranked similar.ranked.jsonl --out joined.jsonl
           merges similar facts about one person into lines without a model: their words, side by side
  jobs     --data locomo10.json --facts facts.jsonl --jobs facts.jobs.jsonl
           wax-bench retrieve input: the facts of each conversation as documents
  reader   --data ... --gold gold.jsonl --arm text|facts|facts+text --budget 1000
           --ranked turns.ranked.jsonl [--facts facts.jsonl --fact-ranked facts.ranked.jsonl]
           [--fact-share 0.5] [--fuse] [--dedupe] [--split all|dev|heldout] --out reader.requests.jsonl
           --fuse ranks turns by their facts too; --dedupe drops facts whose own turn is shown
  coverage same inputs as reader; how often each packing holds all evidence, without a model
  compare  --gold gold.jsonl --base A.judge.responses.jsonl --test B.judge.responses.jsonl
           paired difference with a 95% bootstrap interval, per split
  verify   --windows windows.jsonl --facts facts.jsonl --out verify.jsonl
           one request per fact: does the chat support it? For wax-fact-bench --reply plain or llm_run.py
  agree    --facts facts.jsonl --labels strong.responses.jsonl --checks weak.jsonl
           how well one model's checks match another's labels
  sample   --windows windows.jsonl --facts facts.jsonl --count 200 --seed 1 --out sample.jsonl
           random facts with their source turns, for the support check
"""
import argparse
import json
import random
import re
from collections import OrderedDict, defaultdict

from importlib.machinery import SourceFileLoader
from pathlib import Path

locomo = SourceFileLoader("locomo", str(Path(__file__).with_name("locomo.py"))).load_module()

CONTEXT_TURNS = 4
DEV_CONVERSATIONS = {0, 1, 2}

SYSTEM = (
    "You turn a chat into short facts for a memory. Write down only what a speaker says about their own "
    "life, plans, past, people, things, opinions and feelings.\n"
    "Rules:\n"
    "- quote: copy the exact words from ONE message that state the fact. Do not change them.\n"
    "- fact: one short sentence that makes sense on its own. Start with the person's name. Replace "
    "\"I\", \"it\", \"they\" and \"that\" with what they stand for.\n"
    "- Keep every specific detail: names, places, numbers, titles, reasons.\n"
    "- Keep words such as \"yesterday\" or \"last week\" exactly as said. Do not work out dates.\n"
    "- If a message only asks, greets, thanks or praises, write nothing for it.\n"
    "- Never guess. If the chat does not say it, leave it out.\n"
    "- One fact per detail. Do not repeat a fact."
)
# One message at a time: small models skip facts in a long window and mix up who said what.
MESSAGE_SYSTEM = (
    "You write down the facts in one chat message, for a memory. You get the message, who wrote it, and the "
    "messages before it to understand it.\n"
    "Rules:\n"
    "- Write every fact the message states about people's lives, plans, past, things, opinions and feelings. "
    "Several short facts are better than one long one.\n"
    "- fact: one short sentence that makes sense on its own. Use people's names. Say what \"it\" or \"that\" is.\n"
    "- quote: copy the exact words from the message that state the fact. Do not change them.\n"
    "- Keep every specific detail: names, places, numbers, titles, reasons.\n"
    "- Keep words such as \"yesterday\" or \"last week\" exactly as said. Do not work out dates.\n"
    "- A suggestion, question, wish or piece of advice is not something that happened. Leave it out.\n"
    "- Greetings, thanks and praise are not facts. Many messages have no facts: then write nothing.\n"
    "- Never guess."
)
JSON_FORMAT = (
    "\n\nReply with only a JSON array, such as "
    '[{"message": 3, "quote": "exact words", "fact": "Name did something."}]. Reply [] if there is nothing.'
)

# Capitalized words that are not names when they open a sentence or a phrase.
COMMON = set(
    "a an and as at but by for from he her his i in is it its my no not of on or our she so that the their they "
    "this to was we when with you monday tuesday wednesday thursday friday saturday sunday".split()
)


def sessions(sample: dict):
    grouped = OrderedDict()
    for turn in locomo.conversation_turns(sample):
        grouped.setdefault(int(turn["id"][1:].split(":")[0]), []).append(turn)
    return grouped.items()


def message_prompt(before: list, turn: dict, other: str) -> str:
    lines = ["Messages before it:"] + [f"{t['speaker']}: {t['text']}" for t in before] + [""] if before else []
    name = turn["speaker"]
    return "\n".join(lines + [
        f"The message, number 1, from {name} to {other}:",
        turn["text"],
        "",
        f"In it, \"I\", \"me\" and \"my\" mean {name}. \"You\" and \"your\" mean {other}.",
        "Write the facts in this message.",
    ])


def windows(args: argparse.Namespace) -> None:
    with open(args.data) as handle:
        samples = json.load(handle)
    with open(args.out, "w") as out:
        for conv, sample in enumerate(samples):
            speakers = [sample["conversation"][key] for key in ("speaker_a", "speaker_b")]
            for session, turns in sessions(sample):
                if args.per_message:
                    for index, turn in enumerate(turns):
                        other = speakers[1] if turn["speaker"] == speakers[0] else speakers[0]
                        before = turns[max(0, index - CONTEXT_TURNS):index]
                        out.write(json.dumps({
                            "id": f"conv{conv}_s{session}_m{index}", "conv": conv, "date": turn["date"],
                            "system": MESSAGE_SYSTEM + (JSON_FORMAT if args.json_reply else ""),
                            "prompt": message_prompt(before, turn, other), "before": before, "turns": [turn],
                        }) + "\n")
                    continue
                for start in range(0, len(turns), args.turns):
                    before = turns[max(0, start - CONTEXT_TURNS):start]
                    current = turns[start:start + args.turns]
                    lines = []
                    if before:
                        lines.append("Earlier messages, only to understand the new ones:")
                        lines += [f"{t['speaker']}: {t['text']}" for t in before]
                        lines.append("")
                    lines.append("New messages:")
                    lines += [f"[{i}] {t['speaker']}: {t['text']}" for i, t in enumerate(current, 1)]
                    out.write(json.dumps({
                        "id": f"conv{conv}_s{session}_w{start // args.turns}",
                        "conv": conv,
                        "date": turns[0]["date"],
                        "system": SYSTEM + (JSON_FORMAT if args.json_reply else ""),
                        "prompt": "\n".join(lines) + "\n\nWrite the facts in the new messages.",
                        "before": before,
                        "turns": current,
                    }) + "\n")


def normalized(text: str) -> str:
    text = text.lower().replace("’", "'").replace("‘", "'").replace("“", '"').replace("”", '"')
    return re.sub(r"\s+", " ", text).strip(" \"'.,!?")


def specifics(text: str) -> set:
    """Names and numbers: what a made-up fact most often gets wrong."""
    found = set(re.findall(r"\d[\d,.:]*\d|\d", text))
    for word in re.findall(r"[A-Z][\w'’-]*", text):
        word = re.sub(r"['’]s?$", "", word).lower()
        if word not in COMMON:
            found.add(word)
    return found


def ground_fact(fact: dict, window: dict):
    """The turn a fact comes from, or the reason to drop it."""
    quote = normalized(str(fact.get("quote", "")))
    statement = str(fact.get("fact", "")).strip()
    if len(quote) < 4 or len(statement) < 8:
        return None, "empty"
    turns = window["turns"]
    message = fact.get("message")
    order = list(range(len(turns)))
    if isinstance(message, int) and 1 <= message <= len(turns):
        order.insert(0, message - 1)
    turn = next((turns[i] for i in order if quote in normalized(turns[i]["text"])), None)
    if turn is None:
        return None, "quote not found"
    seen = " ".join(f"{t['speaker']} {t['text']}" for t in window["before"] + turns).lower()
    missing = [s for s in specifics(statement) if s not in seen]
    if missing:
        return None, "not in source: " + ", ".join(sorted(missing))
    speakers = {t["speaker"].lower() for t in window["before"] + turns}
    if not any(name in statement.lower() for name in speakers):
        return None, "no person"
    return turn, None


PRONOUN_ENDINGS = r"(?:'(?:m|re|ve|ll|d|s))?"
FIRST_PERSON = re.compile(rf"\b(?:i{PRONOUN_ENDINGS}|me|my|mine|myself)\b")
SECOND_PERSON = re.compile(rf"\b(?:you{PRONOUN_ENDINGS}|your|yours|yourself|yourselves|u|ur)\b")
FIRST_PLURAL = re.compile(rf"\b(?:we{PRONOUN_ENDINGS}|us|our|ours|ourselves)\b")
FILLER = set(
    "about after also always been before being could does doing from going gonna have having into just like more much "
    "really says said some that their them then there these they this those very want what when where which while will "
    "with would your you're it's i'm i've".split()
)


def content_stems(text: str) -> set:
    return {word[:4] for word in re.findall(r"[a-z0-9']{4,}", normalized(text)) if word not in FILLER}


def normalized_after(quote: str, text: str) -> str:
    """What follows the quote in the turn, to see whether it was a question."""
    folded = re.sub(r"\s+", " ", text.lower().replace("’", "'").replace("‘", "'").replace("“", '"').replace("”", '"'))
    return folded[folded.find(quote) + len(quote):].lstrip(" \"'") if quote in folded else ""


def better_quote(statement: str, quote: str, text: str) -> str:
    """The sentence of the turn that says the fact, when the model copied one that does not."""
    stems = content_stems(statement)
    if content_stems(quote) & stems:
        return quote
    sentences = [part.strip() for part in re.split(r"(?<=[.!?])\s+", text) if part.strip()]
    best = max(sentences, key=lambda sentence: len(content_stems(sentence) & stems), default=quote)
    return best if len(content_stems(best) & stems) >= 2 else quote


def misattributed(statement: str, quote: str, turn: dict, window: dict):
    """Why a fact with a real quote may still be about the wrong person or say something else.

    Models mostly go wrong on "you" and "we", so a quote that leans on those alone is not used.
    """
    text, quote = normalized(statement), normalized(quote)
    author = turn["speaker"].lower()
    others = {t["speaker"].lower() for t in window["before"] + window["turns"]} - {author}
    named = sorted((text.find(name), name) for name in others | {author} if name in text)
    speaks_of_self = FIRST_PERSON.search(quote)
    if SECOND_PERSON.search(quote) and not speaks_of_self or re.match(r"(?:your|you)\b", quote):
        return "about you"
    if not speaks_of_self and normalized_after(quote, turn["text"]).startswith("?"):
        return "only asked"
    if re.search(r"\bourselves\b", quote) and not speaks_of_self:
        return "about people in general"
    if FIRST_PLURAL.search(quote) and any(name in text for name in others):
        return "we may not mean the two of them"
    if speaks_of_self and named and named[0][1] != author:
        return "wrong person"
    if not content_stems(quote) & content_stems(statement):
        return "quote says something else"
    return None


def parse_facts(entry: dict) -> list:
    if entry.get("facts") is not None:
        return entry["facts"]
    response = entry.get("response", "")
    lines = re.findall(r"^\W*(\d+)\W*\|(.+)\|(.+?)\|?\s*$", response, re.M)
    if lines:
        return [{"message": int(m), "quote": q.strip(), "fact": f.strip()} for m, q, f in lines]
    match = re.search(r"\[.*\]", response, re.S)
    try:
        facts = json.loads(match.group(0)) if match else []
    except json.JSONDecodeError:
        return []
    return [fact for fact in facts if isinstance(fact, dict)]


def ground(args: argparse.Namespace) -> None:
    by_id = {w["id"]: w for w in locomo.load_jsonl(args.windows)}
    kept, dropped, seen, failed, unreadable = 0, defaultdict(int), set(), 0, 0
    with open(args.out, "w") as out, open(args.dropped, "w") as dropped_out:
        for entry in locomo.load_jsonl(args.raw):
            if entry.get("error"):
                failed += 1
                continue
            window = by_id[entry["id"]]
            written = parse_facts(entry)
            if not written and entry.get("facts") is None and entry["response"].strip() not in ("NONE", "[]"):
                unreadable += 1
            for index, fact in enumerate(written):
                turn, reason = ground_fact(fact, window)
                if turn is not None and args.strict:
                    fact["quote"] = better_quote(fact["fact"], fact["quote"], turn["text"])
                    reason = misattributed(fact["fact"], fact["quote"], turn, window)
                key = (window["conv"], normalized(str(fact.get("fact", ""))))
                if turn is not None and key in seen:
                    reason = "repeat"
                if reason:
                    dropped[reason.split(":")[0]] += 1
                    dropped_out.write(json.dumps({"window": entry["id"], "reason": reason, **fact}) + "\n")
                    continue
                seen.add(key)
                kept += 1
                out.write(json.dumps({
                    "id": f"{entry['id']}_f{index}", "conv": window["conv"], "window": entry["id"],
                    "turn": turn["id"], "date": turn["date"], "quote": fact["quote"], "fact": fact["fact"].strip(),
                }) + "\n")
    print(json.dumps({"kept": kept, "dropped": dropped, "failed_windows": failed, "unreadable_replies": unreadable}, indent=2))


MERGE_SYSTEM = (
    "You tidy a memory of facts about one person. You get numbered facts with the date each was said. "
    "Write related facts together, one line per topic, so that a question about the topic needs only that line.\n"
    "Rules:\n"
    "- One line per topic, such as a hobby, a trip, a relative, a job or a pet. Lists belong in one line: all "
    "books read, all places visited, all instruments played.\n"
    "- Form: fact numbers | line. For example: 3, 17, 40 | Ana's sports: swims (since May 2021), ran a 10K in "
    "Lyon (12 June 2022), broke her wrist climbing (3 July 2022).\n"
    "- Start the line with the person's name and the topic. Leave out filler words, never details: keep every "
    "name, number, place, title and reason.\n"
    "- Give a date in brackets where it matters. If a fact says \"yesterday\" or \"last week\", keep those words "
    "and add the date it was said: (last week, said 9 June 2022).\n"
    "- At most 8 facts and 300 characters in a line. Split a bigger topic.\n"
    "- Leave out facts that only thank, praise or greet. Use each other fact at least once.\n"
    "- List a number only if the line has what that fact says. Every line stands alone: never point to another line.\n"
    "- Never add anything that is not in the facts, and never join two events into one.\n"
    "Reply with only the lines."
)


def merge_groups(path: str) -> dict:
    """The facts of each person in a conversation, in order; the first name in a fact says whose it is."""
    facts = locomo.load_jsonl(path)
    names = defaultdict(lambda: defaultdict(int))
    for fact in facts:
        names[fact["conv"]][re.sub(r"['’]s?$", "", fact["fact"].split()[0].strip(",.")).lower()] += 1
    groups = defaultdict(list)
    for fact in facts:
        speakers = sorted(names[fact["conv"]], key=lambda n: (-names[fact["conv"]][n], n))[:2]
        text = fact["fact"].lower()
        found = sorted((text.find(name), name) for name in speakers if name in text)
        groups[(fact["conv"], found[0][1] if found else speakers[0])].append(fact)
    return groups


def merge(args: argparse.Namespace) -> None:
    with open(args.out, "w") as out:
        for (conv, name), facts in merge_groups(args.facts).items():
            lines = [f"{i}. [{day(f['date'])}] {f['fact']}" for i, f in enumerate(facts, 1)]
            out.write(json.dumps({
                "id": f"conv{conv}_{name}", "system": MERGE_SYSTEM,
                "prompt": f"Facts about {name.capitalize()}:\n" + "\n".join(lines),
            }) + "\n")


def merged(args: argparse.Namespace) -> None:
    groups = {f"conv{conv}_{name}": facts for (conv, name), facts in merge_groups(args.facts).items()}
    kept, dropped, used, failed = 0, defaultdict(int), set(), 0
    with open(args.out, "w") as out:
        for entry in locomo.load_jsonl(args.raw):
            if entry.get("error"):
                failed += 1
                continue
            facts = groups[entry["id"]]
            for index, line in enumerate(entry["response"].splitlines()):
                numbers, bar, text = line.partition("|")
                if not bar:
                    continue
                # Some replies number their lines: "5. 113, 120 | ...".
                numbers = [int(n) for n in re.findall(r"\d+", re.sub(r"^\W*\d+[.)]\s+(?=\d)", "", numbers))]
                if not numbers or any(not 1 <= n <= len(facts) for n in numbers):
                    dropped["no such fact"] += 1
                    continue
                sources = [facts[n - 1] for n in dict.fromkeys(numbers)]
                # "8 July, 2023" is also "8 Jul 2023".
                known = " ".join(f"{f['fact']} {f['date']} {f['date'].split()[-2][:3]}" for f in sources)
                if specifics(text) - specifics(known) - set(re.findall(r"\w+", known.lower())) - {
                    word.lower() for word in re.findall(r"(?:^|[:;(] ?)([A-Z]\w*)", text.strip())
                }:
                    dropped["adds a name or number"] += 1
                    continue
                kept += 1
                used.update(f["id"] for f in sources)
                out.write(json.dumps({
                    "id": f"{entry['id']}_t{index}", "conv": sources[0]["conv"], "turn": sources[-1]["turn"],
                    "turns": [f["turn"] for f in sources], "date": sources[-1]["date"], "fact": text.strip(),
                    "sources": [f["id"] for f in sources],
                }) + "\n")
    total = sum(map(len, groups.values()))
    print(json.dumps({"lines": kept, "dropped": dropped, "failed": failed, "facts_used": len(used), "facts": total}))


def similar(args: argparse.Namespace) -> None:
    facts = defaultdict(list)
    for fact in locomo.load_jsonl(args.facts):
        facts[fact["conv"]].append(fact)
    with open(args.jobs, "w") as out:
        for group in facts.values():
            out.write(json.dumps({
                "queries": [{"qid": f["id"], "query": f["fact"]} for f in group],
                "docs": [
                    {"id": f["id"], "text": f["fact"], "observed_at": locomo.observed_date(f["date"])} for f in group
                ],
            }) + "\n")


def join(facts: list, name: str) -> str:
    """The facts as one line: the name once, and the day once for facts said on the same day."""
    parts, shown = [], None
    for fact in reversed(facts):
        text = re.sub(rf"^{name}(?=\s)", "", fact["fact"].strip().rstrip("."), flags=re.I).strip()
        parts.insert(0, text if day(fact["date"]) == shown else f"{text} ({day(fact['date'])})")
        shown = day(fact["date"])
    return f"{name.capitalize()}: " + "; ".join(parts)


def joined(args: argparse.Namespace) -> None:
    owner, order, by_id = {}, {}, {}
    for (_, name), facts in merge_groups(args.facts).items():
        owner.update({f["id"]: name for f in facts})
        by_id.update({f["id"]: f for f in facts})
    for index, fact in enumerate(locomo.load_jsonl(args.facts)):
        order[fact["id"]] = index
    ranks = {}
    for entry in locomo.load_jsonl(args.ranked):
        near = [d for d in dict.fromkeys(entry["ranked"]) if d != entry["qid"]][:args.neighbors]
        ranks.update({(entry["qid"], other): rank for rank, other in enumerate(near)})
    # Closest pairs first; only facts that are near each other both ways, so that one general
    # fact does not pull everything into its line.
    pairs = sorted(
        (rank + ranks[(b, a)], order[a], order[b], a, b)
        for (a, b), rank in ranks.items() if (b, a) in ranks and order[a] < order[b] and owner[a] == owner[b]
    )
    line = {i: [i] for i in by_id}
    for *_, a, b in pairs:
        if line[a] is line[b]:
            continue
        both = sorted(line[a] + line[b], key=order.get)
        if len(both) <= args.size and len(join([by_id[i] for i in both], owner[a])) <= args.characters:
            for i in both:
                line[i] = both
    sizes = []
    with open(args.out, "w") as out:
        for ids in sorted({id(ids): ids for ids in line.values()}.values(), key=lambda ids: order[ids[0]]):
            facts = [by_id[i] for i in ids]
            sizes.append(len(facts))
            merged_line = {"turns": [f["turn"] for f in facts], "sources": ids, "fact": join(facts, owner[ids[0]])}
            last = facts[-1]
            out.write(json.dumps(
                last if len(facts) == 1
                else {"id": f"{ids[0]}_j", "conv": last["conv"], "turn": last["turn"], "date": last["date"], **merged_line}
            ) + "\n")
    print(json.dumps({"facts": len(by_id), "lines": len(sizes), "alone": sizes.count(1), "mean": round(len(by_id) / len(sizes), 2)}))


def jobs(args: argparse.Namespace) -> None:
    with open(args.data) as handle:
        samples = json.load(handle)
    facts = defaultdict(list)
    for fact in locomo.load_jsonl(args.facts):
        facts[fact["conv"]].append(fact)
    with open(args.jobs, "w") as out:
        for conv, sample in enumerate(samples):
            queries = [
                {"qid": f"conv{conv}_q{i}", "query": qa["question"]}
                for i, qa in enumerate(sample["qa"]) if qa["category"] != 5
            ]
            docs = [
                {"id": f["id"], "text": f["fact"], "observed_at": locomo.observed_date(f["date"])} for f in facts[conv]
            ]
            if docs:
                out.write(json.dumps({"queries": queries, "docs": docs}) + "\n")


def day(date: str) -> str:
    return date.split(" on ")[-1]


# "headings": one heading per session date. "lines": the date and time on every line, as in
# locomo.py; costs about 9 tokens a line. Set once from --layout, for every arm of a run.
LAYOUT = "headings"


def dated(item: dict) -> str:
    """One line of the "lines" layout. A merged line has the dates of its facts in its text."""
    return f"{item['text']}\n" if len(item.get("turns", [])) > 1 else f"{item['date']} | {item['text']}\n"


def layout(items: list) -> str:
    """Items in conversation order, with their session dates."""
    if LAYOUT == "lines":
        return "".join(dated(i) for i in sorted(items, key=lambda i: i["order"]))
    lines, current = [], None
    for item in sorted(items, key=lambda i: i["order"]):
        if item["date"] != current:
            current = item["date"]
            lines.append(f"[{day(current)}]")
        lines.append(item["text"])
    return "\n".join(lines) + "\n" if lines else ""


def pack(ranked: list, characters: int) -> list:
    """Best-ranked items first; an item that does not fit is skipped and smaller ones still get a try."""
    chosen, dates, used = [], set(), 0
    for item in ranked:
        if LAYOUT == "lines":
            cost = len(dated(item))
        else:
            cost = len(item["text"]) + 1 + (0 if item["date"] in dates else len(day(item["date"])) + 3)
        if used + cost <= characters:
            chosen.append(item)
            dates.add(item["date"])
            used += cost
    return chosen


def ranked_items(path: str, documents: dict) -> dict:
    """Per question, the ranked documents with their text as Wax stored it."""
    result = {}
    for entry in locomo.load_jsonl(path):
        texts = {}
        for hit in entry.get("hits", []):
            texts.setdefault(hit["id"], hit.get("text"))
        items, seen = [], set()
        for doc in entry["ranked"]:
            if doc in seen:
                continue
            seen.add(doc)
            source = documents[(int(entry["qid"].split("_")[0][4:]), doc)]
            # Wax resolves "yesterday" by one date, and a merged line has facts from several.
            text = source["text"] if len(source.get("turns", [])) > 1 else locomo.stored_text(source["text"], texts.get(doc))
            items.append({**source, "text": " ".join(text.split())})
        result[entry["qid"]] = items
    return result


FACTS_HEADING = "Facts from the conversation:\n"
TEXT_HEADING = "\nOriginal messages:\n"


def in_split(conv: int, split: str) -> bool:
    return split == "all" or (conv in DEV_CONVERSATIONS) == (split == "dev")


def fuse(text_ranked: list, fact_ranked: list, turns: dict, k: float) -> list:
    """Turns ordered by reciprocal rank fusion of their own rank and that of their best fact:
    a fact names what "it" and "they" were, so it finds turns that the question's words miss."""
    scores, items = defaultdict(float), {}
    for rank, item in enumerate(text_ranked, 1):
        scores[item["turn"]] += 1 / (k + rank)
        items[item["turn"]] = item
    seen = set()
    for fact in fact_ranked:
        for turn in fact["turns"]:
            if turn not in seen:
                seen.add(turn)
                scores[turn] += 1 / (k + len(seen))
                items.setdefault(turn, turns[turn])
    return [items[turn] for turn in sorted(scores, key=lambda t: -scores[t])]


def facts_and_text(args, budget: int, text_ranked: list, fact_ranked: list, turns: dict):
    """The facts and turns shown for one question, and the context they make."""
    room = budget - len(FACTS_HEADING) - len(TEXT_HEADING)
    if args.fuse:
        # Weakly related facts would lift their turns over good ones that have no fact.
        text_ranked = fuse(text_ranked, fact_ranked[:args.fuse_facts], turns, args.fuse_k)
    share = int(room * args.fact_share)
    if args.dedupe:
        # Text first: a fact whose own turn is shown says nothing new, so others get its place.
        shown = pack(text_ranked, room - share)
        covered = {item["turn"] for item in shown}
        facts = pack([f for f in fact_ranked if not covered.issuperset(f["turns"])], share)
    else:
        facts = pack(fact_ranked, share)
    facts_text = layout(facts)
    shown = pack(text_ranked, room - len(facts_text))
    return facts, shown, FACTS_HEADING + facts_text + TEXT_HEADING + layout(shown)


def load_hits(args: argparse.Namespace):
    with open(args.data) as handle:
        samples = json.load(handle)
    turns, turn_order = {}, {}
    for conv, sample in enumerate(samples):
        for order, turn in enumerate(locomo.conversation_turns(sample)):
            turn_order[(conv, turn["id"])] = order
            turns[(conv, turn["id"])] = {
                "order": order, "turn": turn["id"], "date": turn["date"], "text": f"{turn['speaker']}: {turn['text']}"
            }
    turn_hits = ranked_items(args.ranked, turns)
    fact_hits = {}
    if args.facts:
        facts = {
            (f["conv"], f["id"]): {
                "order": turn_order[(f["conv"], f["turn"])], "turn": f["turn"], "date": f["date"], "text": f["fact"],
                "turns": f.get("turns", [f["turn"]]),
            }
            for f in locomo.load_jsonl(args.facts)
        }
        fact_hits = ranked_items(args.fact_ranked, facts)
    by_conversation = defaultdict(dict)
    for (conv, turn), item in turns.items():
        by_conversation[conv][turn] = item
    return turn_hits, fact_hits, by_conversation


def coverage(args: argparse.Namespace) -> None:
    """How often every evidence turn is in the context, for packings, without asking a model."""
    turn_hits, fact_hits, turns = load_hits(args)
    gold = [g for g in locomo.load_jsonl(args.gold) if in_split(g["conv"], args.split) and g["evidence"]]
    budget = args.budget * 4

    def report(name, contexts):
        whole = any_form = 0
        for entry in gold:
            facts, shown = contexts(entry)
            by_text = {item["turn"] for item in shown}
            by_any = by_text | {turn for item in facts for turn in item["turns"]}
            whole += all(turn in by_text for turn in entry["evidence"])
            any_form += all(turn in by_any for turn in entry["evidence"])
        print(f"{name:<34} as text {100 * whole / len(gold):5.1f}%   as text or fact {100 * any_form / len(gold):5.1f}%")

    report("text", lambda e: ([], pack(turn_hits[e["qid"]], budget)))
    fusions = [(False, 0, 0)] + [(True, k, n) for k in (5, 10, 20) for n in (10, 20, 40)]
    for args.fuse, args.fuse_k, args.fuse_facts in fusions:
        for args.dedupe in (False, True):
            for args.fact_share in (0.0, 0.2, 0.3, 0.4, 0.5, 0.6, 0.7):
                if args.fact_share == 0 and (args.dedupe or not args.fuse):
                    continue
                name = f"share {args.fact_share}"
                name += f" fuse k{args.fuse_k} top {args.fuse_facts}" if args.fuse else ""
                name += " dedupe" if args.dedupe else ""
                report(name, lambda e: facts_and_text(
                    args, budget, turn_hits[e["qid"]], fact_hits.get(e["qid"], []), turns[e["conv"]]
                )[:2])


def reader(args: argparse.Namespace) -> None:
    turn_hits, fact_hits, turns = load_hits(args)
    budget = args.budget * 4
    sizes = []
    with open(args.out, "w") as out:
        for entry in locomo.load_jsonl(args.gold):
            if not in_split(entry["conv"], args.split):
                continue
            text_ranked, fact_ranked = turn_hits[entry["qid"]], fact_hits.get(entry["qid"], [])
            if args.arm == "text":
                context = layout(pack(text_ranked, budget))
            elif args.arm == "facts":
                context = layout(pack(fact_ranked, budget))
            else:
                context = facts_and_text(args, budget, text_ranked, fact_ranked, turns[entry["conv"]])[2]
            if len(context) > budget:
                raise SystemExit(f"{entry['qid']}: context is {len(context)} characters, over {budget}")
            sizes.append(len(context) / 4)
            prompt = locomo.READER_PROMPT.format(question=entry["question"], context=context)
            out.write(json.dumps({"id": entry["qid"], "system": locomo.READER_SYSTEM, "prompt": prompt}) + "\n")
    sizes.sort()
    print(f"{len(sizes)} questions, context tokens median {sizes[len(sizes) // 2]:.0f}, max {sizes[-1]:.0f}")


def compare(args: argparse.Namespace) -> None:
    gold = {g["qid"]: g for g in locomo.load_jsonl(args.gold)}

    def labels(paths):
        """Mean label per question over one or more runs."""
        runs = defaultdict(list)
        for path in paths:
            for entry in locomo.load_jsonl(path):
                if not entry.get("error"):
                    runs[entry["id"]].append(locomo.judge_label(entry["response"]))
        return {qid: sum(values) / len(values) for qid, values in runs.items()}

    base, test = labels(args.base), labels(args.test)
    rng = random.Random(1)
    for split in ("all", "dev", "heldout"):
        ids = [q for q in gold if q in base and q in test and in_split(gold[q]["conv"], split)]
        if not ids:
            continue
        differences = [test[q] - base[q] for q in ids]
        means = sorted(sum(rng.choices(differences, k=len(ids))) / len(ids) for _ in range(2000))
        print(json.dumps({
            "split": split, "questions": len(ids),
            "base": round(100 * sum(base[q] for q in ids) / len(ids), 2),
            "test": round(100 * sum(test[q] for q in ids) / len(ids), 2),
            "difference": round(100 * sum(differences) / len(ids), 2),
            "ci95": [round(100 * means[50], 2), round(100 * means[1949], 2)],
            "by_category": {
                locomo.CATEGORY_NAMES[c]: round(100 * sum(d) / len(d), 1)
                for c in sorted(locomo.CATEGORY_NAMES)
                if (d := [test[q] - base[q] for q in ids if gold[q]["category"] == c])
            },
        }))


VERIFY_SYSTEM = (
    "You check a memory for mistakes. You get part of a chat and one statement that was written from it.\n"
    "The statement is WRONG if any of these is true:\n"
    "- It is about the wrong person. In a message, \"I\", \"me\" and \"my\" mean the person who wrote it, and "
    "\"you\" and \"your\" mean the other person.\n"
    "- It says something happened or is planned that was only suggested, asked, advised or wished.\n"
    "- It joins details that do not belong together, or adds or changes a detail.\n"
    "- It leaves out what \"it\" or \"that\" was, so nobody could tell what it means.\n"
    "Otherwise it is RIGHT.\n"
    "Answer in two lines. Line 1: who said it, about whom, and what exactly they said. Line 2: RIGHT or WRONG."
)


def verify(args: argparse.Namespace) -> None:
    by_id = {w["id"]: w for w in locomo.load_jsonl(args.windows)}
    with open(args.out, "w") as out:
        for fact in locomo.load_jsonl(args.facts):
            window = by_id[fact["window"]]
            turns = window["before"] + window["turns"]
            end = next(i for i, t in enumerate(turns) if t["id"] == fact["turn"]) + 1
            chat = "\n".join(f"{t['speaker']}: {t['text']}" for t in turns[max(0, end - 5):end])
            prompt = f"Chat:\n{chat}\n\nStatement, written from the last message:\n{fact['fact']}"
            out.write(json.dumps({"id": fact["id"], "system": VERIFY_SYSTEM, "prompt": prompt}) + "\n")


def verdicts(path: str) -> dict:
    """True for RIGHT, False for WRONG or no clear answer."""
    result = {}
    for entry in locomo.load_jsonl(path):
        if not entry.get("error"):
            words = re.findall(r"\b(RIGHT|WRONG)\b", entry.get("response") or "")
            result[entry["id"]] = bool(words) and words[-1] == "RIGHT"
    return result


def agree(args: argparse.Namespace) -> None:
    labels, checks = verdicts(args.labels), verdicts(args.checks)
    facts = {f["id"]: f["fact"] for f in locomo.load_jsonl(args.facts)}
    both = [i for i in facts if i in labels and i in checks]
    kept = [i for i in both if checks[i]]
    right = [i for i in both if labels[i]]
    print(json.dumps({
        "facts": len(both),
        "wrong_before": round(100 * (1 - len(right) / len(both)), 1),
        "kept": len(kept),
        "wrong_after": round(100 * sum(not labels[i] for i in kept) / max(1, len(kept)), 1),
        "right_facts_lost": round(100 * sum(not checks[i] for i in right) / max(1, len(right)), 1),
        "still_wrong": [facts[i] for i in kept if not labels[i]][:25],
    }, indent=2))


def sample(args: argparse.Namespace) -> None:
    by_id = {w["id"]: w for w in locomo.load_jsonl(args.windows)}
    facts = locomo.load_jsonl(args.facts)
    random.Random(args.seed).shuffle(facts)
    with open(args.out, "w") as out:
        for fact in facts[:args.count]:
            window = by_id[fact["window"]]
            source = [f"{t['speaker']}: {t['text']}" for t in window["before"] + window["turns"]]
            out.write(json.dumps({**fact, "source": source}) + "\n")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)

    def command(name, function, **options):
        p = sub.add_parser(name)
        p.set_defaults(function=function)
        for option, settings in options.items():
            p.add_argument("--" + option.replace("_", "-"), **settings)

    need = {"required": True}
    command("windows", windows, data=need, out=need, json_reply={"action": "store_true"}, turns={"type": int, "default": 10}, per_message={"action": "store_true"})
    command("ground", ground, windows=need, raw=need, out=need, dropped=need, strict={"action": "store_true"})
    command("merge", merge, facts=need, out=need)
    command("merged", merged, facts=need, raw=need, out=need)
    command("similar", similar, facts=need, jobs=need)
    command(
        "joined", joined, facts=need, ranked=need, out=need, neighbors={"type": int, "default": 8},
        size={"type": int, "default": 8}, characters={"type": int, "default": 300},
    )
    command("jobs", jobs, data=need, facts=need, jobs=need)
    command(
        "reader", reader, data=need, gold=need, ranked=need, out=need, facts={}, fact_ranked={},
        arm={"choices": ["text", "facts", "facts+text"], "required": True},
        budget={"type": int, "default": 1000}, fact_share={"type": float, "default": 0.5},
        layout={"choices": ["headings", "lines"], "default": "headings"},
        fuse={"action": "store_true"}, fuse_k={"type": float, "default": 10}, fuse_facts={"type": int, "default": 20}, dedupe={"action": "store_true"},
        split={"choices": ["all", "dev", "heldout"], "default": "all"},
    )
    command(
        "coverage", coverage, data=need, gold=need, ranked=need, facts=need, fact_ranked=need,
        layout={"choices": ["headings", "lines"], "default": "headings"},
        budget={"type": int, "default": 1000}, split={"choices": ["all", "dev", "heldout"], "default": "dev"},
    )
    command("compare", compare, gold=need, base={"nargs": "+", **need}, test={"nargs": "+", **need})
    command("verify", verify, windows=need, facts=need, out=need)
    command("agree", agree, facts=need, labels=need, checks=need)
    command("sample", sample, windows=need, facts=need, out=need, count={"type": int, "default": 200}, seed={"type": int, "default": 1})
    args = parser.parse_args()
    global LAYOUT
    LAYOUT = getattr(args, "layout", LAYOUT)
    args.function(args)


if __name__ == "__main__":
    main()
