"""python3 -m unittest test_spotlight"""
import re
import unittest
from pathlib import Path

from spotlight import ready, worked


def rows(found, busy=0.0, minutes=range(0, 61, 5)):
    return [{"seconds": m * 60, "found": found, "busy": busy} for m in minutes]


class Ready(unittest.TestCase):
    some = [0, 2, 7, 12]

    def test_the_same_for_half_an_hour(self):
        self.assertTrue(ready(rows(self.some), 15))
        self.assertFalse(ready(rows(self.some, minutes=range(0, 26, 5)), 15))

    def test_not_while_more_are_found(self):
        self.assertFalse(ready(rows([0, 7, 12], minutes=range(0, 41, 5)) + rows(self.some, minutes=range(45, 61, 5)), 15))

    def test_not_while_it_works(self):
        self.assertFalse(ready(rows(self.some, busy=0.8), 15))

    def test_not_before_it_began(self):
        self.assertFalse(ready(rows([]), 15))

    def test_every_part_has_to_be_there(self):
        self.assertFalse(ready(rows([0, 2, 7]), 15))

    def test_nothing_measured_yet(self):
        self.assertFalse(ready([], 15))


class Worked(unittest.TestCase):
    def test_both_processes_count(self):
        listing = (
            "  0:09.50 /System/Library/Frameworks/CoreSpotlight.framework/spotlightknowledged\n"
            " 61:30.00 /usr/libexec/spotlightknowledged.updater\n"
            "  0:04.74 /usr/libexec/spotlightknowledged.importer\n"
            "  5:00.00 /usr/sbin/other\n"
        )
        self.assertAlmostEqual(worked(listing), 9.5 + 61 * 60 + 30)


class Probes(unittest.TestCase):
    def test_no_word_in_common(self):
        for line in (Path(__file__).parent / "data/probes.txt").read_text(encoding="utf-8").splitlines():
            if not line.startswith("#"):
                text, meaning = (set(re.findall(r"[a-z]+", part.lower())) for part in line.split("|"))
                self.assertFalse(text & meaning, line)


if __name__ == "__main__":
    unittest.main()
