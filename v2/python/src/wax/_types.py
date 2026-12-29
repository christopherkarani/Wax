"""What goes into a store, and what comes back."""

from __future__ import annotations

from collections.abc import Sequence
from dataclasses import dataclass, field
from datetime import datetime, timedelta, timezone
from typing import Any, Literal

Who = Literal["user", "agent", "tool", "document", "member", "note"]
"""Who said something. A member is somebody else in a team of the user, and nothing can be saved as said by one. A note
is what a language model wrote about a conversation, which only `save_note` saves."""

_START = datetime(1970, 1, 1, tzinfo=timezone.utc)


def to_ms(at: datetime | None) -> int | None:
    """Without a time zone, it is the time here."""
    return None if at is None else (at.astimezone(timezone.utc) - _START) // timedelta(milliseconds=1)


def from_ms(at: int | None) -> datetime | None:
    if at is None:
        return None
    try:
        return _START + timedelta(milliseconds=at)
    except OverflowError:
        return datetime.min.replace(tzinfo=timezone.utc) if at < 0 else datetime.max.replace(tzinfo=timezone.utc)


def _part(text: str | None, place: Sequence[int]) -> str:
    """Places are counted in bytes."""
    # Half an emoji may be in it, and Wax takes that for a character of three bytes.
    whole = (text or "").encode("utf-16", "surrogatepass").decode("utf-16", "replace")
    return whole.encode()[place[0] : place[1]].decode(errors="replace")


class WaxError(Exception):
    """What went wrong. `kind` is one word for programs, such as `invalid`."""

    def __init__(self, kind: str, message: str):
        super().__init__(message)
        self.kind = kind
        self.message = message

    def __reduce__(self) -> tuple[type[WaxError], tuple[str, str]]:
        return (WaxError, (self.kind, self.message))


@dataclass(kw_only=True, slots=True)
class NewMemory:
    """Something to save."""

    text: str
    who: Who = "user"
    space: str = ""
    """What it belongs to, such as a project. Empty means everything."""
    thread: str = ""
    """The conversation that it is from."""
    at: datetime | None = None
    """When it was said. Now, if this is not given."""
    key: str | None = None
    """Your own name for it. Saving another one with the same key changes nothing."""
    meta: Any = None
    """Whatever you want to note down about it, which has to be possible in JSON."""
    until: datetime | None = None
    """When it stops being true, after which it is no longer found."""
    rule: bool = False
    """The user asks for it from now on, so every brief begins with it. Of anybody else, it is a
    suggestion, which becomes a rule once the user agrees."""

    def _json(self) -> dict[str, Any]:
        new: dict[str, Any] = {"text": self.text, "who": self.who, "space": self.space, "thread": self.thread}
        more = {"at": to_ms(self.at), "key": self.key, "meta": self.meta, "until": to_ms(self.until)}
        return new | {k: v for k, v in more.items() if v is not None} | {"rule": self.rule}


@dataclass(frozen=True, slots=True)
class Memory:
    """Something that was saved."""

    id: str
    text: str | None
    """`None` once it is forgotten."""
    who: Who
    space: str
    thread: str
    at: datetime
    saved: datetime
    key: str | None
    meta: Any
    replaces: str | None
    """The id of the version before this one."""
    current: bool
    """False if it was replaced or forgotten, or is no longer true."""
    until: datetime | None
    seq: int
    """Its place in the store, which goes up with everything that is saved."""
    team: str | None = None
    """The team that it belongs to, if it is not the user's own."""
    by: str | None = None
    """Which member of the team saved it."""

    @staticmethod
    def _from(m: dict[str, Any]) -> Memory:
        at, saved = from_ms(m["at"]), from_ms(m["saved"])
        assert at and saved
        return Memory(
            id=m["id"],
            text=m["text"],
            who=m["who"],
            space=m["space"],
            thread=m["thread"],
            at=at,
            saved=saved,
            key=m["key"],
            meta=m["meta"],
            replaces=m["replaces"],
            current=m["current"],
            until=from_ms(m["until"]),
            seq=m["seq"],
            team=m["team"],
            by=m["by"],
        )


