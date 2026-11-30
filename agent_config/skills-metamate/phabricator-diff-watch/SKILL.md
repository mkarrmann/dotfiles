---
name: phabricator-diff-watch
description: Use immediately after successfully creating or submitting a Phabricator diff or stack in a Metamate 3 session — the submit is itself the trigger, so arrange notifications in that same turn rather than asking or offering. Also use when asked to watch CI or review feedback for the session's diffs, and when a Signals wake for one of these watches (a `dw-…-ci` or `dw-…-comments` subscription) arrives.
---

# Phabricator diff watch (Metamate 3)

This is the Metamate 3 version of this skill. The Omnigent watcher
(`diff_subscribe`, `watch__diff_subscribe`, `mcp__watch__diff_subscribe`) does
not exist here and cannot wake a Metamate session: do not look for it, and do
not report its absence as a gap. In Metamate the watch is two Signals
subscriptions per diff, made by this skill's `scripts/diff_watch.py`. This is
the verified substitute the global instructions allow, with partial coverage
(below); say so when you report the watch.

Metamate's own automatic diff watch does not arm for this person (it is
Gatekeeper-limited). If one does arm, the session gets the line `D… is now
watched for this session: … Do not add another watch for it.` Then follow that
line and do not subscribe here.

## When to subscribe

All of these hold:

- You just created or submitted a diff, or the person explicitly asked for a
  watch. A draft you submitted on your own because the work was complete
  counts: subscribe in that same turn, then tell the person what you submitted
  and expect them to check in.
- This session owns the workspace needed to amend it.
- You submitted in this session and the person has not handed the work off.
  Submitting is itself what makes you responsible: never offer monitoring as
  an option instead of arranging it.
- At least one diff is not committed, abandoned or reverted.

Do not subscribe for a read-only review, research, handed-off work, or an
unrelated diff merely seen in output. Do not subscribe again on later turns or
in a wake-up turn: one subscription follows the diff through amendments.

## Subscribe

Run it on the session's long-lived node (the person's devserver, not a
throwaway container): each watch's wake runs on the node that created it and
stops if that node leaves the session.

The script is in this skill's base directory, the `Base directory for this
skill:` line printed above this body:

```bash
python3 <base-dir>/scripts/diff_watch.py subscribe D123 D124 D125
```

Run it from any directory. Name every diff of the stack, read from your own
`jf submit` output. If the
file is not at that path on the node, write the skill's files there first:

```bash
d=$(mktemp -d) && meta skills.sdk load --alias=phabricator-diff-watch --content --out-dir="$d" --output=json >/dev/null && echo "$d"
```

The session comes from `$AGENTCLOUD_SESSION_ID`. A sub-agent that will not
outlive the watch passes its parent's: `--session=<parent session id>`.

`subscribe` prints each diff's current CI state and how many unresolved
comments and AI findings it has. Those are the baseline and wake nothing, so
handle them now: a `FAILED` or `WARNING` CI state means read the signals
(below) and fix what is actionable. Subscribing again is a no-op (the names are fixed per session
and diff); a diff already committed or abandoned is skipped. A `FAILED` line
means that diff is not watched: fix the cause and subscribe it again.

## What wakes the session, and what does not

Verified on 2026-11-29 on an unpublished draft (D135029377) from this
devserver. One draft, one run of each kind, so treat the timings as samples.

| Change | Wakes? | When |
|---|---|---|
| CI starts on a new version (draft included) | yes | at the run's start event; the version changes |
| CI passes or fails (draft included) | yes | when the CI run ends |
| A signal fails while CI is still running | not on its own | only when the run ends (lint failed at 8:04 PM, the wake came at 8:09 PM) |
| An unresolved human comment or AI Diff Review finding | yes | with the next Phabricator, CI or land event on any of the person's diffs, not at once |
| A comment resolved | yes | the same way (the row leaves the list) |
| Lint findings | no | lint fails CI, which the CI watch reports |
| Land, abandon | no wake of its own | run `prune` (below) |

No periodic check reads these watches: `create` reports that periodic checks
have not reached them, and Metamate removed its own polling. So nothing is
read on a clock. Do not add the fallback timer that the generic Signals advice
suggests for that case: CI's own events were verified to wake these watches
(table above), and a timer would only re-read the diff on a clock at the cost
of a model turn each time. Each watch wakes separately, so one CI event can bring two
wakes, one per watch.

## When a wake arrives

It arrives as a `task-notification` from `sub-<N>`, naming the subscription
(`dw-<session>-d<N>-ci` or `-comments`), what changed, and an `ack_command`.

1. Read current truth before editing: CI with
   `meta phabricator.diff ci-status --numbers=D…` and the failing signals with
   `meta phabricator.diff.signals list --number=D… --status=actionable`;
   comments and AI findings with
   `meta phabricator.diff comments --number=D… --latest-version --skip-author --unresolved-only --signals=adr`.
   On a CI wake, read the comments too: AI findings often post without an
   event of their own.
2. Address actionable findings in the existing workspace, run focused tests,
   and amend the diff that introduced each one. Good news alone (CI passed,
   nothing open) needs no fixes. An accepted diff is never yours to land.
3. Run the wake's `ack_command` verbatim on the node. Until you do, the change
   stays pending and is reported again together with the next one.

## Keeping the watches current

- `python3 <base-dir>/scripts/diff_watch.py status` lists this session's
  watches and marks diffs that finished.
- `prune` removes the watches of diffs that landed or were abandoned. Nothing
  removes them for you, so prune when a diff lands, and when you notice one
  finished.
- `unsubscribe D123 …` (or `--all`) when the person takes the work back.
- If the node that ran `subscribe` leaves the session, nothing wakes you until
  a node is back. Then run `meta signals.subscription rebind --store=registry
  --subscription=<id>` for each watch from a live node, one after another, never
  in parallel (`status` names them; ids come from `subscribe`'s output).
