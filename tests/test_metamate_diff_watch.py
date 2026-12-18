"""Exercise native subscriptions and the temporary CI hook without touching a real session."""

from __future__ import annotations

import importlib
import io
import json
import os
import subprocess
import sys
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest.mock import patch

SCRIPTS = Path(__file__).resolve().parents[1] / "agent_config/skills-metamate/phabricator-diff-watch/scripts"
sys.path.insert(0, str(SCRIPTS))
dw = importlib.import_module("diff_watch")
early = importlib.import_module("pending_ci")
sys.path.pop(0)

SESSION = "0d9e3a11-7217-4978-95d2-2f5577ece8d2"
OTHER = "0d9e3a11-099a-4a52-aae5-7b8a50b03427"
NODE = "watch.test"


def row(diff, *, pending=0, failed=0, version="7", status="Unpublished"):
    return {
        "diff": diff,
        "version": {"number": version, "is_latest": True},
        "describe": {"number": diff, "status": status, "author": "me", "is_author": True},
        "ci_status": {
            "diff": diff,
            "version": version,
            "pending": str(pending),
            "failed": str(failed),
            "overall_status": "FAILED" if failed else "IN_PROGRESS" if pending else "OKAY",
        },
        "comments": [],
        "comments_truncated": False,
    }


class WatchTest(unittest.TestCase):
    def setUp(self):
        self.tmp = self.enterContext(tempfile.TemporaryDirectory())
        self.enterContext(patch.dict(os.environ, HOME=self.tmp, AGENTCLOUD_SESSION_ID=SESSION))
        self.enterContext(patch("socket.getfqdn", return_value=NODE))
        self.enterContext(patch("subprocess.run", side_effect=self.run_command))
        self.clock = 1_000_000
        self.enterContext(patch("time.time", side_effect=lambda: self.clock))
        self.records = {SESSION: {}, OTHER: {}}
        self.next_key = 100
        self.states = {"D1": row("D1"), "D2": row("D2")}
        self.error = None
        self.reads = []
        self.out = self.enterContext(redirect_stdout(io.StringIO()))

    def run_command(self, args, **kwargs):
        if args[0] == "agentcloudctl":
            records = self.records[args[3]]
            if args[1] == "subscriptions":
                result = [{"id": k, "spec": v} for k, v in records.items()]
            elif args[1] == "subscribe":
                spec = json.loads(args[-1])
                if spec not in records.values():
                    self.next_key += 1
                    records[self.next_key] = spec
                result = next(k for k, v in records.items() if v == spec)
            elif args[1] == "unsubscribe":
                del records[int(args[-1])]
                result = None
            else:
                self.fail(args)
        else:
            diffs = next(a.split("=")[1].split(",") for a in args if a.startswith("--numbers="))
            if len(diffs) > 25:
                self.fail("Meta CLI rejects over 25 diffs in a batch")
            self.reads.append(diffs)
            if self.error:
                return subprocess.CompletedProcess(args, 1, "", self.error)
            result = [self.states[d] for d in diffs]
        return subprocess.CompletedProcess(args, 0, json.dumps(result), "")

    def run_watch(self, *args, session=SESSION):
        self.assertEqual(dw.main(["--session", session, *args]), 0, self.out.getvalue())

    def matches(self, diff, event, source="ci"):
        return [
            s
            for s in self.records[SESSION].values()
            if s["kind"]["kind"] == "events"
            and s["kind"]["filter"]["entity"] == diff
            and source in s["kind"]["filter"]["sources"]
            and event in s["kind"]["filter"]["event_types"]
            and s["deliver"]["target"] == "llm"
        ]

    def alarms(self):
        return [k for k, v in self.records[SESSION].items() if v["kind"]["kind"] == "cron"]

    def fire(self):
        self.assertEqual(len(self.alarms()), 1)
        output = io.StringIO()
        with redirect_stdout(output):
            early.tick(SESSION, self.alarms()[0])
        return output.getvalue()

    def test_idle_stack_is_node_free_scoped_and_idempotent(self):
        self.run_watch("subscribe", "1", "D1", "d2")
        self.run_watch("subscribe", "D2")
        self.assertEqual(len(self.records[SESSION]), 2)
        self.assertFalse(self.alarms())
        for event in [
            "session.in_progress",
            "session.finished_all_good",
            "session.finished_with_bypassable_blocking_issues",
        ]:
            self.assertEqual(len(self.matches("D1", event)), 1)
            self.assertFalse(self.matches("D11", event))
        for event in [
            "diff.comment",
            "diff.comment_reply",
            "diff.review_signal",
            "diff.commit",
            "diff.abandoned",
        ]:
            self.assertEqual(len(self.matches("D2", event, "phabricator")), 1)
        self.assertFalse(self.matches("D1", "diff.update", "phabricator"))
        self.assertEqual(dw.parse_diff(" D123 "), "D123")
        for value in ["-1", "D0", "d1,D2", "T123", "D123;echo"]:
            with self.assertRaises(dw.DiffWatchError):
                dw.parse_diff(value)

    def test_start_event_before_checks_exist_is_bounded(self):
        for d in self.states:
            self.states[d]["ci_status"]["overall_status"] = "IN_PROGRESS"
        self.run_watch("subscribe", "D1", "D2")
        self.assertFalse(self.fire())
        self.states["D2"] = row("D2", pending=1, failed=1)
        self.assertIn("D2", self.fire())
        self.reads.clear()
        self.assertFalse(self.fire())
        self.assertEqual(self.reads, [["D2"]])
        self.states["D2"] = row("D2", version="8", pending=2)
        self.assertFalse(self.fire())
        self.assertFalse(self.alarms())

    def test_real_failure_then_retry_before_terminal_event(self):
        self.states["D1"] = row("D1", pending=2)
        self.run_watch("subscribe", "D1", "D2")
        self.assertFalse(self.fire())
        self.states["D1"] = row("D1", pending=1, failed=1)
        self.assertIn("D1", self.fire())
        self.assertFalse(self.fire())
        self.states["D1"] = row("D1", pending=2)
        self.assertFalse(self.fire())
        self.states["D1"] = row("D1", pending=1, failed=1)
        self.assertIn("D1", self.fire())
        self.states["D1"] = row("D1")
        self.assertFalse(self.fire())
        self.assertFalse(self.alarms())
        self.assertFalse(early.exists(SESSION))
        self.assertTrue(self.matches("D1", "session.finished_all_good"))

    def test_many_diffs_share_a_check_and_idle_diffs_leave_it(self):
        self.states = {f"D{i}": row(f"D{i}", pending=2) for i in range(1, 39)}
        self.run_watch("subscribe", *list(self.states)[:26])
        self.run_watch("subscribe", *list(self.states)[24:])
        self.states["D31"] = row("D31", pending=1, failed=1)
        self.states["D9"] = row("D9")
        self.reads.clear()
        self.assertIn("D31", self.fire())
        self.assertCountEqual(sum(self.reads, []), self.states.keys())
        self.assertLess(len(self.reads), 4)
        self.reads.clear()
        self.assertFalse(self.fire())
        self.assertNotIn("D9", sum(self.reads, []))
        self.run_watch("unsubscribe", "--all")
        self.assertFalse(self.records[SESSION])

    def test_transient_does_not_erase_baseline_and_outage_warns_once(self):
        self.states["D1"] = row("D1", pending=2)
        self.run_watch("subscribe", "D1")
        self.error = "TServiceRouterException: (CONNECT_UNKNOWN) Connection refused"
        self.assertFalse(self.fire())
        self.error = None
        self.states["D1"] = row("D1", pending=1, failed=1)
        self.assertIn("D1", self.fire())
        self.error = "TServiceRouterException: (CONNECT_UNKNOWN) Connection refused"
        self.assertEqual(sum(bool(self.fire()) for _ in range(6)), 1)
        self.clock += early.WINDOW
        self.assertFalse(self.fire())
        self.assertFalse(self.alarms())
        self.assertTrue(self.matches("D1", "session.finished_all_good"))

    def test_denial_stops_reads_and_alerts_before_self_removal(self):
        self.states["D1"] = row("D1", pending=1)
        self.run_watch("subscribe", "D1")
        self.error = "AGENT_ROLE_ACCESS"
        self.assertIn("denied", self.fire())
        self.reads.clear()
        self.assertFalse(self.fire())
        self.assertEqual(self.reads, [])
        self.assertFalse(self.alarms())
        self.assertTrue(self.matches("D1", "session.finished_all_good"))

    def test_new_version_gets_own_window_but_same_version_does_not_extend(self):
        self.states = {d: row(d, pending=1) for d in self.states}
        self.run_watch("subscribe", "D1", "D2")
        self.clock += early.WINDOW - 1
        self.states["D2"] = row("D2", pending=1, version="8")
        self.run_watch("subscribe", "D1", "D2")
        self.clock += 2
        self.reads.clear()
        self.assertFalse(self.fire())
        self.assertEqual(self.reads, [["D2"]])
        self.clock += early.WINDOW
        self.assertFalse(self.fire())
        self.assertFalse(self.alarms())

    def test_prune_only_our_finished_watches(self):
        self.records[SESSION][5] = {
            "kind": {"kind": "events", "filter": {"entity": "D1"}},
            "deliver": {"target": "llm"},
        }
        self.run_watch("subscribe", "D1", "D2")
        self.run_watch("subscribe", "D2", session=OTHER)
        self.assertEqual(len(self.records[SESSION]), 2)
        self.states["D2"] = row("D2", status="Committed")
        self.run_watch("prune")
        self.assertEqual(list(self.records[SESSION]), [5])
        self.assertEqual(len(self.records[OTHER]), 1)

    def test_partial_watch_is_supplemented_without_duplicate_end_events(self):
        self.records[SESSION][4] = {
            "kind": {
                "kind": "events",
                "filter": {
                    "entity": "D1",
                    "sources": ["ci", "phabricator"],
                    "event_types": [*dw.CI_END, "diff.comment", "diff.comment_reply", "diff.review_signal"],
                },
            },
            "deliver": {"target": "llm"},
        }
        self.run_watch("subscribe", "D1")
        self.run_watch("subscribe", "D1")
        for event in ["session.in_progress", "session.finished_all_good"]:
            self.assertEqual(len(self.matches("D1", event)), 1)
        self.assertEqual(len(self.matches("D1", "diff.review_signal", "phabricator")), 1)
        self.assertEqual(len(self.matches("D1", "diff.abandoned", "phabricator")), 1)
        self.run_watch("unsubscribe", "D1")
        self.assertEqual(list(self.records[SESSION]), [4])

    def test_refuses_a_second_node_with_invisible_local_state(self):
        early.update(SESSION, {"D1": ("7", 0)}, NODE)
        with self.assertRaisesRegex(RuntimeError, NODE):
            early.update(SESSION, {"D2": ("7", 0)}, "other.test")
        with early.locked(SESSION) as active:
            self.assertEqual(list(active), ["D1"])

    def test_baseline_surfaces_unresolved_feedback_and_failures(self):
        self.states["D1"] = row("D1", failed=2)
        self.states["D1"]["comments"] = [
            {"author": "me"},
            {"author": "reviewer"},
            {"author": "ai_diff_reviewer"},
        ]
        self.run_watch("subscribe", "D1")
        self.assertIn("2 failed", self.out.getvalue())
        self.assertIn("2 unresolved", self.out.getvalue())
        self.assertFalse(self.alarms())
        self.states["D1"]["comments_truncated"] = True
        with self.assertRaises(dw.DiffWatchError):
            dw.baseline(["D1"])


if __name__ == "__main__":
    unittest.main()
