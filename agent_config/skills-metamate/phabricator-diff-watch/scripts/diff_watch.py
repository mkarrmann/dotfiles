#!/usr/bin/env python3
"""Watch my diffs in Metamate. One exact event filter per diff; see SKILL.md."""

from __future__ import annotations

import argparse
import json
import os
import re
import socket
import subprocess
import sys
from collections.abc import Sequence
from dataclasses import dataclass
from typing import Any

# The CLI also accepts a session other than the caller's (e.g. a parent). Never
# guess a target, or treat the eight characters in a legacy name as authority.
SESSION = re.compile(r"[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}")
TERMINAL = {"Committed", "Abandoned", "Closed", "Reverted"}
CI_END = [
    "session.finished_all_good",
    "session.finished_with_non_blocking_issues",
    "session.finished_with_bypassable_blocking_issues",
    "session.finished_with_non_bypassable_blocking_issues",
    "session.canceled",
    "session.lost",
]
REVIEW = [
    "diff.comment",
    "diff.comment_reply",
    "diff.comment_unresolved",
    "diff.comment_for_owner",
    "diff.agent_comment_for_owner",
    "diff.review_signal",
    "diff.unified_ai_review_ready",
    "diff.reject",
    "diff.request",
    "diff.accept",
]
# A marker in the delivery spec is ownership metadata, not an instruction.
# Agentcloud delivers the actual event JSON, not this marker.
MARKER = "phabricator-diff-watch/v2"
BATCH = 10
Row = dict[str, Any]


class DiffWatchError(Exception):
    pass


def parse_diff(text: str) -> str:
    match = re.fullmatch(r"[Dd]?([1-9][0-9]{0,18})", text.strip())
    if not match:
        raise DiffWatchError(f"not a diff number: {text!r}")
    return "D" + match[1]


def command(argv: list[str], timeout: int = 90) -> str:
    try:
        result = subprocess.run(argv, capture_output=True, text=True, timeout=timeout)
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise DiffWatchError(f"{' '.join(argv[:2])}: {type(exc).__name__}") from exc
    if result.returncode:
        detail = result.stderr.strip() or result.stdout.strip()
        raise DiffWatchError(f"{' '.join(argv[:2])} exited {result.returncode}: {detail[:500]}")
    return result.stdout


def meta(*args: str) -> Any:
    return json.loads(command([os.environ.get("META_CLI", "meta"), *args, "-o", "json"]))


def ctl(session: str, action: str, *args: str) -> str:
    return command(["agentcloudctl", action, "-s", session, *args])


def subscriptions(session: str) -> dict[int, Row]:
    return {int(row["id"]): row["spec"] for row in json.loads(ctl(session, "subscriptions"))}


def events(diff: str) -> Row:
    return {
        "kind": {
            "kind": "events",
            "filter": {
                "entity": diff,
                "sources": ["phabricator", "ci", "land"],
                "event_types": [
                    *CI_END,
                    *REVIEW,
                    "session.in_progress",
                    "diff.commit",
                    "diff.abandoned",
                    "diff.reverted",
                    "land.failed",
                    "land.canceled",
                ],
            },
        },
        "deliver": {"target": "llm", "message": MARKER},
    }


def owned(spec: Row) -> str | None:
    if spec["deliver"] != {"target": "llm", "message": MARKER}:
        return None
    entity = spec["kind"].get("filter", {}).get("entity", "")
    if re.fullmatch(r"D[1-9][0-9]{0,18}", entity):
        return entity
    return None


def missing(specs: Sequence[Row], diff: str) -> list[str]:
    """Only fill gaps. Never take over or remove a platform or hand-installed watch."""
    needed = events(diff)["kind"]["filter"]["event_types"]
    for spec in specs:
        f = spec["kind"].get("filter", {})
        if (
            spec["kind"]["kind"] != "events"
            or spec["deliver"]["target"] != "llm"
            or f.get("entity") != diff
            or f.get("actors")
            or f.get("fields")
        ):
            continue
        sources = f.get("sources")
        kinds = f.get("event_types")
        needed = [
            event
            for event in needed
            if (kinds and event not in kinds)
            or (
                sources
                and {"diff": "phabricator", "session": "ci", "land": "land"}[event.split(".")[0]] not in sources
            )
        ]
    return needed


def add(session: str, spec: Row) -> int:
    # Identical specs dedupe on the server. Don't guess the outcome of a timeout.
    return int(
        ctl(session, "subscribe", "--spec", json.dumps(spec, separators=(",", ":")))
        .strip()
        .removeprefix("sub-")
    )


def remove(session: str, sub: int) -> None:
    ctl(session, "unsubscribe", "--id", str(sub))


@dataclass(frozen=True)
class State:
    status: str
    version: str
    ci: str
    pending: int
    failed: int
    comments: int

    def running(self) -> bool:
        return self.pending > 0 or self.ci == "IN_PROGRESS"

    def describe(self) -> str:
        return (
            f"{self.status}; CI {self.ci}, {self.failed} failed, {self.pending} pending "
            f"on {self.version}; {self.comments} unresolved comments or AI findings"
        )


