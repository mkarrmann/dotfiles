#!/usr/bin/env python3
"""Check only for early failures and missing CI on manually watched drafts."""

import fcntl
import json
import os
import re
import shlex
import socket
import subprocess
import sys
import time
from dataclasses import asdict, dataclass
from pathlib import Path

MARKER = "phabricator-diff-watch/v2"
STALL = 30 * 60
WINDOW = 4 * 60 * 60
BATCH = 25


@dataclass
class Pending:
    version: str
    failed: int
    since: int
    errors: int = 0


def run(*args: str) -> str:
    result = subprocess.run(args, text=True, capture_output=True, timeout=25)
    if result.returncode:
        error = (result.stderr or result.stdout).strip()
        if re.search(
            r"permission denied|access denied|agent_role_access|not authorized|zones blocked|forbidden",
            error,
            re.I,
        ):
            raise PermissionError(f"{args[0]} {args[1]} denied")
        raise RuntimeError(f"{args[0]} {args[1]}: {error[:300]}")
    return result.stdout


def read_ci(batch: list[str]) -> dict[str, dict]:
    rows = json.loads(
        run(
            "meta",
            "phabricator.diff",
            "batch-get",
            "--numbers=" + ",".join(batch),
            "--version-spec=LATEST_INCLUDING_DRAFTS",
            "--include=describe,ci-status",
            "--describe-columns=number,is_author,is_closed",
            "-o",
            "json",
        )
    )
    if not isinstance(rows, list) or len(rows) != len(batch) or {r["diff"] for r in rows} != set(batch):
        raise ValueError("incomplete diff lookup")
    return {r["diff"]: r for r in rows}


def check(active: dict[str, Pending], requested: set[str], now: int) -> list[str]:
    notices = []
    diffs = sorted(requested or active.keys())
    deadline = time.monotonic() + 90
    for start in range(0, len(diffs), BATCH):
        if time.monotonic() > deadline:
            if requested:
                raise TimeoutError("submit smaller batches")
            break
        batch = diffs[start : start + BATCH]
        try:
            rows = read_ci(batch)
        except PermissionError:
            if requested:
                raise
            for diff in batch:
                del active[diff]
            notices.append(f"CI read denied for {', '.join(batch)}; stopped early checks.")
            continue
        except (OSError, ValueError, KeyError, TypeError, RuntimeError, subprocess.TimeoutExpired):
            if requested:
                raise
            rows = {}
        for diff in batch:
            old = active.get(diff)
            try:
                row = rows[diff]
                info = row["describe"]
                if row.get("errors") or info["number"] != diff:
                    raise ValueError(f"incomplete response for {diff}")
                if info["is_closed"] or not info["is_author"]:
                    active.pop(diff, None)
                    continue
                ci = row["ci_status"]
                version = str(ci["version"])
                if (
                    not row["version"]["is_latest"]
                    or str(row["version"]["number"]) != version
                    or ci["diff"] != diff
                ):
                    raise ValueError(f"stale CI for {diff}")
                failed, pending, total = (int(ci[k]) for k in ("failed", "pending", "total_signals"))
            except (ValueError, TypeError, KeyError):
                if requested or old is None:
                    raise
                old.errors += 1
                if old.errors == 3:
                    notices.append(f"{diff}: three failed CI reads; check CI and watcher health.")
                continue
            if not requested and old and old.version != version:
                del active[diff]
                continue
            since = old.since if old and old.version == version else now
            if not total and now - since >= STALL:
                notices.append(f"{diff} v{version}: no CI signals after 30 minutes; check scheduling.")
            elif pending or not total:
                active[diff] = Pending(version, failed, since)
                if failed and (not old or old.version != version or failed > old.failed):
                    notices.append(
                        f"{diff} v{version}: {failed} failed with {pending} pending. Investigate now."
                    )
                continue
            active.pop(diff, None)
    return notices


def main(args: list[str]) -> None:
    session = os.environ["AGENTCLOUD_SESSION_ID"]
    if not re.fullmatch(r"[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}", session):
        raise ValueError("invalid session id")
    tick = args == ["--tick"]
    if not args or not tick and not all(re.fullmatch(r"D[1-9][0-9]*", d) for d in args):
        raise ValueError("usage: pending_ci.py D123 [D124 ...]")
    root = Path.home() / ".cache" / "metamate-diff-watch" / session
    root.mkdir(mode=0o700, parents=True, exist_ok=True)
    state = root / "active.json"
    script = root / "pending_ci.py"
    command = shlex.join(["python3", "-I", str(script), "--tick"])
    node = socket.getfqdn()
    with (root / "lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        subs = json.loads(run("agentcloudctl", "subscriptions", "-s", session))
        manual = set()
        hook = None
        for record in subs:
            kind, target = record["spec"]["kind"], record["spec"]["deliver"]
            if kind["kind"] == "events" and target == {"target": "llm", "message": MARKER}:
                manual.add(kind["filter"]["entity"])
            if kind["kind"] == "cron" and target.get("command") == command:
                if target["node_id"] != node or hook is not None:
                    raise RuntimeError(f"check the existing early CI hook on {target['node_id']}")
                hook = record["id"]
        if tick and json.load(sys.stdin)["subscription"] != hook:
            return
        requested = set() if tick else set(args)
        if requested - manual:
            raise ValueError(f"no manual fallback subscription for {sorted(requested - manual)}")
        now = int(time.time())
        saved = json.loads(state.read_text()) if state.exists() else {}
        active = {d: Pending(**v) for d, v in saved.items() if d in manual and now - v["since"] < WINDOW}
        notices = check(active, requested, now)
        for message in notices:
            print("phabricator-diff-watch:", message)
        if active:
            if not tick:
                tmp = script.with_suffix(".tmp")
                tmp.write_bytes(Path(__file__).read_bytes())
                tmp.replace(script)
            tmp = state.with_suffix(".tmp")
            tmp.write_text(json.dumps({d: asdict(p) for d, p in active.items()}))
            tmp.replace(state)
            if hook is None:
                spec = {
                    "kind": {"kind": "cron", "tz": "UTC", "expr": f"{int(session[:8], 16) % 60} */5 * * * *"},
                    "deliver": {"target": "bash", "node_id": node, "command": command, "timeout_ms": 150000},
                }
                hook = int(
                    run("agentcloudctl", "subscribe", "-s", session, "--spec", json.dumps(spec))
                    .strip()
                    .removeprefix("sub-")
                )
            if not tick:
                print(f"Early CI: sub-{hook} on {node} for {', '.join(sorted(active))}")
        else:
            state.unlink(missing_ok=True)
            # Removing the running hook discards its stdout. Give a final notice
            # one empty tick to get through before removing the subscription.
            if hook is not None and not (tick and notices):
                run("agentcloudctl", "unsubscribe", "-s", session, "--id", str(hook))


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except (OSError, ValueError, TypeError, KeyError, RuntimeError, subprocess.TimeoutExpired) as exc:
        print(f"phabricator-diff-watch: {exc}", file=sys.stderr)
        sys.exit(2)
