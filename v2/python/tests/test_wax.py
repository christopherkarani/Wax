import gc
import multiprocessing
import os
import pickle
import subprocess
import tempfile
import threading
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path

from wax import NewMemory, Wax, WaxError


def _in_a_copy(wax, out):
    try:
        wax.stats()
    except WaxError as e:
        wax.close()
        out.put(e.message)


class WaxTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.folder = Path(folder.name) / "é memory.wax"
        self.wax = Wax(self.folder)
        self.addCleanup(lambda: self.wax.close())

    def test_remembers_and_finds(self):
        wax = self.wax
        rent = wax.remember("The rent is due on the first. 🏠", space="home", meta={"from": ["a letter"]})
        wax.remember_all(["Mira is allergic to peanuts.", NewMemory(text="The tests pass now.", who="agent")])
        answer = wax.recall("when do I have to pay for the flat?", explain=True)
        self.assertTrue(answer.complete)
        best = answer.hits[0]
        self.assertEqual((best.memory.id, best.text), (rent, "The rent is due on the first. 🏠"))
        self.assertEqual((best.memory.space, best.memory.meta), ("home", {"from": ["a letter"]}))
        self.assertAlmostEqual(sum(w.share for w in best.why), 1, places=4)
        self.assertIn("rent", [w.found for w in best.why])
        self.assertEqual([h.memory.who for h in wax.recall("tests", who=["agent"]).hits], ["agent"])
        self.assertEqual(len(wax.recall("rent", spaces=["home"]).hits), 1)
        self.assertEqual(len(wax.recall("rent", spaces="home").hits), 1)
        self.assertGreater(answer.took.total, 0)
        # Someone cut the question in the middle of a character.
        cut = wax.recall("\ud83c rent", explain=True).hits[0]
        self.assertIn(("rent", "rent"), [(w.asked, w.found) for w in cut.why])

    def test_times(self):
        wax, day = self.wax, timedelta(days=1)
        at = datetime(2024, 2, 29, 12, 30, 0, 123000, tzinfo=timezone(timedelta(hours=3)))
        old = wax.remember("The boat is red.", at=at)
        self.assertEqual(wax.get(old).at, at)
        # Without a time zone it is the time here.
        here = datetime(2024, 3, 9, 8)
        new = wax.remember("The boat is blue.", at=here)
        self.assertEqual(wax.get(new).at, here.astimezone())
        self.assertEqual([h.memory.id for h in wax.recall("boat", until=at + day).hits], [old])
        self.assertEqual([h.memory.id for h in wax.recall("boat", since=at + day).hits], [new])
        wax.remember("Gone soon.", until=at)
        self.assertNotIn("Gone soon.", [m.text for m in wax.memories()])
        self.assertEqual(wax.get(wax.remember("Long ago.", at=datetime.min.replace(tzinfo=timezone.utc))).at.year, 1)

    def test_corrects_and_forgets(self):
        wax = self.wax
        first = wax.remember("The door code is 1234.")
        second = wax.correct(first, "The door code is 9876.")
        self.assertEqual([m.text for m in wax.history(second)], ["The door code is 1234.", "The door code is 9876."])
        self.assertEqual([m.replaces for m in wax.history(first)], [None, first])
        self.assertEqual([m.id for m in wax.memories()], [second])
        self.assertEqual({m.id for m in wax.memories(ended=True)}, {first, second})
        gone = wax.forget(second)
        self.assertEqual((set(gone.ids), gone.complete), ({first, second}, True))
        self.assertEqual((wax.get(first).text, wax.get(first).current), (None, False))
        self.assertIsNone(wax.get("00000000-0000-0000-0000-000000000000"))
        self.assertEqual(wax.recall("door code").hits, [])

    def test_notes(self):
        wax, day = self.wax, datetime(2026, 3, 2, tzinfo=timezone.utc)
        self.assertEqual((wax.next_note(), wax.notes_wanted()), (None, 0))
        said = ["We paint the hull green. " + "The weather is good. " * 150, "It is painted now."]
        ids = wax.remember_all([NewMemory(text=t, space="boat", thread="1", at=day) for t in said]).ids
        wanted = wax.next_note()
        self.assertEqual((wanted.space, wanted.messages), ("boat", 2))
        self.assertIn("We paint the hull green.", wanted.prompt)
        self.assertIsNone(wax.save_note(wanted, None))
        note = wax.save_note(wax.next_note(), "- The hull is green.")
        self.assertEqual((wax.get(note).who, wax.get(note).text), ("note", "The hull is green."))
        self.assertEqual(wax.forget(ids[1]).notes, 1)
        self.assertIsNone(wax.get(note).text)

    def test_briefs_and_rules(self):
        wax = self.wax
        asked = wax.remember("The boat leaks. Always run the tests first.", space="boat")
        [rule] = wax.rules()
        self.assertEqual((rule.memory.id, rule.parts, rule.marked), (asked, ["Always run the tests first."], False))
        brief = wax.brief("what is wrong with the boat?", tokens=500, ahead=0)
        self.assertIn("The boat leaks.", brief.text)
        self.assertEqual([s.rule for s in brief.sources], [True, False])
        self.assertLessEqual(brief.tokens, 500)
        self.assertEqual([s.rule for s in wax.brief("the boat", rules=[]).sources], [False])
        self.assertEqual(len(wax.brief("the boat", rules=[], wide=True).sources), 1)
        wax.set_rule(asked, False)
        self.assertEqual(wax.rules("boat"), [])
        wax.remember("Answer in French.", rule=True)
        self.assertTrue(wax.rules()[0].marked)
        wish = wax.remember("The user wants short answers.", who="agent", rule=True)
        self.assertEqual([m.id for m in wax.suggestions()], [wish])
        self.assertEqual(wax.suggestions("boat"), [])
        agreed = wax.set_rule(wish, True)
        self.assertNotEqual(agreed, wish)
        self.assertEqual(wax.rules()[0].memory.id, agreed)
        self.assertEqual(wax.suggestions(), [])

    def test_pages(self):
        wax = self.wax
        saved = wax.remember_all(NewMemory(text=f"Note {i}", key=f"{i}") for i in range(12))
        self.assertEqual((len(saved.ids), saved.new), (12, 12))
        self.assertEqual(wax.remember_all([NewMemory(text="Note 3", key="3")]).new, 0)
        page = wax.memories(limit=5)
        self.assertEqual([m.text for m in page], [f"Note {i}" for i in range(11, 6, -1)])
        self.assertEqual(wax.memories(before=page[-1], limit=1)[0].text, "Note 6")
        self.assertEqual([(s.name, s.current) for s in wax.spaces()], [("", 12)])
        self.assertTrue(wax.settle(30))
        self.assertEqual((wax.stats().current, wax.stats().unread, wax.check()), (12, 0, 0))

    def test_brings_in_conversations(self):
        chats = self.folder.parent / "projects" / "boat"
        chats.mkdir(parents=True)
        line = '{"type":"user","uuid":"1","sessionId":"s","cwd":"/code/boat","message":{"content":"Paint it red."}}'
        (chats / "s.jsonl").write_text(line + "\n")
        done = self.wax.import_claude_code(chats.parent)
        self.assertEqual((done.conversations, done.new), (1, 1))
        self.assertEqual(self.wax.memories("boat")[0].thread, "s")
        self.assertEqual(self.wax.import_codex(chats).conversations, 0)
        moved = self.wax.import_wax_1([chats / "none.wax"])
        self.assertEqual((moved.stores, len(moved.failed)), (0, 1))

    def test_says_what_is_wrong(self):
        with self.assertRaises(WaxError) as c:
            self.wax.correct("nonsense", "x")
        self.assertEqual(c.exception.kind, "invalid")
        self.assertEqual(pickle.loads(pickle.dumps(c.exception)).message, c.exception.message)
        with self.assertRaises(WaxError):
            Wax(__file__)
        with self.assertRaises(ValueError):
            self.wax.remember("x", meta=float("nan"))
        self.wax.close()
        self.wax.close()
        with self.assertRaisesRegex(WaxError, "closed"):
            self.wax.stats()

    def test_the_program_goes_to_another_folder(self):
        here = os.getcwd()
        self.addCleanup(os.chdir, here)
        os.chdir(self.folder.parent)
        with Wax("other.wax") as wax:
            wax.remember("Still there.")
            os.chdir(here)
            self.assertEqual(wax.recall("there").hits[0].text, "Still there.")

    def test_many_threads(self):
        wax, wrong = self.wax, []

        def work(n):
            try:
                for i in range(10):
                    wax.remember(f"Boat {n} has the number {i}.", thread=f"{n}")
                    wax.recall(f"which number has boat {n}?")
            except WaxError as e:
                wrong.append(e)

        threads = [threading.Thread(target=work, args=(n,)) for n in range(8)]
        [t.start() for t in threads]
        [t.join() for t in threads]
        self.assertEqual((wrong, wax.stats().current), ([], 80))
        # Closing waits for the others.
        late = [threading.Thread(target=lambda: wrong.append(wax.settle(5))) for _ in range(4)]
        [t.start() for t in late]
        while wax._calls == 0 and any(t.is_alive() for t in late):
            pass
        wax.close()
        [t.join() for t in late]

    def test_two_devices_remember_the_same(self):
        shared = Path(self.folder).parent / "shared"
        with Wax(str(self.folder) + "-other") as other:
            self.wax.remember("The boat is called Seabird.")
            self.assertIsNone(self.wax.sharing())
            sharing = self.wax.share(shared, "Desk")
            self.assertNotIn(sharing.code, repr(sharing))
            with self.assertRaises(WaxError):
                other.join(shared, "hello", "Lap")
            other.join(shared, sharing.code, "Lap")
            self.wax.sync()
            id = other.remember("The harbour closes at ten.")
            other.sync()
            self.wax.sync()
            texts = [sorted(m.text for m in w.memories()) for w in (self.wax, other)]
            self.assertEqual(texts, [["The boat is called Seabird.", "The harbour closes at ten."]] * 2)
            other.forget(id)
            done = other.sync()
            self.assertTrue(done.clean)
            self.assertEqual([(d.name, d.here, d.to_forget > 0) for d in done.devices], [("Lap", True, False), ("Desk", False, True)])
            self.wax.sync()
            self.assertEqual([m.text for m in self.wax.memories()], ["The boat is called Seabird."])
            other.remove_device(done.devices[1].id)
            self.assertEqual([d.name for d in other.sharing().devices], ["Lap"])
            other.stop_sharing()
            self.assertIsNone(other.sharing())

    def test_two_devices_share_through_a_server(self):
        with self.assertRaises(WaxError) as why:
            self.wax.share("http://127.0.0.1:1", "Desk")
        self.assertEqual(why.exception.kind, "server")
        program = Path(__file__).parents[2] / "target/release" / f"wax-server{'.exe' if os.name == 'nt' else ''}"
        if not program.exists():
            self.skipTest("there is no wax-server")
        database = Path(self.folder).parent / "server.db"
        server = subprocess.Popen(
            [program, "--listen", "127.0.0.1:0", "--database", database], stdout=subprocess.PIPE, text=True
        )
        self.addCleanup(server.communicate)
        self.addCleanup(server.kill)
        address = server.stdout.readline().split()[-1]
        with Wax(str(self.folder) + "-other") as other:
            self.wax.remember("The boat is called Seabird.")
            sharing = self.wax.share(address, "Desk")
            self.assertEqual((sharing.server, sharing.folder), (address, None))
            self.wax.sync()
            other.join(address, sharing.code, "Lap")
            self.assertEqual(other.sync().new, 1)
            self.assertEqual([m.text for m in other.memories()], ["The boat is called Seabird."])

    def test_a_team(self):
        with tempfile.TemporaryDirectory() as folder, Wax(Path(folder) / "ben") as ben:
            place = Path(folder) / "garden"
            shed = self.wax.remember("The shed key is under the blue pot.", space="beds")
            self.wax.remember("Ana is moving house.")
            garden = self.wax.begin_team("Garden", "Ana", place)
            self.assertEqual((garden.name, garden.me, garden.memories()), ("Garden", "Ana", []))
            self.assertEqual(len(self.wax.share_with(garden, shed).ids), 1)
            self.assertEqual([m.team for m in self.wax.shared_with(shed)], ["Garden"])
            self.assertTrue(garden.sync())

            self.assertRaises(WaxError, ben.join_team, "hello", "Ben", place)
            theirs = ben.join_team(garden.invitation(), "Ben", place)
            theirs.remember("The hose leaks at the tap.")
            self.assertTrue(theirs.sync())
            self.assertTrue(garden.sync())
            self.assertTrue(ben.settle() and theirs.settle())
            [team] = ben.teams()
            self.assertEqual(repr(team), "Team('Garden', me='Ben')")
            found = ben.recall("where is the key of the shed?", limit=1).hits[0].memory
            self.assertEqual((found.who, found.by, found.team, found.space), ("member", "Ana", "Garden", "beds"))
            self.assertEqual(ben.recall("where is the key of the shed?", only_own=True).hits, [])
            self.assertIn('Teammate "Ana": The shed key', ben.brief("where is the key of the shed?").text)
            self.assertEqual([m.by for m in garden.memories()], ["Ben", "Ana"])
            self.assertEqual([d.name for d in garden.sharing().devices], ["Ana", "Ben"])

            self.wax.forget(shed)
            self.assertTrue(garden.sync())
            self.assertEqual(theirs.sync().erased, 1)
            self.assertEqual([m.text for m in theirs.memories()], ["The hose leaks at the tap."])

            invitation = garden.renew(Path(folder) / "again")
            self.assertNotEqual(invitation, theirs.invitation())
            self.assertTrue(ben.leave_team(theirs))
            self.assertEqual(ben.teams(), [])
            self.assertRaises(WaxError, theirs.memories)

    def test_goes_away_by_itself(self):
        second = Wax(self.folder)
        second.remember("Still there.")
        end = second._end
        del second
        gc.collect()
        self.assertFalse(end.alive)
        self.assertEqual(self.wax.memories()[0].text, "Still there.")

    @unittest.skipUnless("fork" in multiprocessing.get_all_start_methods(), "needs fork")
    def test_a_copy_of_the_process_opens_it_again(self):
        fork = multiprocessing.get_context("fork")
        out = fork.Queue()
        self.wax.remember_all(f"Note {i} " * 50 for i in range(300))
        busy = threading.Thread(target=self.wax.settle, args=(2,))
        busy.start()
        self.addCleanup(busy.join)
        p = fork.Process(target=_in_a_copy, args=(self.wax, out))
        p.start()
        self.assertIn("new process", out.get(timeout=20))
        p.join(20)
        self.assertEqual(p.exitcode, 0)


if __name__ == "__main__":
    unittest.main()
