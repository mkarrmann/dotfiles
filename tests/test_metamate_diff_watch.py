"""Checks for the Metamate diff-watch script's own logic; no meta CLI calls.

Run with: python3 -m unittest discover -s tests -p test_metamate_diff_watch.py
"""

import importlib.util
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
_path = ROOT / "agent_config/skills-metamate/phabricator-diff-watch/scripts/diff_watch.py"
_spec = importlib.util.spec_from_file_location("diff_watch", _path)
dw = importlib.util.module_from_spec(_spec)
sys.modules["diff_watch"] = dw
_spec.loader.exec_module(dw)

SESSION = "0d9e3a11-7217-4978-95d2-2f5577ece8d2"
OTHER = "f0a65c97-099a-4a52-aae5-7b8a50b03427"


class DiffNumberTest(unittest.TestCase):
    def test_accepts_the_spellings_people_paste(self):
        self.assertEqual([dw.parse_diff(t) for t in ("D123", "d123", "123", " D123 ")], ["D123"] * 4)

    def test_refuses_anything_else(self):
        for text in ("Dbogus", "D12a", "", "T123"):
            with self.assertRaises(dw.DiffWatchError):
                dw.parse_diff(text)


class WatchesTest(unittest.TestCase):
    def test_finds_this_sessions_watches_by_diff_and_ignores_the_rest(self):
        listed = [
            {"id": "s-1", "name": dw.watch_name(SESSION, "D123", "ci")},
            {"id": "s-2", "name": dw.watch_name(SESSION, "D123", "comments")},
            {"id": "s-3", "name": dw.watch_name(SESSION, "D456", "ci")},
            {"id": "s-4", "name": dw.watch_name(OTHER, "D123", "ci")},
            {"id": "s-5", "name": "my-diffs-ci"},
            "not a row",
        ]
        self.assertEqual(
            dw.our_watches(SESSION, listed),
            {
                "D123": [
                    (dw.watch_name(SESSION, "D123", "ci"), "s-1"),
                    (dw.watch_name(SESSION, "D123", "comments"), "s-2"),
                ],
                "D456": [(dw.watch_name(SESSION, "D456", "ci"), "s-3")],
            },
        )

    def test_an_empty_or_odd_listing_finds_nothing(self):
        self.assertEqual(dw.our_watches(SESSION, None), {})
        self.assertEqual(dw.our_watches(SESSION, []), {})


class LifecycleTest(unittest.TestCase):
    def test_prunes_only_diffs_that_finished(self):
        statuses = {"D1": "Committed", "D2": "Unpublished", "D3": "Abandoned", "D4": "Needs Review", "D5": "Closed"}
        self.assertEqual(dw.terminal(statuses), ["D1", "D3", "D5"])

    def test_reads_whether_create_found_a_periodic_check(self):
        missing = {
            "periodic_check": "its events may not announce every change, and periodic checks haven't reached it yet (none run on a Mac); add a one-shot timer, or block on it with `wait`"
        }
        self.assertTrue(dw.lacks_periodic_check(missing))
        self.assertFalse(dw.lacks_periodic_check({"periodic_check": None}))
        self.assertFalse(dw.lacks_periodic_check({}))

    def test_ci_state_reads_the_ci_status_row(self):
        row = {"version": "485537727", "overall_status": "FAILED", "failed": "3", "pending": "0"}
        self.assertEqual(dw.ci_state(row).describe(), "CI FAILED, 3 failed on version 485537727")


if __name__ == "__main__":
    unittest.main()
