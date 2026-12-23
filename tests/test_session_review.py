"""bin/session-review: finding a session's stacks, and opening one.

The stack and diff logic is tested directly. `open` and `load` run as commands
against real Sapling repos in a sandbox HOME, with agentcloudctl, meta,
nvs-ensure and nvim stubbed (and `sl worktree add`, which needs EdenFS), and
through bin/nvs-control, as the Mac runs them.
"""

import importlib.machinery
import importlib.util
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
SCRIPT = REPO / "bin" / "session-review"

_loader = importlib.machinery.SourceFileLoader("session_review", str(SCRIPT))
_spec = importlib.util.spec_from_loader("session_review", _loader)
sr = importlib.util.module_from_spec(_spec)
sys.modules["session_review"] = sr
_loader.exec_module(sr)

SESSION = "11111111-2222-3333-4444-555555555555"


def commit(node, parent, diff=""):
    return sr.Commit(node, parent, diff, "me", f"title of {node}")


def listing(stacks):
    """Each stack as "D1 D2 D3(on D1)", with * where the base is outdated."""
    return [
        " ".join(
            e.commit.id + (f"(on {e.on}{'*' if e.outdated else ''})" if e.on else "") for e in stack
        )
        for stack in stacks
    ]


class Arrange(unittest.TestCase):
    def test_lists_a_stack_bottom_to_top_with_commits_under_it(self):
        commits = [
            commit("p", "public", "D9"),
            commit("a", "p", "D1"),
            commit("b", "a"),
            commit("c", "b", "D2"),
        ]
        self.assertEqual(listing(sr.arrange(commits, ["c", "a"])), ["D9 D1 b D2"])

    def test_the_stack_with_the_newest_diff_comes_first(self):
        commits = [commit("a", "public", "D1"), commit("x", "public", "D7"), commit("y", "x", "D8")]
        self.assertEqual(listing(sr.arrange(commits, ["y", "a", "x"])), ["D7 D8", "D1"])

    def test_a_fork_lists_the_newest_branch_whole_and_says_what_the_other_is_on(self):
        commits = [
            commit("a", "public", "D1"),
            commit("b", "a", "D2"),
            commit("c", "b", "D3"),
            commit("t", "a", "D4"),
        ]
        self.assertEqual(listing(sr.arrange(commits, ["c", "t", "b", "a"])), ["D1 D2 D3 D4(on D1)"])

    def test_children_left_on_an_old_version_stay_in_the_stack(self):
        # D1 was amended to a2; D2 was not restacked and still sits on a1.
        commits = [
            commit("a1", "public", "D1"),
            commit("a2", "public", "D1"),
            commit("b", "a1", "D2"),
        ]
        stacks = sr.arrange(commits, ["a2", "b"])
        self.assertEqual(listing(stacks), ["D1 D2(on D1*)"])
        self.assertEqual(stacks[0][0].commit.node, "a2")

    def test_a_reorder_with_stale_versions_does_not_loop(self):
        commits = [
            commit("a1", "public", "D1"),
            commit("b1", "a1", "D2"),
            commit("b2", "public", "D2"),
            commit("a2", "b2", "D1"),
        ]
        ids = {e.commit.id for s in sr.arrange(commits, ["a2", "b1"]) for e in s}
        self.assertEqual(ids, {"D1", "D2"})


class ParseDiff(unittest.TestCase):
    TEXT = "\n".join(
        [
            "diff --git a/sp ace.txt b/sp ace.txt",
            "--- a/sp ace.txt\t",
            "+++ b/sp ace.txt\t",
            "@@ -2,0 +3,1 @@",
            "+c",
            "diff --git a/old.txt b/new.txt",
            "rename from old.txt",
            "rename to new.txt",
            "diff --git a/del.txt b/del.txt",
            "deleted file mode 100644",
            "--- a/del.txt",
            "+++ /dev/null",
            "@@ -1,2 +0,0 @@",
            "-1",
            "--- a dashed line",
            "diff --git a/empty b/empty",
            "new file mode 100644",
            "",
        ]
    )

    def test_files_renames_and_counts(self):
        got = [(c.file, c.old_file, c.added, c.removed) for c in sr.parse_diff(self.TEXT)]
        self.assertEqual(
            got,
            [
                ("del.txt", None, 0, 2),
                ("empty", None, 0, 0),
                ("new.txt", "old.txt", 0, 0),
                ("sp ace.txt", None, 1, 0),
            ],
        )

    def test_key_survives_a_move_and_changes_with_the_lines(self):
        diff = "diff --git a/f b/f\nindex 1..2\n--- a/f\n+++ b/f\n@@ -2,0 +3,1 @@\n+c\n"
        moved = diff.replace("-2,0 +3,1", "-80,0 +91,1").replace("1..2", "3..4")
        edited = diff.replace("+c", "+d")
        key, moved_key, edited_key = (sr.parse_diff(d)[0].key for d in (diff, moved, edited))
        self.assertEqual(key, moved_key)
        self.assertNotEqual(key, edited_key)


