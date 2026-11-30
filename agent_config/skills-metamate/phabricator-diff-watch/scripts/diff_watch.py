#!/usr/bin/env python3
"""Watch Phabricator diffs for the calling Metamate 3 session with Signals.

Each diff gets two Signals subscriptions whose wakes this session runs on its
node: one over the newest version's CI (`phabricator.diff ci-status`) and one
over its unresolved review comments from people and AI Diff Review
(`phabricator.diff comments --signals=adr`, which leaves lint out: lint already
fails CI). Names are fixed per session and diff, so subscribing again is a
no-op, and status, unsubscribe and prune find them without any local state.

  diff_watch.py subscribe D1 [D2 ...]
  diff_watch.py status
  diff_watch.py unsubscribe D1 [D2 ...] | --all
  diff_watch.py prune          # unsubscribe diffs that landed or were abandoned

The session comes from $AGENTCLOUD_SESSION_ID; a sub-agent passes its parent's
with --session.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
from collections.abc import Iterable, Sequence
from dataclasses import dataclass
from typing import Literal

STORE = "--store=registry"
TERMINAL_STATUSES = frozenset({"Committed", "Abandoned", "Closed"})
COVERAGE_GAP = (
    "No periodic check reaches these watches: they re-read only when a Phabricator, CI or land event "
    "reaches you. A CI failure surfaces when its CI run ends, not when the failing signal posts; an AI "
    "finding or comment surfaces with the next event on any of your diffs."
)

Kind = Literal["ci", "comments"]
KINDS: tuple[Kind, ...] = ("ci", "comments")


class DiffWatchError(Exception):
    pass


def parse_diff(text: str) -> str:
    match = re.fullmatch(r"[Dd]?(\d+)", text.strip())
    if match is None:
        raise DiffWatchError(f"not a diff number: {text!r}")
    return f"D{match.group(1)}"


def name_prefix(session: str) -> str:
    return f"dw-{session[:8].lower()}-"


def watch_name(session: str, diff: str, kind: Kind) -> str:
    return f"{name_prefix(session)}{diff.lower()}-{kind}"


def diff_of_name(session: str, name: str) -> str | None:
    match = re.fullmatch(re.escape(name_prefix(session)) + r"d(\d+)-(?:ci|comments)", name)
    return f"D{match.group(1)}" if match else None


@dataclass(frozen=True)
class Reader:
    """The read a watch's wake runs, and the fields of its output that wake it."""

    action: str
    flags: tuple[str, ...]
    identity: str
    columns: str


def reader(diff: str, kind: Kind) -> Reader:
    if kind == "ci":
        return Reader("ci-status", (f"--numbers={diff}",), "[].diff", "[].overall_status,[].failed,[].version")
    flags = (
        f"--number={diff}",
        "--latest-version",
        "--skip-author",
        "--unresolved-only",
        "--no-suggestions",
        "--signals=adr",
        "--no-limit",
        "--columns=id",
    )
    return Reader("comments", flags, "[].id", "[].id")


def meta(args: Sequence[str], timeout: int = 180) -> object:
    """Run `meta` with JSON output (before any `--` that passes flags on to a reader)."""
    split = list(args).index("--") if "--" in args else len(args)
    argv = [os.environ.get("META_CLI", "meta"), *args[:split], "-o", "json", *args[split:]]
    proc = subprocess.run(argv, capture_output=True, text=True, timeout=timeout)
    if proc.returncode != 0:
        detail = (proc.stderr.strip() or proc.stdout.strip()).splitlines()
        raise DiffWatchError(f"meta {' '.join(args[:2])}: {detail[-1] if detail else f'exit {proc.returncode}'}")
    return json.loads(proc.stdout) if proc.stdout.strip() else None


@dataclass(frozen=True)
class CiState:
    version: str
    overall_status: str
    failed: int
    pending: int

    def describe(self) -> str:
        detail = f", {self.failed} failed" if self.failed else ""
        detail += f", {self.pending} pending" if self.pending else ""
        return f"CI {self.overall_status}{detail} on version {self.version}"


def ci_state(row: object) -> CiState:
    if not isinstance(row, dict):
        raise DiffWatchError(f"unexpected ci-status row: {row!r}")
    return CiState(
        version=str(row.get("version", "?")),
        overall_status=str(row.get("overall_status", "UNKNOWN")),
        failed=int(row.get("failed") or 0),
        pending=int(row.get("pending") or 0),
    )


def read_ci(diff: str) -> CiState:
    rows = meta(["phabricator.diff", "ci-status", f"--numbers={diff}"])
    if not isinstance(rows, list) or not rows:
        raise DiffWatchError(f"{diff}: ci-status returned no row")
    return ci_state(rows[0])


def read_open_comments(diff: str) -> int:
    rows = meta(["phabricator.diff", "comments", *reader(diff, "comments").flags])
    return len(rows) if isinstance(rows, list) else 0


def read_status(diff: str) -> str:
    row = meta(["phabricator.diff", "describe", f"--number={diff}", "--columns=status"])
    return str(row.get("status", "?")) if isinstance(row, dict) else "?"