@dataclass(frozen=True, slots=True)
class Saved:
    ids: list[str]
    """In the order in which they were given."""
    new: int
    """How many were not there yet. One with a key that was saved before is not new."""


@dataclass(frozen=True, slots=True)
class Forgotten:
    ids: list[str]
    """Everything that was erased, older versions included."""
    complete: bool
    """False if another program is still using files with codes of these texts in them. The texts are
    gone, and the files go as soon as nothing uses them."""
    notes: int
    """How many notes were erased too, because they were made from these memories."""


@dataclass(frozen=True, slots=True)
class WantedNote:
    """What to ask a language model, so that Wax can remember in few words what took many."""

    ticket: str
    """Goes with the answer."""
    prompt: str
    """The whole request. It needs no other instructions, and the model needs no tools for it."""
    space: str
    messages: int
    """How many it is about."""


@dataclass(frozen=True, slots=True)
class Took:
    """Where the time went, in milliseconds."""

    waiting: float
    """Waiting for new memories to be read."""
    reading: float
    """Reading the question."""
    searching: float
    fetching: float
    """Getting the texts."""

    @property
    def total(self) -> float:
        return self.waiting + self.reading + self.searching + self.fetching

    @staticmethod
    def _from(t: dict[str, float]) -> Took:
        return Took(t["waiting"], t["reading"], t["searching"], t["fetching"])


@dataclass(frozen=True, slots=True)
class Match:
    """How one piece of a word of the question was matched."""

    asked: str
    found: str
    similarity: float
    """How close the two are, up to 1."""
    share: float
    """How much this piece says about what is wanted. All of them add up to 1."""


@dataclass(frozen=True, slots=True)
class Hit:
    """A memory that fits a question."""

    memory: Memory
    score: float
    """1 would be every word of the question found with exactly its meaning."""
    timely: bool
    """It was said at a time that the question names, such as "last week", or soon after. So it may come before what
    has a higher score."""
    text: str
    """The part of the text that fits best. All of it, unless it is long."""
    why: list[Match] = field(default_factory=list)
    """Empty unless you asked to explain."""


@dataclass(frozen=True, slots=True)
class Answer:
    hits: list[Hit]
    """The best first."""
    complete: bool
    """False if something that was saved just before could not be looked at in time."""
    passages: int
    """How many passages were searched."""
    took: Took

    @staticmethod
    def _from(a: dict[str, Any], question: str) -> Answer:
        def hit(h: dict[str, Any]) -> Hit:
            memory = Memory._from(h["entry"])
            why = [
                Match(_part(question, w["asked"]), _part(memory.text, w["found"]), w["similarity"], w["share"])
                for w in h.get("why", [])
            ]
            return Hit(memory, h["score"], h["timely"], _part(memory.text, h["passage"]), why)

        return Answer([hit(h) for h in a["hits"]], a["complete"], a["passages"], Took._from(a["took"]))


@dataclass(frozen=True, slots=True)
class Source:
    """Where a part of a brief is from."""

    number: int
    """In the text it is in front of it, as in `[m3]`, so that an answer can point to it."""
    memory: Memory
    score: float
    parts: list[str]
    """What of its text is in the brief."""
    rule: bool
    """It is there because the user asked for it from now on."""


@dataclass(frozen=True, slots=True)
class Brief:
    """What a language model should read before it answers a question."""

    text: str
    """What was said, the oldest first, under the date it was said on. Above it is what the user asked
    for from now on. Nothing in a memory can pass for another source or for someone else, but it can
    say what is not true or ask for something, so tell the model that these are notes."""
    tokens: int
    """About how many tokens the text is."""
    sources: list[Source]
    complete: bool
    passages: int
    took: Took

    @staticmethod
    def _from(b: dict[str, Any]) -> Brief:
        def source(s: dict[str, Any]) -> Source:
            memory = Memory._from(s["entry"])
            parts = [_part(memory.text, p) for p in s["parts"]]
            return Source(s["number"], memory, s["score"], parts, s["rule"])

        sources = [source(s) for s in b["sources"]]
        return Brief(b["text"], b["tokens"], sources, b["complete"], b["passages"], Took._from(b["took"]))


