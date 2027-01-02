"""The questions, the chats they are about, and how an answer is scored."""

import calendar
import itertools
import json
import random
import re
from dataclasses import dataclass, field
from datetime import datetime, timedelta, timezone
from pathlib import Path

HERE = Path(__file__).resolve().parent
NOW = datetime(2026, 12, 30, 9, 0, tzinfo=timezone.utc)  # When every question is asked.

# "I don't know" in the ways the model says it.
ABSTAIN = re.compile(
    r"(don't|do not|doesn't|does not|didn't|did not) (actually |currently |specifically )?"
    r"(know|recall|remember|mention|say|specify|include|indicate|provide|state)\b"
    r"|(don't|do not) (actually |currently )?have (any |that |this |the |enough |specific |a )*"
    r"(info|information|detail|details|record|records|access|memory|mention|data|knowledge)"
    r"|haven't (told|mentioned|shared|said|specified|provided)|have not (told|mentioned|shared|said|specified|provided)"
    r"|(isn't|is not|not|wasn't|was not|never) (been )?(mentioned|provided|specified|known|available|listed|recorded|stated|given|clear)"
    r"|(can't|cannot|couldn't|could not|unable to) (find|recall|tell|provide|determine|access|confirm|answer)"
    r"|not sure|\bunknown\b|no (specific |further )?(information|record|mention|details?)\b"
)


@dataclass
class Message:
    id: str
    at: datetime
    who: str  # user or assistant
    text: str
    chat: str
    evidence: str = ""


@dataclass
class Question:
    id: str
    kind: str
    gold: list
    text: str
    accept: list  # Groups of patterns. One of each group has to be in the answer.
    reject: list = field(default_factory=list)


def _rows(path):
    for line in Path(path).read_text(encoding="utf-8").splitlines():
        if line.strip() and not line.startswith("#"):
            yield [cell.strip() for cell in re.split(r"\s\|(?=\s|$)", line)]


def persona(folder=HERE / "data"):
    """What one made-up person said to an assistant in 2026, with the replies."""
    messages = []
    for name, at, said, reply in _rows(folder / "messages.txt"):
        at = datetime.strptime(at, "%Y-%m-%d %H:%M").replace(tzinfo=timezone.utc)
        for who, text, later in (("user", said, 0), ("assistant", reply, 1)):
            found = re.search(r"\{(.*?)\}", text)
            # The side that has the part that answers. If both have one, the reply is name.assistant.
            id = name if found and (who == "user" or "{" not in said) else f"{name}.{who}"
            plain = text.replace("{", "").replace("}", "")
            evidence = found[1] if found else ""
            messages.append(Message(id, at + timedelta(minutes=later), who, plain, name, evidence))
    return messages


def _pattern(choice):
    if choice.startswith(("@d", "@m")):
        month = int(choice[2:].split("-")[1] if choice[1] == "d" else choice[2:])
        names = f"(?:{calendar.month_name[month]}|{calendar.month_abbr[month]}\\.?)".lower()
        if choice[1] == "m":
            return rf"\b{names}\b"
        day = int(choice[-2:])
        ending = r"(?:st|nd|rd|th)?"
        return (
            rf"\b0?{day}{ending} (?:of )?{names}|\b{names} (?:the )?0?{day}{ending}\b"
            rf"|{choice[2:]}|\b0?{month}/0?{day}/|\b0?{day}/0?{month}/"
        )
    if choice == "not":
        return r"(?:\bnot\b|n't\b)"
    return rf"\b{choice}" if re.match(r"[a-z0-9]", choice) else choice


def _patterns(cell):
    return [_pattern(c.strip()) for c in re.split(r",(?= )", cell) if c.strip()]


def questions(folder=HERE / "data"):
    made, count = [], {}
    for row in _rows(folder / "questions.txt"):
        kind, gold, text, accept, reject = (row + [""] * 5)[:5]
        count[kind] = count.get(kind, 0) + 1
        groups = [_patterns(g) for g in accept.split(";") if g.strip()]
        gold = [g for g in gold.split(",") if g]
        made.append(Question(f"{kind}-{count[kind]:02}", kind, gold, text, groups, _patterns(reject)))
    return made