def create(session: str, diff: str, kind: Kind) -> dict[str, object]:
    read = reader(diff, kind)
    report = meta(
        [
            "signals.subscription",
            "create",
            f"--name={watch_name(session, diff, kind)}",
            f"--deliver-to=session:{session}",
            STORE,
            f"--watch=phabricator.diff {read.action}",
            f"--identity={read.identity}",
            f"--columns={read.columns}",
            "--",
            *read.flags,
        ]
    )
    if not isinstance(report, dict):
        raise DiffWatchError(f"{diff} {kind}: create printed no report")
    return report


def our_watches(session: str, listed: object) -> dict[str, list[tuple[str, str]]]:
    """This session's watches in a `signals.subscription list` reply: diff -> [(name, id)]."""
    found: dict[str, list[tuple[str, str]]] = {}
    for row in listed if isinstance(listed, list) else []:
        if not isinstance(row, dict):
            continue
        name = str(row.get("name", ""))
        diff = diff_of_name(session, name)
        if diff is not None:
            found.setdefault(diff, []).append((name, str(row.get("id", name))))
    return found


def list_watches(session: str) -> dict[str, list[tuple[str, str]]]:
    return our_watches(session, meta(["signals.subscription", "list", STORE]))


def terminal(statuses: dict[str, str]) -> list[str]:
    return sorted(diff for diff, status in statuses.items() if status in TERMINAL_STATUSES)


def delete(names: Iterable[str]) -> list[str]:
    errors = []
    for name in names:
        try:
            meta(["signals.subscription", "delete", f"--subscription={name}", STORE])
        except DiffWatchError as e:
            errors.append(str(e))
    return errors


def lacks_periodic_check(report: dict[str, object]) -> bool:
    """Whether `create` said no periodic check reads the watch, so it hears events only."""
    note = report.get("periodic_check")
    return isinstance(note, str) and "one-shot timer" in note


def subscribe(session: str, diffs: Sequence[str]) -> int:
    existing = {name: sub_id for entries in list_watches(session).values() for name, sub_id in entries}
    failures = 0
    events_only = False
    for diff in diffs:
        try:
            status = read_status(diff)
            if status in TERMINAL_STATUSES:
                print(f"{diff}: {status}; not watched")
                continue
            ci = read_ci(diff)
            comments = read_open_comments(diff)
            ids: dict[Kind, str] = {}
            for kind in KINDS:
                name = watch_name(session, diff, kind)
                if name in existing:
                    ids[kind] = f"{existing[name]} (already)"
                    continue
                report = create(session, diff, kind)
                ids[kind] = str(report.get("id"))
                events_only = events_only or lacks_periodic_check(report)
        except DiffWatchError as e:
            print(f"{diff}: FAILED: {e}")
            failures += 1
            continue
        print(f"{diff} ({status}): {ci.describe()}; {comments} unresolved comment(s) or AI finding(s) now")
        print(f"  watching: {', '.join(f'{kind} {ids[kind]}' for kind in KINDS)}")
    if events_only:
        print(COVERAGE_GAP)
    print("Existing failures and comments are the baseline and wake nothing: handle them now.")
    return 1 if failures else 0


def status(session: str) -> int:
    watches = list_watches(session)
    if not watches:
        print("no diff watches for this session")
        return 0
    for diff, entries in sorted(watches.items()):
        state = read_status(diff)
        note = "  (finished: run prune)" if state in TERMINAL_STATUSES else ""
        print(f"{diff} ({state}): {', '.join(name for name, _ in entries)}{note}")
    return 0


def unsubscribe(session: str, diffs: Sequence[str], everything: bool) -> int:
    watches = list_watches(session)
    chosen = sorted(watches) if everything else [d for d in diffs if d in watches]
    for diff in diffs:
        if diff not in watches:
            print(f"{diff}: not watched")
    errors = delete(name for diff in chosen for name, _ in watches[diff])
    for diff in chosen:
        print(f"{diff}: unsubscribed ({', '.join(sub_id for _, sub_id in watches[diff])})")
    for error in errors:
        print(f"FAILED: {error}")
    return 1 if errors else 0


def prune(session: str) -> int:
    watches = list_watches(session)
    finished = terminal({diff: read_status(diff) for diff in watches})
    if not finished:
        print("nothing to prune")
        return 0
    return unsubscribe(session, finished, everything=False)


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="diff_watch.py", description=__doc__.split("\n\n")[0])
    parser.add_argument("--session", default=os.environ.get("AGENTCLOUD_SESSION_ID"))
    sub = parser.add_subparsers(dest="command", required=True)
    sub.add_parser("subscribe").add_argument("diffs", nargs="+")
    sub.add_parser("status")
    unsub = sub.add_parser("unsubscribe")
    unsub.add_argument("diffs", nargs="*")
    unsub.add_argument("--all", action="store_true")
    sub.add_parser("prune")
    args = parser.parse_args(argv)
    if not args.session:
        parser.error("no session: run inside a Metamate 3 session ($AGENTCLOUD_SESSION_ID) or pass --session")
    try:
        diffs = [parse_diff(d) for d in getattr(args, "diffs", [])]
        if args.command == "subscribe":
            return subscribe(args.session, diffs)
        if args.command == "status":
            return status(args.session)
        if args.command == "unsubscribe":
            if not diffs and not args.all:
                parser.error("name diffs to unsubscribe, or pass --all")
            return unsubscribe(args.session, diffs, args.all)
        return prune(args.session)
    except DiffWatchError as e:
        print(f"diff_watch.py: {e}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
