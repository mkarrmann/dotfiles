"""Exercise the temporary CI check against an isolated session and CI responses."""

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
early = importlib.import_module("pending_ci")
sys.path.pop(0)


def row(diff, pending=0, failed=0, total=4, version="7"):
    return {
        "diff": diff,
        "version": {"number": version, "is_latest": True},
        "describe": {"number": diff, "is_author": True, "is_closed": False},
        "ci_status": {
            "diff": diff,
            "version": version,
            "pending": str(pending),
            "failed": str(failed),
            "total_signals": str(total),
        },
    }


class EarlyTest(unittest.TestCase):
    def setUp(self):
        home = self.enterContext(tempfile.TemporaryDirectory())
        self.enterContext(
            patch.dict(os.environ, HOME=home, AGENTCLOUD_SESSION_ID="12345678-1234-1234-1234-123456789abc")
        )
        self.enterContext(patch("socket.getfqdn", return_value="test.node"))
        self.enterContext(patch("subprocess.run", side_effect=self.command))
        self.now = 100000
        self.enterContext(patch("time.time", side_effect=lambda: self.now))
        self.states = {"D1": row("D1", pending=1), "D2": row("D2")}
        self.manual = {"D1", "D2"}
        self.hooks = {}
        self.error = None
        self.reads = []

    def command(self, args, **kwargs):
        if args[0] == "meta":
            diffs = next(a.split("=")[1].split(",") for a in args if a.startswith("--numbers="))
            self.assertLessEqual(len(diffs), 25)
            self.reads.extend(diffs)
            if self.error:
                return subprocess.CompletedProcess(args, 1, "", self.error)
            result = [self.states[d] for d in diffs]
        elif args[1] == "subscriptions":
            result = [
                {
                    "id": i,
                    "spec": {
                        "kind": {"kind": "events", "filter": {"entity": d}},
                        "deliver": {"target": "llm", "message": early.MARKER},
                    },
                }
                for i, d in enumerate(self.manual)
            ]
            result += [{"id": k, "spec": v} for k, v in self.hooks.items()]
        elif args[1] == "subscribe":
            result = 100 + len(self.hooks)
            self.hooks[result] = json.loads(args[-1])
        elif args[1] == "unsubscribe":
            del self.hooks[int(args[-1])]
            result = None
        else:
            self.fail(args)
        return subprocess.CompletedProcess(args, 0, json.dumps(result), "")

    def run_check(self, *diffs):
        if not diffs:
            self.assertEqual(len(self.hooks), 1)
        out = io.StringIO()
        with redirect_stdout(out), patch("sys.stdin", io.StringIO('{"kind":"cron","subscription":100}')):
            early.main(list(diffs) or ["--tick"])
        return out.getvalue()

    def test_no_manual_subscription_no_work(self):
        self.manual.clear()
        with self.assertRaises(ValueError):
            self.run_check("D1")
        self.assertFalse(self.hooks)
        self.assertFalse(self.reads)

    def test_completed_diff_never_polls(self):
        self.run_check("D2")
        self.assertFalse(self.hooks)

    def test_mid_run_failure_retry_and_completion(self):
        self.run_check("D1", "D2")
        self.reads.clear()
        self.assertFalse(self.run_check())
        self.assertEqual(self.reads, ["D1"])
        self.states["D1"] = row("D1", failed=1, pending=1)
        self.assertIn("D1", self.run_check())
        self.assertFalse(self.run_check())
        self.states["D1"] = row("D1", pending=2)
        self.assertFalse(self.run_check())
        self.states["D1"] = row("D1", failed=1, pending=1)
        self.assertIn("D1", self.run_check())
        self.states["D1"] = row("D1")
        self.assertFalse(self.run_check())
        self.assertFalse(self.hooks)

    def test_no_ci_alert_once_even_if_subscribed_again(self):
        self.states["D1"] = row("D1", total=0)
        self.run_check("D1")
        self.now += 1799
        self.run_check("D1")
        self.assertFalse(self.run_check())
        self.now += 1
        self.assertIn("no CI signals", self.run_check())
        # A hook removed while delivering loses stdout, so cleanup is next tick.
        self.reads.clear()
        self.assertFalse(self.run_check())
        self.assertFalse(self.reads)
        self.assertFalse(self.hooks)

    def test_new_version_owns_its_deadline(self):
        self.run_check("D1")
        self.now += early.WINDOW - 10
        self.states["D1"] = row("D1", pending=1, version="8")
        self.run_check("D1")
        self.now += 20
        self.assertFalse(self.run_check())
        self.assertTrue(self.hooks)
        self.now += early.WINDOW
        self.assertFalse(self.run_check())
        self.assertFalse(self.hooks)

    def test_stack_batches_and_handoff(self):
        self.states = {f"D{i}": row(f"D{i}", pending=1) for i in range(1, 39)}
        self.manual = set(self.states)
        self.run_check(*self.states)
        self.run_check("D1")
        self.manual.remove("D1")
        self.reads.clear()
        self.assertFalse(self.run_check())
        self.assertCountEqual(self.reads, self.manual)
        self.manual.clear()
        self.assertFalse(self.run_check())
        self.assertFalse(self.hooks)

    def test_read_failure_is_not_success(self):
        self.run_check("D1")
        self.error = "Connection refused"
        self.assertFalse(self.run_check())
        self.error = None
        self.states["D1"] = row("D1", pending=1, failed=1)
        self.assertIn("D1", self.run_check())
        self.error = "Connection refused"
        self.assertEqual(sum(bool(self.run_check()) for _ in range(6)), 1)
        self.error = "AGENT_ROLE_ACCESS"
        self.assertIn("denied", self.run_check())
        self.reads.clear()
        self.assertFalse(self.run_check())
        self.assertFalse(self.reads)
        self.assertFalse(self.hooks)

    def test_same_session_other_node(self):
        self.run_check("D1")
        with patch("socket.getfqdn", return_value="other.node"), self.assertRaisesRegex(
            RuntimeError, "test.node"
        ):
            self.run_check("D1")
        self.assertEqual(len(self.hooks), 1)