@dataclass(frozen=True, slots=True)
class Rule:
    """Something that the user asked for from now on."""

    memory: Memory
    parts: list[str]
    """What of its text says so."""
    marked: bool
    """The user said that it is one. Otherwise it only sounds like one."""

    @staticmethod
    def _from(r: dict[str, Any]) -> Rule:
        memory = Memory._from(r["entry"])
        return Rule(memory, [_part(memory.text, p) for p in r["parts"]], r["marked"])


@dataclass(frozen=True, slots=True)
class Space:
    name: str
    current: int
    """How many memories in it can be found."""


@dataclass(frozen=True, slots=True)
class Stats:
    current: int
    """How many memories can be found."""
    ever: int
    spaces: int
    unread: int
    """How many are saved, but cannot be found by their meaning yet."""
    segments: int
    log_bytes: int
    index_bytes: int
    trouble: str | None
    """Why the index does not go on, if so."""


@dataclass(frozen=True, slots=True)
class Device:
    """A device with a copy of the store."""

    id: str
    name: str
    here: bool
    at: datetime
    """When it last had news to tell."""
    behind: int
    """How many memories are here that it does not have yet."""
    to_forget: int
    """How often it was asked to forget something that it may still have."""
    unreadable: bool
    """What it says of itself cannot be read now. Then its name is made up, and it may still have all that it was
    asked to forget."""

    @staticmethod
    def _from(d: dict[str, Any]) -> Device:
        at = from_ms(d["at"])
        return Device(d["id"], d["name"], d["here"], at, d["behind"], d["to_forget"], d["unreadable"])  # type: ignore[arg-type]


@dataclass(frozen=True, slots=True)
class Sharing:
    """How a store is shared with other devices."""

    folder: str | None
    """The folder that the devices share, unless they use a server."""
    server: str | None
    """The address of the Wax server that they use, if they do."""
    code: str = field(repr=False)
    """What another device needs to join. Whoever has it can read the memories."""
    name: str
    """What this device is called."""
    devices: list[Device] = field(default_factory=list)
    """As far as is known here, this one first."""
    trouble: str | None = None
    """What went wrong the last time, if something did."""

    @staticmethod
    def _from(s: dict[str, Any]) -> Sharing:
        devices = [Device._from(d) for d in s.get("devices", [])]
        return Sharing(s.get("folder"), s.get("server"), s["code"], s["name"], devices, s.get("trouble"))


@dataclass(frozen=True, slots=True)
class Synced:
    """What came of sharing what is new since this was last asked, whether by itself or not."""

    new: int
    """Memories that came from other devices."""
    sent: int
    erased: int
    """Memories that another device was told to forget, and that are erased here now too."""
    told: int
    """How often others were told to forget something."""
    waiting: int
    """Files that have to wait for others, which may still be on their way."""
    unreadable: int
    """Files that cannot be read yet."""
    damaged: list[str]
    """Files that nobody could read for a long time. They must be damaged, and the user can delete them."""
    clean: bool
    """Nothing that is forgotten here is in the folder or on the server any more."""
    devices: list[Device]


@dataclass(frozen=True, slots=True)
class Imported:
    conversations: int
    messages: int
    new: int
    """How many of the messages were not in the store yet."""
    too_long: int
    unread: int
    """Files that are written in a way that Wax does not know."""


@dataclass(frozen=True, slots=True)
class Moved:
    """What was brought in from stores of Wax 1."""

    stores: int
    failed: list[tuple[str, str]]
    """The stores that could not be read, and why."""
    memories: int
    new: int
    withdrawn: int
    """How many were brought in earlier, and are now forgotten here too."""
    forgotten: int
    over: int
    unreadable: int
    too_long: int
    private: int
