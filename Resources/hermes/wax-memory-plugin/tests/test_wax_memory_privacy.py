"""The capture filter, on the cases the Swift filter runs too."""

from __future__ import annotations

import json
import sys
import time
import unittest
from pathlib import Path

PLUGIN_DIR = Path(__file__).resolve().parents[1]
if str(PLUGIN_DIR) not in sys.path:
    sys.path.insert(0, str(PLUGIN_DIR))

from wax_memory_privacy import scrub  # noqa: E402

CASES = json.loads(
    (Path(__file__).resolve().parent / "privacy_filter_cases.json").read_text(encoding="utf-8")
)


class PrivacyFilterTests(unittest.TestCase):
    def test_shared_cases(self) -> None:
        self.assertGreater(len(CASES), 20)
        for case in CASES:
            with self.subTest(case["name"]):
                scrubbed = scrub(case["input"])
                self.assertEqual(scrubbed, case["expected"])
                self.assertEqual(scrub(scrubbed), scrubbed, "scrubbing twice changes the text")

    def test_missing_text(self) -> None:
        self.assertEqual(scrub(None), "")
        self.assertEqual(scrub(""), "")

    def test_long_text_takes_time_in_proportion(self) -> None:
        # Twice the text may take twice as long, not four times: these took up to 26 seconds.
        for unit in ("TOKEN", "curl ", "curl -u ", "mysql ", "mysql-", "-uuuu", "--a-", "password ", "password=\""):
            with self.subTest(unit):
                text = unit * (100_000 // len(unit))
                started = time.process_time()
                scrub(text)
                self.assertLess(time.process_time() - started, 5)


if __name__ == "__main__":
    unittest.main()
