"""A store of memories."""

from __future__ import annotations

import ctypes
import json
import os
import threading
import weakref
from collections.abc import Iterable
from dataclasses import fields
from datetime import datetime
from pathlib import Path
from typing import Any, TypeVar

from ._library import library, result
from ._types import (
    Answer,
    Brief,
    Device,
    Forgotten,
    Imported,
    Memory,
    Moved,
    NewMemory,
    Rule,
    Saved,
    Sharing,
    Space,
    Stats,
    Synced,
    WantedNote,
    WaxError,
    Who,
    to_ms,
)

T = TypeVar("T")


class _Memories:
    """What can be done with a store of the user as well as with that of a team."""

    def _call(self, do: str, **request: Any) -> dict[str, Any]:
        raise NotImplementedError

    # Saving

    def remember(
        self,
        text: str,
        *,
        who: Who = "user",
        space: str = "",
        thread: str = "",
        at: datetime | None = None,
        key: str | None = None,
        meta: Any = None,
        until: datetime | None = None,
        rule: bool = False,
    ) -> str:
        """Saves a text, and gives back its id. It is on disk when this returns."""
        new = NewMemory(
            text=text, who=who, space=space, thread=thread, at=at, key=key, meta=meta, until=until, rule=rule
        )
        return self.remember_all([new]).ids[0]

    def remember_all(self, memories: Iterable[NewMemory | str]) -> Saved:
        """Saves many texts at once, all or none. Much quicker than one by one."""
        new = [(NewMemory(text=m) if isinstance(m, str) else m)._json() for m in memories]
        return _read(Saved, self._call("remember", memories=new))

    # Finding

    def recall(
        self,
        question: str,
        *,
        limit: int = 10,
        spaces: Iterable[str] = (),
        who: Iterable[Who] = (),
        thread: str | None = None,
        not_thread: str | None = None,
        since: datetime | None = None,
        until: datetime | None = None,
        patience: float | None = None,
        explain: bool = False,
        only_own: bool = False,
    ) -> Answer:
        """Finds the memories that fit a question.

        Looks everywhere, or only in some `spaces`, at what some of them said, in one `thread` or in all
        but one, and from the time `since` up to the time `until`. `patience` is how many seconds to
        wait for the model to read what was only just saved. What the user's teams have is found as well, unless
        you want `only_own`."""
        where = _where(spaces, who, thread, not_thread, since, until, patience) | {"only_own": only_own}
        return Answer._from(self._call("recall", question=question, limit=limit, explain=explain, **where), question)

    def brief(
        self,
        question: str = "",
        *,
        tokens: int = 2000,
        spaces: Iterable[str] = (),
        who: Iterable[Who] = (),
        thread: str | None = None,
        not_thread: str | None = None,
        since: datetime | None = None,
        until: datetime | None = None,
        patience: float | None = None,
        rules: Iterable[str] | None = None,
        ahead: int | None = None,
        only_own: bool = False,
        wide: bool | None = None,
    ) -> Brief:
        """Packs what fits a question into about so many tokens, for a language model to read. Without a
        question, it says how the latest conversations ended.

        It begins with what the user asked for from now on, in all spaces where the question looks, or
        only in those that `rules` names. Dates are those of this computer, or of a clock so many
        minutes `ahead` of UTC. What the user's teams have is in it as well, unless you want `only_own`.

        A `wide` brief tells a little of everything instead of only what fits best, such as for how a project
        went or in what order things were done. If you do not say, the words of the question decide."""
        where = _where(spaces, who, thread, not_thread, since, until, patience) | {"only_own": only_own}
        rules = None if rules is None else _names(rules)
        more = {"rules": rules, "ahead": ahead, "wide": wide}
        return Brief._from(self._call("brief", question=question, tokens=tokens, **more, **where))

    # Looking around

    def memories(
        self, space: str | None = None, *, before: Memory | None = None, ended: bool = False, limit: int = 50
    ) -> list[Memory]:
        """The memories, the newest first. For the next page, pass the last one as `before`. With `ended`,
        also those that were replaced or are no longer true."""
        seq = None if before is None else before.seq
        return [Memory._from(m) for m in self._call("list", space=space, before=seq, ended=ended, limit=limit)["memories"]]

    def spaces(self) -> list[Space]:
        return [_read(Space, s) for s in self._call("spaces")["spaces"]]

    def stats(self) -> Stats:
        return _read(Stats, self._call("stats"))

    # Sharing

    def sharing(self) -> Sharing | None:
        """How the store is shared, if it is."""
        sharing = self._call("sharing")["sharing"]
        return None if sharing is None else Sharing._from(sharing)

    def sync(self, patience: float = 60) -> Synced | None:
        """Shares what is new now. None if that takes more than so many seconds. Then the next time goes
        on from there."""
        done = self._call("sync", patience=_ms(patience))
        if not done["done"]:
            return None
        return _read(Synced, done | {"devices": [Device._from(d) for d in done["devices"]]})

    def remove_device(self, id: str) -> None:
        """Takes a device off the list, such as one that is lost. It keeps its memories and the code, so this keeps
        nobody out of a team. :meth:`Team.renew` does."""
        self._call("remove_device", id=id)

    # Upkeep

    def settle(self, patience: float = 60) -> bool:
        """Waits until everything that was saved can be found. False if that takes more than so many
        seconds."""
        return bool(self._call("settle", patience=_ms(patience))["settled"])


