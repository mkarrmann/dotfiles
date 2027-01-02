"""Checks for bin/metamate-skills-sync's planning and file selection; no meta CLI calls.

Run with: python3 -m unittest discover -s tests -p test_metamate_skills_sync.py
"""

import importlib.machinery
import importlib.util
import sys
from pathlib import Path
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
_loader = importlib.machinery.SourceFileLoader("metamate_skills_sync", str(ROOT / "bin/metamate-skills-sync"))
_spec = importlib.util.spec_from_loader(_loader.name, _loader)
sync = importlib.util.module_from_spec(_spec)
sys.modules[_loader.name] = sync
_loader.exec_module(sync)


class PlanTest(unittest.TestCase):
    def test_new_changed_unchanged_and_dropped_skills(self):
        state = {
            "same": sync.Entry("same", "h1", "r1"),
            "changed": sync.Entry("mk-changed", "old", "r2"),
            "dropped": sync.Entry("dropped", "h3", "r3"),
        }
        steps = sync.plan(["same", "changed", "new"], {"same": "h1", "changed": "new-hash", "new": "h4"}, state)
        self.assertEqual(
            steps,
            [
                sync.Step("revise", "changed", "mk-changed"),
                sync.Step("create", "new"),
                sync.Step("uninstall", "dropped", "dropped"),
            ],
        )

    def test_up_to_date_plans_nothing(self):
        self.assertEqual(sync.plan(["a"], {"a": "h"}, {"a": sync.Entry("a", "h", "r")}), [])


class AllSkillsTest(unittest.TestCase):
    def test_top_level_and_vendored_skills_by_name(self):
        d = Path(tempfile.mkdtemp())
        for rel in ("mine", "meta-powertools-vendored/vendored"):
            (d / rel).mkdir(parents=True)
            (d / rel / "SKILL.md").write_text("---\nname: x\n---\n")
        (d / "not-a-skill").mkdir()
        self.assertEqual(
            sync.all_skills(d), {"mine": d / "mine", "vendored": d / "meta-powertools-vendored/vendored"}
        )

    def test_a_name_used_twice_stops_the_sync(self):
        d = Path(tempfile.mkdtemp())
        for rel in ("dup", "meta-powertools-vendored/dup"):
            (d / rel).mkdir(parents=True)
            (d / rel / "SKILL.md").write_text("---\nname: x\n---\n")
        with self.assertRaises(SystemExit):
            sync.all_skills(d)


class MetamateSkillsTest(unittest.TestCase):
    def test_skip_list_drops_and_metamate_folder_replaces_by_name(self):
        root = Path(tempfile.mkdtemp())
        for rel in ("skills/shared", "skills/watch", "skills/omnigent-only", "skills-metamate/watch", "skills-metamate/new"):
            (root / rel).mkdir(parents=True)
            (root / rel / "SKILL.md").write_text("---\nname: x\n---\n")
        (root / "skip.list").write_text("# Omnigent tools\nomnigent-only  # its tool is not here\n\n")
        self.assertEqual(
            sync.metamate_skills(root / "skills", root / "skills-metamate", root / "skip.list"),
            {
                "shared": root / "skills/shared",
                "watch": root / "skills-metamate/watch",
                "new": root / "skills-metamate/new",
            },
        )

    def test_without_a_metamate_folder_or_skip_list_every_shared_skill_goes(self):
        root = Path(tempfile.mkdtemp())
        (root / "skills/shared").mkdir(parents=True)
        (root / "skills/shared/SKILL.md").write_text("---\nname: x\n---\n")
        self.assertEqual(
            sync.metamate_skills(root / "skills", root / "absent", root / "absent.list"),
            {"shared": root / "skills/shared"},
        )


class InstructionsTest(unittest.TestCase):
    def test_only_a_leading_frontmatter_block_is_dropped(self):
        body = "# Rules\n\none\n\n---\n\ntwo\n"
        self.assertEqual(sync.without_frontmatter("---\nalwaysApply: true\n---\n\n" + body), body)
        self.assertEqual(sync.without_frontmatter(body), body)

    def test_set_again_only_when_the_text_changed(self):
        import hashlib
        recorded = hashlib.sha256(b"be concise").hexdigest()
        self.assertFalse(sync.instructions_stale("be concise", recorded))
        self.assertTrue(sync.instructions_stale("be concise!", recorded))
        self.assertTrue(sync.instructions_stale("be concise", None))


class FilesTest(unittest.TestCase):
    def test_skill_files_skip_dot_and_cache_dirs_and_name_follows_alias(self):
        d = Path(tempfile.mkdtemp())
        (d / "SKILL.md").write_text("---\nname: show-in-nvim\ndescription: x\n---\nbody\n")
        (d / "scripts").mkdir()
        (d / "scripts" / "run.sh").write_text("echo hi\n")
        (d / ".rumdl_cache").mkdir()
        (d / ".rumdl_cache" / "CACHEDIR.TAG").write_text("x")
        (d / "__pycache__").mkdir()
        (d / "__pycache__" / "m.pyc").write_text("x")
        (d / "scripts" / "tool.py").write_text("print(1)\n")
        (d / "references").mkdir()
        (d / "references" / "notes.md").write_text("x")
        (d / "evals").mkdir()
        (d / "evals" / "cases.yaml").write_text("x")
        files = sync.skill_files(d)
        # Only what the catalog can store: no shell script, no evals.
        self.assertEqual([f["path"] for f in files], ["SKILL.md", "references/notes.md", "scripts/tool.py"])
        renamed = sync.with_name(files, "mk-show-in-nvim")
        self.assertIn("name: mk-show-in-nvim\n", renamed[0]["content"])
        self.assertEqual(renamed[1:], files[1:])


if __name__ == "__main__":
    unittest.main()
