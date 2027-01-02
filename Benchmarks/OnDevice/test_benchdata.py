"""python3 -m unittest test_benchdata"""
import unittest

import benchdata as b
from memory import passages


class Scoring(unittest.TestCase):
    def setUp(self):
        self.of = {q.text: q for q in b.questions()}

    def right(self, question, answer):
        return b.is_right(self.of[question], answer)

    def test_dates_in_any_form(self):
        ask = "On what date was my bike stolen?"
        for answer in ("March 9, 2026", "On 9 March.", "It was the 9th of March", "2026-03-09", "Monday, 9\u202fMarch"):
            self.assertTrue(self.right(ask, answer), answer)
        for answer in ("March 10, 2026", "19 March", "9 May", "March 2026"):
            self.assertFalse(self.right(ask, answer), answer)

    def test_every_part_is_needed(self):
        ask = "In which towns do my mother and my father live?"
        self.assertTrue(self.right(ask, "Your mum lives in Hull and your dad in York."))
        self.assertFalse(self.right(ask, "Your mum lives in Hull."))

    def test_the_old_answer_is_wrong(self):
        self.assertFalse(self.right("When is my piano lesson?", "Your lessons are on Wednesdays at six."))
        self.assertTrue(self.right("When is my piano lesson?", "On Tuesdays, no longer on Wednesdays."))

    def test_not_knowing(self):
        self.assertTrue(self.right("What's my blood group?", "I don\u2019t know your blood group."))
        self.assertFalse(self.right("What's my blood group?", "It is A positive."))
        self.assertFalse(self.right("Do I still eat meat?", "I don't have any information about that."))

    def test_passages_keep_every_word(self):
        text = "One two. " * 200 + "x" * 1500 + "\nThe end"
        parts = passages(text)
        self.assertEqual("".join("".join(parts).split()), "".join(text.split()))
        self.assertLessEqual(max(map(len, parts)), 600)


if __name__ == "__main__":
    unittest.main()