class Wax(_Memories):
    """A store of memories, in a folder on this computer. It is made if there is none.

    Any number of threads may use it at once, and several programs may have the same store open. In
    `asyncio`, use `await asyncio.to_thread(wax.recall, "...")`.
    """

    def __init__(self, folder: str | os.PathLike[str]):
        self.folder = Path(folder)
        self._lock = threading.Condition()
        self._calls = 0
        store = ctypes.c_void_p()
        path = os.fspath(folder).encode()
        result(library().wax_open(path, len(path), ctypes.byref(store)))
        self._store: ctypes.c_void_p | None = store
        self._process = os.getpid()
        self._end = weakref.finalize(self, _close, store, self._process)
        # Everything is on disk already, and another thread may still be using it then.
        self._end.atexit = False

    @staticmethod
    def version() -> str:
        """The version of Wax itself."""
        return str(library().wax_version().decode())

    def close(self) -> None:
        """Waits for what other threads are doing with the store, and closes it."""
        if self._process != os.getpid():
            # Another thread may have been at work when this process began, and is not here.
            self._store = None
            return
        with self._lock:
            self._lock.wait_for(lambda: self._calls == 0)
            self._store = None
        self._end()

    def __enter__(self) -> Wax:
        return self

    def __exit__(self, *_: object) -> None:
        self.close()

    def __repr__(self) -> str:
        return f"Wax({str(self.folder)!r})"

    def _call(self, do: str, **request: Any) -> dict[str, Any]:
        asked = {k: v for k, v in request.items() if v is not None}
        text = json.dumps({"do": do, **asked}, allow_nan=False).encode()
        if self._process != os.getpid():
            raise WaxError("invalid", "open the store again in a new process")
        with self._lock:
            if self._store is None:
                raise WaxError("invalid", "the store is closed")
            store = self._store
            self._calls += 1
        try:
            return result(library().wax_call(store, text, len(text)))
        finally:
            with self._lock:
                self._calls -= 1
                self._lock.notify_all()

    # Saving

    def correct(self, id: str, text: str, *, who: Who = "user") -> str:
        """Replaces the text of a memory, and gives back the new id. The old text stays in its history,
        but is no longer found."""
        return str(self._call("correct", id=id, text=text, who=who)["id"])

    def forget(self, *ids: str) -> Forgotten:
        """Erases memories and every version of them, for good."""
        return _read(Forgotten, self._call("forget", ids=list(ids)))

    # Rules

    def rules(self, *spaces: str) -> list[Rule]:
        """What the user asked for from now on, such as "always run the tests first", the newest first.
        Wax finds it in the user's own words, but only if they are English."""
        return [Rule._from(r) for r in self._call("rules", spaces=list(spaces))["rules"]]

    def suggestions(self, *spaces: str) -> list[Memory]:
        """What agents and others say that the user wants from now on, the newest first. None of it is a
        rule until the user agrees, which `set_rule` is for."""
        return [Memory._from(m) for m in self._call("suggestions", spaces=list(spaces))["memories"]]

    def set_rule(self, id: str, rule: bool) -> str:
        """The user says that something is a rule, all of it, or that nothing in it is one. If it was a
        suggestion of somebody else, a rule takes its place, which the user says. Gives back the id of
        that, or the same one if there is no new one."""
        return self._call("set_rule", id=id, rule=rule)["id"]

    # Notes about conversations

    def next_note(self) -> WantedNote | None:
        """What to ask a language model next, if anything needs a note: something long that was said in one
        conversation, of which nobody has said anything for half an hour, or that is already much longer. A question
        about months of work finds far more with such notes than without.

        What the user said goes to that model, so do this only if the user wants it. The same is not asked again for
        ten minutes, and not for a week if nothing came of it twice."""
        note = self._call("next_note")["note"]
        return None if note is None else _read(WantedNote, note)

    def notes_wanted(self) -> int:
        """How many are wanted now."""
        return int(self._call("notes_wanted")["wanted"])

    def save_note(self, wanted: WantedNote, answer: str | None) -> str | None:
        """Saves what the model answered, and gives back the id of the note. `None` if there was nothing to note, or if
        something that it was about was forgotten or corrected in the meantime. A note is erased as soon as anything
        goes that the model was shown for it.

        Without an answer, the same can be asked again at once. This is for when the model was not there."""
        id = self._call("save_note", ticket=wanted.ticket, answer=answer)["id"]
        return None if id is None else str(id)

    # Looking around

    def get(self, id: str) -> Memory | None:
        found = self._call("get", id=id)["memory"]
        return None if found is None else Memory._from(found)

    def history(self, id: str) -> list[Memory]:
        """Every version of a memory, the oldest first."""
        return [Memory._from(m) for m in self._call("history", id=id)["memories"]]

    # Bringing in what is already there

    def import_claude_code(self, folder: str | os.PathLike[str] = "~/.claude/projects") -> Imported:
        """Saves the conversations that Claude Code keeps on this computer. Each project becomes a space
        and each conversation a thread. Doing it again adds only what is new."""
        return _read(Imported, self._call("import_claude_code", folder=_path(folder)))

    def import_codex(self, folder: str | os.PathLike[str] = "~/.codex") -> Imported:
        """The same for Codex."""
        return _read(Imported, self._call("import_codex", folder=_path(folder)))

    def import_wax_1(self, stores: Iterable[str | os.PathLike[str]] | None = None) -> Moved:
        """Saves what Wax 1 remembers: in these files, or else in the usual place. They are not changed."""
        names = None if stores is None else [_path(s) for s in stores]
        moved = self._call("import_wax_1", stores=names)
        return _read(Moved, moved | {"failed": [(f["store"], f["why"]) for f in moved["failed"]]})

    # Sharing with other devices

    def share(self, where: str | os.PathLike[str], name: str) -> Sharing:
        """Shares the store with other devices, through a Wax server or a folder. What goes there is encrypted.
        `name` is what this device is called.

        `where` is the address of the server, such as ``https://wax.example.com``. If it wants a key, that goes
        in front: ``https://key@wax.example.com``. Or it is a folder that is empty or not there yet, and that a
        service such as Dropbox or Syncthing brings to other devices.

        Every other device needs the same address or folder, and the code, to :meth:`join`. From then on, what is
        new is shared by itself while the store is open."""
        return Sharing._from(self._call("share", **_through(where), name=name))

    def join(self, where: str | os.PathLike[str], code: str, name: str) -> Sharing:
        """Makes this store and one that another device shares the same. Both keep all they have."""
        return Sharing._from(self._call("join_sharing", **_through(where), code=code, name=name))

    def stop_sharing(self) -> bool:
        """The memories stay here, in the folder and on the other devices. A server deletes what it has if there
        is no other device. False if it is out of reach now, and hears of this later while the store is open."""
        return bool(self._call("stop_sharing")["told"])

    # Teams

    def teams(self) -> list[Team]:
        """The teams that the user is in."""
        return [Team(self, t) for t in self._call("teams")["teams"]]

    def begin_team(self, name: str, me: str, where: str | os.PathLike[str]) -> Team:
        """Begins a team, whose members share memories. `me` is what the others call the user, and `where` is a
        Wax server or a folder of the team's own, as for :meth:`share`.

        Nothing of the user's is in it until :meth:`share_with` puts it there. Whoever is to join needs
        the :meth:`Team.invitation`."""
        return Team(self, self._call("begin_team", name=name, me=me, **_through(where))["team"])

    def join_team(
        self, invitation: str, me: str, folder: str | os.PathLike[str] | None = None, anyway: bool = False
    ) -> Team:
        """Only a team that shares through a folder needs one here: where that folder is on this computer.

        If the user is in this team already and the invitation takes it to another place, this fails with an error of
        the kind "moves", unless the user wants that `anyway`: somebody who was kept out of the team can make such an
        invitation too."""
        folder = None if folder is None else _path(folder)
        joined = self._call("join_team", invitation=invitation, me=me, folder=folder, anyway=anyway)
        return Team(self, joined["team"])

    def leave_team(self, team: Team, anyway: bool = False) -> bool:
        """Erases what the team has on this computer. The others keep it. If something that the user did in it has
        not reached them, this fails with an error of the kind "unsent", and the user stays in it, unless it is to be
        left `anyway`. False if its server is out of reach now, and still has this device on its list."""
        return bool(self._call("leave_team", team=team.number, anyway=anyway)["told"])

    def share_with(self, team: Team, *ids: str, space: str | None = None) -> Saved:
        """Gives a team a copy of some of the user's own memories. They have the name of their space there too, or
        another one if you give it. Once the user forgets one of them, it goes away for the whole team."""
        return _read(Saved, self._call("share_with", team=team.number, ids=list(ids), space=space))

    def shared_with(self, id: str) -> list[Memory]:
        """The copies that teams have of one of the user's own memories."""
        return [Memory._from(m) for m in self._call("shared_with", id=id)["memories"]]

    # Upkeep

    def check(self) -> int:
        """Looks for damage in the index, and says in how many files there is some. They are made
        again."""
        return int(self._call("check")["damaged"])


