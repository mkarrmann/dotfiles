---
name: waiting-without-polling
description: >-
  Use before waiting for a build, test, CI result, job, deployment, or other
  changing condition in a Metamate 3 session, and when asked to monitor,
  babysit, or report back. Covers Metamate's own ways to be woken (background
  tool calls, child settlements, Signals watches, event and timer
  subscriptions, automations) instead of repeated model status checks.
---

# Waiting without polling (Metamate 3)

This is the Metamate 3 version of this skill. Omnigent's watcher tools
(`watch-anything`, `diff_subscribe`) do not exist here; do not look for them.

## Prefer notification over repeated model check-ins

Arrange for the change to wake you, then continue other work or end the turn,
saying what will wake you. Avoid cycles of status calls and model turns that
only discover "still running"; moving them into a scheduled prompt does not
remove the waste. Never run a command that sleeps and re-reads, in a loop or a
script, in the foreground or as a background task: Metamate's harness forbids
it, and every mechanism below re-reads for you.

## Choose the mechanism that fits

| Situation | Mechanism |
| --- | --- |
| A command you launched (build, test, long script) | Run it with `run_in_background: true`. Its completion re-invokes you with the output. If the person needs the result in this reply, finish other work, then `wait`. |
| A child session you spawned | Its settlement is delivered to you. `wait` only when your answer depends on it. |
| A Meta object you can read with a `meta` command (a diff, task, job, release, run) | A Signals watch delivered to this session: `meta signals.subscription create --deliver-to=session:$AGENTCLOUD_SESSION_ID --watch='<platform.object action>' … -- <reader flags>`. Read `meta signals.subscription explain --topic wake-yourself` first. |
| Diffs you submitted | `phabricator-diff-watch`, which sets up those Signals watches for CI and review feedback. |
| One diff or task, with no node attached or overnight | `subscription__add` with an events filter. It needs no node, but wakes on every event for the object, not only on a change. |
| Nothing announces the change and no reader can see it | One `subscription__add` timer at the time the answer is due, never a recurring one standing in for an event. |
| Work that must run after this session, or on a schedule | A Metamate automation (`meta metacli.command search --platform=automations --query='<task>'`). Before scheduling agent work, show the exact instruction and get the person's explicit yes. |

## Signals watches: what to check

- Signals runs on the machine that invokes it, and the wake runs on that node.
  Create watches from the session's long-lived node (the person's devserver);
  if that node leaves the session, nothing wakes you until you `rebind` from a
  live one.
- Prove the reader first: run the same read, with the same flags, on the
  newest existing example, and watch only the fields whose change matters
  (`--columns`, `--identity`).
- Read `create`'s report. `wake` says what events drive it; `periodic_check`
  says whether anything re-reads it on a clock. On this account periodic
  checks have not arrived, so a change its source does not announce surfaces
  only with the next event. Add one timer only when the source may never
  announce the change you are waiting for.
- After handling a wake, run its `ack_command`; until then the change stays
  pending and is reported again with the next one. Delete watches you no
  longer need: `meta signals.subscription delete --subscription=<id>`.

## Make the wait useful and bounded

- Check whether the condition already holds and act at once if so. A watch
  takes the current state as its baseline: what is true when you subscribe
  wakes nothing.
- Distinguish a failed read from an unchanged value, and decide what to do on
  failure or timeout as well as on success.
- Avoid two observers for one condition. Note what the eventual wake means and
  what to do next.
- Read current state when woken; wakes can be late or race later changes.
- If no mechanism fits, say what is missing. Do not fall back to repeated
  model polling, and do not install or restart infrastructure without the
  person's word.

For production health, prefer the service's own alerting. Wake an agent when
the follow-up needs judgment; use deterministic automation when it can finish
the task itself.
