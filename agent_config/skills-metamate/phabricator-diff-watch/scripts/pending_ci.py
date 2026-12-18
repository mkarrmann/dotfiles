#!/usr/bin/env python3
"""Temporary mid-run checks. Native events own completion, reviews and subsequent versions."""

from __future__ import annotations

import fcntl
import hashlib
import json
import os
import re
import shlex
import subprocess
import sys
import time
from collections.abc import Iterator
from contextlib import contextmanager
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Any

# Neither a lost completion event nor a persistently pending CI signal should
# create an indefinite timer. A new version gets its own window.
WINDOW = 4 * 60 * 60
BATCH = 25


@dataclass
class Pending:
    version: str
    failed: int
    until: int
    errors: int = 0
    starting: int = 0


def directory(session: str) -> Path:
    if not re.fullmatch(r"[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}", session):
        raise ValueError("invalid session id")
    return Path.home() / ".cache" / "metamate-diff-watch" / session


def exists(session: str) -> bool:
    return (directory(session) / "active.json").is_file()


@contextmanager
def locked(session: str) -> Iterator[dict[str, Pending]]:
    root = directory(session)
    root.mkdir(mode=0o700, parents=True, exist_ok=True)
    with (root / "lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        path = root / "active.json"
        active = {d: Pending(**v) for d, v in json.loads(path.read_text()).items()} if path.exists() else {}
        yield active
        if active:
            tmp = path.with_suffix(".tmp")
            tmp.write_text(json.dumps({d: asdict(v) for d, v in active.items()}))
            tmp.replace(path)
        else:
            path.unlink(missing_ok=True)


def check_spec(session: str, node: str) -> dict[str, Any]:
    offset = int(hashlib.sha256(session.encode()).hexdigest()[:8], 16) % 300
    # Never depend on this skill's temporary directory outliving the model turn.
    script = directory(session) / "pending_ci.py"
    return {
        "kind": {"kind": "cron", "tz": "UTC", "expr": f"{offset % 60} {offset // 60}/5 * * * *"},
        "deliver": {
            "target": "bash",
            "node_id": node,
            "timeout_ms": 150_000,
            "command": shlex.join(["python3", "-I", str(script), session]),
        },
    }


def control(session: str, verb: str, *args: str) -> str:
    result = subprocess.run(
        ["agentcloudctl", verb, "-s", session, *args], text=True, capture_output=True, timeout=30
    )
    if result.returncode:
        raise RuntimeError(f"agentcloudctl {verb}: {result.stderr.strip()[:400]}")
    return result.stdout


def check_ids(session: str, node: str) -> list[int]:
    records = json.loads(control(session, "subscriptions"))
    expected = check_spec(session, node)
    ids = []
    for record in records:
        spec = record["spec"]
        if spec["kind"]["kind"] != "cron" or spec["deliver"].get("command") != expected["deliver"]["command"]:
            continue
        bound = spec["deliver"].get("node_id")
        if bound != node:
            raise RuntimeError(
                f"Run the watch on {bound}, not {node}: the pending diff list is local to that node"
            )
        ids.append(int(record["id"]))
    return ids


def update(session: str, states: dict[str, tuple[str, int] | None], node: str) -> int:
    now = int(time.time())
    with locked(session) as active:
        for diff, state in states.items():
            if state is None:
                active.pop(diff, None)
                continue
            version, failed = state
            previous = active.get(diff)
            until = previous.until if previous and previous.version == version else now + WINDOW
            if until <= now:
                active.pop(diff, None)
            elif previous and previous.version == version:
                previous.failed = failed
                previous.errors = 0
            else:
                active[diff] = Pending(version, failed, until)
        if active:
            # Hooks may run after the catalog's temporary copy of the skill is gone.
            script = directory(session) / "pending_ci.py"
            tmp = script.with_suffix(".tmp")
            tmp.write_bytes(Path(__file__).read_bytes())
            tmp.replace(script)
            spec = check_spec(session, node)
            existing = check_ids(session, node)
            if existing:
                if len(existing) != 1:
                    raise RuntimeError("multiple early CI checks; inspect session subscriptions")
                return len(active)
            key = control(session, "subscribe", "--spec", json.dumps(spec)).strip().removeprefix("sub-")
            if int(key) not in check_ids(session, node):
                raise RuntimeError("early CI check not installed; event subscriptions still active")
        else:
            for sub in check_ids(session, node):
                control(session, "unsubscribe", "--id", str(sub))
        return len(active)


def fetch(diffs: list[str]) -> dict[str, dict[str, Any]]:
    # A batch read, *not* a Signals --watch with a list selector. ci-status
    # alone can report the last published version rather than the latest draft.
    result = subprocess.run(
        [
            "meta",
            "phabricator.diff",
            "batch-get",
            "--numbers=" + ",".join(diffs),
            "--include=ci-status",
            "--version-spec=LATEST_INCLUDING_DRAFTS",
            "-o",
            "json",
        ],
        text=True,
        capture_output=True,
        timeout=25,
    )
    if result.returncode:
        # Never turn a policy refusal into a retry.
        if any(
            s in (result.stderr + result.stdout).lower()
            for s in (
                "permission denied",
                "access denied",
                "agent_role_access",
                "not authorized",
                "zones blocked",
            )
        ):
            raise PermissionError("CI lookup denied")
        raise RuntimeError("CI lookup failed")
    rows = json.loads(result.stdout)
    if not isinstance(rows, list) or len(rows) != len(diffs) or {r["diff"] for r in rows} != set(diffs):
        raise ValueError("incomplete CI response")
    return {
        r["diff"]: r["ci_status"]
        for r in rows
        if r["version"]["is_latest"] and r["ci_status"]["diff"] == r["diff"]
    }


def check(active: dict[str, Pending], now: int) -> list[str]:
    notices = []
    for diff, previous in list(active.items()):
        if previous.until <= now:
            del active[diff]
    diffs = sorted(active)
    # A step may exhaust its timeout. Don't let the session's 150s hook
    # budget expire before we can save progress or remove the subscription.
    deadline = time.monotonic() + 90
    for i in range(0, len(diffs), BATCH):
        if time.monotonic() >= deadline:
            break
        batch = diffs[i : i + BATCH]
        try:
            rows = fetch(batch)
        except PermissionError:
            for diff in batch:
                del active[diff]
            notices.append(
                f"CI read denied for {', '.join(batch)}. Stopped early checks; native events remain active."
            )
            continue
        except (OSError, ValueError, KeyError, TypeError, RuntimeError, subprocess.TimeoutExpired):
            rows = {}
        for diff in batch:
            previous = active[diff]
            try:
                row = rows[diff]
                failed, pending = int(row["failed"]), int(row["pending"])
                if not row["overall_status"] or not row["version"]:
                    raise ValueError("incomplete CI status")
            except (ValueError, KeyError, TypeError):
                previous.errors += 1
                if previous.errors == 3:
                    notices.append(
                        f"{diff}: three failed CI reads; check CI and watcher health. Events remain active."
                    )
                continue
            previous.errors = 0
            if str(row["version"]) != previous.version:
                del active[diff]
                continue
            # CI can say IN_PROGRESS with zero checks just after submit, or
            # forever for a metadata-only version. Allow two ticks for startup.
            previous.starting = previous.starting + 1 if not pending else 0
            if not pending and (row["overall_status"] != "IN_PROGRESS" or previous.starting >= 2):
                del active[diff]
                continue
            if failed > previous.failed:
                notices.append(
                    f"{diff} v{previous.version}: {failed} failed with {pending} pending. Investigate now."
                )
            previous.failed = failed
    return notices


def tick(session: str, sub: int) -> None:
    with locked(session) as active:
        notices = check(active, int(time.time()))
        if not active and not notices:
            # Removal discards stdout, so a final notice leaves the hook one
            # empty tick to remove itself. CI completion comes independently.
            control(session, "unsubscribe", "--id", str(sub))
    if notices:
        print("phabricator-diff-watch: " + "\n".join(notices))


if __name__ == "__main__":
    try:
        session = sys.argv[1]
        event = json.load(sys.stdin)
        if session != os.environ.get("AGENTCLOUD_SESSION_ID") or event["kind"] != "cron":
            raise ValueError("not this session's cron hook")
        tick(session, int(event["subscription"]))
    except Exception as exc:
        print(
            f"phabricator-diff-watch: {type(exc).__name__} running early CI check; inspect the watch",
            file=sys.stderr,
        )
        sys.exit(2)