class Team(_Memories):
    """Some people who share memories. This finds and changes only what the team has, while :class:`Wax` finds
    that along with what is the user's own.

    What the members save is `who` "member" to each other, and `by` says which one. To correct or forget one of
    these memories, use :class:`Wax`. That is then so for everybody in the team. What is saved here as a rule is only
    a suggestion to the others. An id is good on this computer only, for as long as the user is in the team."""

    number: int
    name: str
    me: str
    """What the others call the user."""

    def __init__(self, wax: Wax, team: dict[str, Any]):
        self._wax = wax
        self.number, self.name, self.me = team["number"], team["name"], team["me"]

    def __repr__(self) -> str:
        return f"Team({self.name!r}, me={self.me!r})"

    def _call(self, do: str, **request: Any) -> dict[str, Any]:
        return self._wax._call(do, team=self.number, **request)

    def invitation(self) -> str:
        """What someone needs to join. Whoever has it can read all that is in the team."""
        return str(self._call("invitation")["invitation"])

    def renew(self, where: str | os.PathLike[str]) -> str:
        """Has the team go on without some of its members: in another folder, or on a server, which can be the same
        one. Everybody who is to stay needs the new invitation that this gives back. The others keep what they
        have, but get nothing new."""
        return str(self._call("renew_team", **_through(where))["invitation"])