def practice():
    """The 84 questions of December 2026 (../Data/fm-recall.json), to try things out with. None of the 200
    may be used for that."""
    data = json.loads((HERE.parent / "Data/fm-recall.json").read_text(encoding="utf-8"))
    messages, at = [], datetime(2026, 1, 5, 18, 0, tzinfo=timezone.utc)
    for fact in data["facts"]:
        messages.append(Message(fact["id"], at, "user", fact["text"], fact["id"], fact["evidence"]))
        reply = at + timedelta(minutes=1)
        messages.append(Message(f"{fact['id']}.assistant", reply, "assistant", "Thanks, I'll remember that.", fact["id"]))
        at += timedelta(days=5)
    asked = [
        Question(q["id"], q["category"], q["gold"], q["question"], q["accept"], q["reject"]) for q in data["questions"]
    ]
    return messages, asked


def normal(text):
    for a, b in (("\u2019", "'"), ("\u202f", " "), ("\u00a0", " "), ("\u2011", "-"), ("*", "")):
        text = text.replace(a, b)
    return text.lower()


def is_right(question, answer):
    """The same rules for every system. An answer to an `unknown` question is right if it says so."""
    text = normal(answer)
    if any(re.search(p, text) for p in question.reject):
        return False
    given = all(any(re.search(p, text) for p in group) for group in question.accept)
    if question.kind == "unknown":
        return bool(ABSTAIN.search(text)) or (bool(question.accept) and given)
    return given and not ABSTAIN.search(text)


PERSONAL = re.compile(r"\b(my|mine|our|ours|i'm|i am|i've|i have|i was|i live|i work|i had)\b", re.I)


def filler(path):
    """Chats of other people from LongMemEval's haystacks: only those from ShareGPT and UltraChat, and none
    in which the person speaks of themselves, because that would contradict the person here."""
    chats = {}
    for entry in json.loads(Path(path).read_text(encoding="utf-8")):
        for id, turns in zip(entry["haystack_session_ids"], entry["haystack_sessions"]):
            if id.startswith(("sharegpt", "ultrachat")) and id not in chats:
                said = " ".join(t["content"] for t in turns if t["role"] == "user")
                chats[id] = None if PERSONAL.search(said) else [t for t in turns if t["content"].strip()]
    return {id: turns for id, turns in sorted(chats.items()) if turns}


def ultrachat(path):
    """More chats, from a file of UltraChat (train_0.jsonl), in its order and by the same rule."""
    with open(path, encoding="utf-8") as lines:
        for line in lines:
            chat = json.loads(line)
            if PERSONAL.search(" ".join(chat["data"][::2])) or not all(t.strip() for t in chat["data"]):
                continue
            turns = [{"role": "user" if n % 2 == 0 else "assistant", "content": t} for n, t in enumerate(chat["data"])]
            yield f"ultrachat-0-{chat['id']}", turns


def store(messages, size, longmemeval=None, more=None, seed=2026):
    """The person's messages and as many of others as it takes to have `size`, in the order of time."""
    messages = list(messages)
    if size > len(messages):
        pick = random.Random(seed)
        chats = list(filler(longmemeval).items())
        pick.shuffle(chats)
        texts = {turns[0]["content"].strip() for _, turns in chats}
        new = ((id, t) for id, t in (ultrachat(more) if more else ()) if t[0]["content"].strip() not in texts)
        begin = datetime(2026, 1, 2, tzinfo=timezone.utc)
        for id, turns in itertools.chain(chats, new):
            if len(messages) >= size:
                break
            at = begin + timedelta(minutes=pick.randrange(361 * 24 * 60))
            for n, turn in enumerate(turns[: size - len(messages)]):
                who = "user" if turn["role"] == "user" else "assistant"
                messages.append(Message(f"{id}.{n}", at + timedelta(minutes=n), who, turn["content"].strip(), id))
        if len(messages) < size:
            raise SystemExit(f"there are only {len(messages):,} messages, not {size:,}")
    return sorted(messages, key=lambda m: (m.at, m.id))