STUB_SL = """#!/bin/bash
if [[ "$1 $2" == "worktree add" ]]; then cp -r "$PWD" "$3"; exit; fi
{sl} "$@"
"""
STUB = """#!/bin/bash
printf '%s\\n' "$(basename "$0") $*" >> "$HOME/calls"
cat "$HOME/$(basename "$0").out"
"""


@unittest.skipUnless(shutil.which("sl"), "needs Sapling")
class Commands(unittest.TestCase):
    def setUp(self):
        self.home = Path(tempfile.mkdtemp()).resolve()
        self.addCleanup(shutil.rmtree, self.home, True)
        self.root = self.home / "wt" / "review-11111111"
        # Where nvs-control looks first.
        stubs = self.home / "bin"
        stubs.mkdir()
        for name in ("agentcloudctl", "meta", "nvim"):
            (stubs / name).write_text(STUB)
        self.real_sl = shutil.which("sl")
        (stubs / "sl").write_text(STUB_SL.format(sl=self.real_sl))
        # The script runs the nvs-ensure beside it.
        shutil.copy(SCRIPT, self.home / "session-review")
        shutil.copy(SCRIPT.parent / "nvs-control", self.home / "nvs-control")
        (self.home / "nvs-ensure").write_text(STUB)
        for stub in [*stubs.iterdir(), self.home / "nvs-ensure"]:
            stub.chmod(0o755)
        self.env = {
            "HOME": str(self.home),
            "PATH": f"{stubs}:{os.environ['PATH']}",
            "HGUSER": "me",
            "USER": "me",
            "LOGNAME": "me",
        }
        (self.home / "nvs-ensure.out").write_text(f"CCO-wt-review-11111111 7003 {self.root}\n")
        (self.home / "nvim.out").write_text("ok\n")
        self.repo = self.home / "checkout1" / "fbsource"
        self.repo.mkdir(parents=True)
        self.sl("init", "--config", "init.prefer-git=false", ".")
        self.base = self.commit("base", "f.txt", "1\n")
        self.sl("debugmakepublic", "-r", self.base)
        self.a = self.commit("[x] under", "f.txt", "1\n2\n", "D1")
        self.b = self.commit("[x] mine", "g.txt", "g\n", "D2")
        self.c = self.commit("[x] top", "g.txt", "g\nh\n", "D3")

    def sl(self, *args, cwd=None):
        result = subprocess.run(
            [self.real_sl, *args],
            cwd=cwd or self.repo,
            env=self.env,
            capture_output=True,
            text=True,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout

    def commit(self, title, file, text, diff=""):
        (self.repo / file).write_text(text)
        message = title
        if diff:
            url = f"https://phabricator.intern.facebook.com/{diff}"
            message += f"\n\nDifferential Revision: {url}"
        self.sl("commit", "-A", "-m", message)
        return self.sl("log", "-r", ".", "-T", "{node}")

    def session(self, *diffs):
        """diffs: (number, commit, status, repo), oldest first."""
        registry = [
            {"resource_type": "phabricator.diff", "resource_id": d[0], "last_seen_seq": i}
            for i, d in enumerate(diffs)
        ]
        registry.append(
            {"resource_type": "artifacts.artifact", "resource_id": "5", "last_seen_seq": 99}
        )
        (self.home / "agentcloudctl.out").write_text(
            json.dumps({"title": "Fix it", "artifact_registry": registry})
        )
        described = [
            {
                "diff": number,
                "describe": {
                    "number": number,
                    "title": f"title of {number}",
                    "status": status,
                    "author": "me",
                    "commit_hash": node,
                    "repository": repo,
                },
            }
            for number, node, status, repo in diffs
        ]
        (self.home / "meta.out").write_text(json.dumps(described))

    def review(self, *args):
        return subprocess.run(
            [sys.executable, str(self.home / "session-review"), *args],
            env=self.env,
            capture_output=True,
            text=True,
        )

    def test_open_checks_out_the_first_submitted_diff_and_shows_the_stack(self):
        self.session(("D2", self.b, "Unpublished", "FBS"), ("D3", self.c, "Accepted", "FBS"))
        out = self.review("open", "--prefix", "CCO", SESSION)
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertEqual(out.stdout, f"CCO-wt-review-11111111 7003 {self.root}\n")
        calls = (self.home / "calls").read_text().splitlines()
        self.assertIn(f"nvs-ensure --prefix CCO {self.root}", calls)
        payload_file = self.home / ".local/state/session-review" / SESSION / "payload.json"
        self.assertTrue(calls[-1].startswith("nvim --server localhost:7003 "), calls[-1])
        self.assertIn(str(payload_file), calls[-1])

        payload = json.loads(payload_file.read_text())
        self.assertEqual(payload["repo_root"], str(self.root / "fbsource"))
        self.assertEqual(
            [
                (d["diff"], d["title"], d["submitted"], [f["file"] for f in d["files"]])
                for d in payload["diffs"]
            ],
            [
                ("D1", "[x] under", False, ["f.txt"]),
                ("D2", "title of D2", True, ["g.txt"]),
                ("D3", "title of D3", True, ["g.txt"]),
            ],
        )
        at = self.sl("log", "-r", ".", "-T", "{node}", cwd=self.root / "fbsource")
        self.assertEqual(at, self.b)

    def test_load_picks_the_stack_asked_for_and_lists_the_rest(self):
        self.sl("goto", self.base)
        other = self.commit("other", "h.txt", "h\n", "D8")
        self.session(("D3", self.c, "Unpublished", "FBS"), ("D8", other, "Unpublished", "FBS"))
        newest = json.loads(self.review("load", SESSION).stdout)
        self.assertEqual([d["diff"] for d in newest["diffs"]], ["D8"])
        self.assertEqual([(o["diff"], o["count"]) for o in newest["others"]], [("D3", 3)])
        self.assertFalse(newest["others"][0]["newer"])
        asked = json.loads(self.review("load", "--on", "D3", SESSION).stdout)
        self.assertEqual([d["diff"] for d in asked["diffs"]], ["D1", "D2", "D3"])
        self.assertTrue(asked["others"][0]["newer"])

    def test_open_stays_on_the_stack_under_review(self):
        self.sl("goto", self.base)
        other = self.commit("other", "h.txt", "h\n", "D8")
        self.session(("D3", self.c, "Unpublished", "FBS"), ("D8", other, "Unpublished", "FBS"))
        directory = self.home / ".local/state/session-review" / SESSION
        directory.mkdir(parents=True)

        def opened():
            self.assertEqual(self.review("open", SESSION).returncode, 0)
            return json.loads((directory / "payload.json").read_text())["diffs"][-1]["diff"]

        (directory / "state.json").write_text('{"at": "D2"}')
        self.assertEqual(opened(), "D3")
        (directory / "state.json").write_text('{"at": "D7"}')
        self.assertEqual(opened(), "D8", "the newest, once that stack has landed")

    def refused(self, *args):
        out = self.review(*args)
        return out.returncode, out.stderr.splitlines()[-1]

    def test_landed_and_elsewhere_diffs_are_reported_not_opened(self):
        self.session(("D2", self.b, "Committed", "FBS"), ("D3", self.c, "Abandoned", "FBS"))
        self.assertEqual(
            self.refused("open", SESSION),
            (3, "this session's diffs have all landed or been abandoned"),
        )
        self.session(("D5", self.b, "Unpublished", "WWW"))
        self.assertEqual(
            self.refused("open", SESSION),
            (3, "this session's open diffs are in WWW, which session-review cannot check out"),
        )
        self.session(("D2", self.base, "Landing", "FBS"))
        self.assertEqual(
            self.refused("open", SESSION), (3, "this session's open diffs have landed")
        )
        self.assertFalse(self.root.exists())

    def test_the_macs_request_gets_one_line_back(self):
        def request(line):
            return subprocess.run(
                [str(self.home / "nvs-control")],
                input=line + "\n",
                env=self.env,
                capture_output=True,
                text=True,
            ).stdout

        self.session(("D3", self.c, "Unpublished", "FBS"))
        self.assertEqual(
            request(f"review CCO {SESSION}"), f"ok CCO-wt-review-11111111 7003 {self.root}\n"
        )
        self.session(("D3", self.c, "Committed", "FBS"))
        self.assertEqual(
            request(f"review CCO {SESSION}"),
            "none this session's diffs have all landed or been abandoned\n",
        )
        self.assertRegex(request("review CCO $(id)"), r"^err .*not a session id: \$\(id\)\n$")

    def test_nvim_refusing_is_an_error(self):
        self.session(("D3", self.c, "Unpublished", "FBS"))
        (self.home / "nvim.out").write_text("error: boom\n")
        self.assertEqual(self.refused("open", SESSION), (1, "nvim: error: boom"))


if __name__ == "__main__":
    unittest.main()