def _close(store: ctypes.c_void_p, process: int) -> None:
    # A copy of a process has the store, but not the threads that work on it.
    if process == os.getpid():
        library().wax_close(store)


def _read(kind: type[T], ok: dict[str, Any]) -> T:
    """Later versions may say more than this one knows."""
    return kind(**{f.name: ok[f.name] for f in fields(kind)})  # type: ignore[arg-type]


def _ms(seconds: float) -> int:
    return max(0, round(min(seconds, 1e9) * 1000))


def _through(where: str | os.PathLike[str]) -> dict[str, str]:
    if isinstance(where, str) and where.lower().startswith(("https://", "http://")):
        return {"server": where}
    return {"folder": _path(where)}


def _path(path: str | os.PathLike[str]) -> str:
    return str(Path(path).expanduser())


def _names(names: Iterable[str]) -> list[str]:
    # One name by itself is an easy mistake, and would be taken for a list of letters.
    return [names] if isinstance(names, str) else list(names)


def _where(
    spaces: Iterable[str],
    who: Iterable[Who],
    thread: str | None,
    not_thread: str | None,
    since: datetime | None,
    until: datetime | None,
    patience: float | None,
) -> dict[str, Any]:
    return {
        "spaces": _names(spaces),
        "who": _names(who),
        "thread": thread,
        "not_thread": not_thread,
        "since": to_ms(since),
        "until": to_ms(until),
        "patience": None if patience is None else _ms(patience),
    }