def baseline(diffs: Sequence[str]) -> dict[str, State]:
    results: dict[str, State] = {}
    for start in range(0, len(diffs), BATCH):
        batch = diffs[start : start + BATCH]
        rows = meta(
            "phabricator.diff",
            "batch-get",
            "--numbers=" + ",".join(batch),
            "--include=describe,ci-status,comments",
            "--version-spec=LATEST_INCLUDING_DRAFTS",
            "--describe-columns=number,status,author,is_author",
            "--comments-unresolved-only",
            "--comments-signals=adr",
        )
        if not isinstance(rows, list) or len(rows) != len(batch) or {r["diff"] for r in rows} != set(batch):
            raise DiffWatchError(f"incomplete diff lookup for {batch}")
        for row in rows:
            diff = row["diff"]
            info = row["describe"]
            if info["number"] != diff or not info["status"] or row.get("errors"):
                raise DiffWatchError(f"{diff}: cannot verify diff status")
            if info["status"] in TERMINAL:
                results[diff] = State(info["status"], "-", "closed", 0, 0, 0)
                continue
            if not info["is_author"]:
                raise DiffWatchError(f"{diff}: not the author; CI events won't reach this account")
            ci = row["ci_status"]
            if (
                ci["diff"] != diff
                or str(ci["version"]) != str(row["version"]["number"])
                or not row["version"]["is_latest"]
                or not ci["overall_status"]
                or row["comments_truncated"]
            ):
                raise DiffWatchError(f"{diff}: incomplete or stale CI/review read")
            comments = sum(1 for c in row["comments"] if c["author"] != info["author"] and not c.get("deleted"))
            results[diff] = State(
                info["status"],
                str(ci["version"]),
                ci["overall_status"],
                int(ci["pending"]),
                int(ci["failed"]),
                comments,
            )
    return results


def watch(session: str, diffs: Sequence[str], current: dict[int, Row]) -> None:
    # Attach at the live edge, then read again to cover an event during installation.
    states = baseline(diffs)
    added: list[str] = []
    for diff, state in states.items():
        needed = missing(list(current.values()), diff)
        if needed and state.status not in TERMINAL:
            spec = events(diff)
            spec["kind"]["filter"]["event_types"] = needed
            add(session, spec)
            added.append(diff)
    active = subscriptions(session) if added else current
    states.update(baseline(added))
    for diff, state in states.items():
        matches = [key for key, spec in active.items() if owned(spec) == diff]
        if state.status in TERMINAL:
            for key in matches:
                remove(session, key)
            print(f"{diff}: {state.status}; no further watch needed")
        elif needed := missing(list(active.values()), diff):
            raise DiffWatchError(f"{diff}: no verified event subscription for {needed}")
        else:
            print(f"{diff}: {state.describe()}; verified events {matches or 'already covered'}")
    update_pending(session, states)


def update_pending(session: str, states: dict[str, State]) -> None:
    import pending_ci

    if not any(s.running() for s in states.values()) and not pending_ci.exists(session):
        return
    pending = {
        diff: (state.version, state.failed) if state.running() else None for diff, state in states.items()
    }
    node = socket.getfqdn()
    try:
        count = pending_ci.update(session, pending, node)
    except (OSError, ValueError, subprocess.TimeoutExpired, RuntimeError) as exc:
        raise DiffWatchError(
            f"Native events verified, but could not update early CI checks on {node}: {exc}"
        ) from exc
    if count:
        print(f"Early failure checks: {count} running diffs, one temporary check per session on {node}")


def manage(session: str, action: str, diffs: Sequence[str]) -> None:
    current = subscriptions(session)
    ours = {key: diff for key, spec in current.items() if (diff := owned(spec))}
    selected = sorted(set(diffs or ours.values()))
    if action == "status":
        import pending_ci

        checks = [
            spec["deliver"].get("node_id")
            for spec in current.values()
            if spec["kind"]["kind"] == "cron"
            and spec["deliver"].get("command") == pending_ci.check_spec(session, "")["deliver"]["command"]
        ]
        print(f"Temporary early CI check: {', '.join(checks) if checks else 'none'}")
    if action == "subscribe":
        watch(session, selected, current)
        return
    if action == "unsubscribe":
        for key, diff in ours.items():
            if diff in selected:
                remove(session, key)
                print(f"{diff}: removed sub-{key}")
        import pending_ci

        if pending_ci.exists(session):
            pending_ci.update(session, dict.fromkeys(selected), socket.getfqdn())
        return
    states = baseline(selected)
    for diff in selected:
        gaps = missing(list(current.values()), diff)
        keys = [key for key, name in ours.items() if name == diff]
        print(
            f"{diff}: {states[diff].describe()}; "
            + (f"missing {gaps}" if gaps else f"events {keys or 'already covered'}")
        )
    if action == "prune":
        done = [d for d, s in states.items() if s.status in TERMINAL]
        if done:
            manage(session, "unsubscribe", done)


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--session", default=os.environ.get("AGENTCLOUD_SESSION_ID"))
    sub = parser.add_subparsers(dest="command", required=True)
    sub.add_parser("subscribe").add_argument("diffs", nargs="+")
    sub.add_parser("status").add_argument("diffs", nargs="*")
    sub.add_parser("prune")
    unsub = sub.add_parser("unsubscribe")
    unsub.add_argument("diffs", nargs="*")
    unsub.add_argument("--all", action="store_true")
    args = parser.parse_args(argv)
    if not args.session or not SESSION.fullmatch(args.session):
        parser.error("run inside Metamate or give --session=<full session id>")
    try:
        diffs = list(dict.fromkeys(parse_diff(d) for d in getattr(args, "diffs", [])))
        if args.command == "unsubscribe" and bool(diffs) == args.all:
            parser.error("name diffs to unsubscribe, or pass --all")
        manage(args.session, args.command, diffs)
        return 0
    except (
        DiffWatchError,
        OSError,
        ValueError,
        KeyError,
        TypeError,
        RuntimeError,
        subprocess.TimeoutExpired,
    ) as exc:
        print(f"diff_watch.py: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
