#!/usr/bin/env bash
# shellcheck disable=SC2034  # variables below are read by the extracted functions
# Checks bin-macos/startup-windows' Metamate windows with a stub aerospace and
# agentcloudctl: which session a workspace's window opens on, that a row opens
# one window on a workspace without one and none on a workspace with one, and
# that a Metamate window is never taken for a chrome row's or swept as stray.
# (test-startup-windows-fast-path.sh runs whole runs with them.)
# Run with: bash tests/test-startup-windows-metamate.sh
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
STARTUP="$ROOT/bin-macos/startup-windows"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# Not "failures": that is startup-windows' own count of warnings, which the
# functions under test add to.
failed_checks=0
check() {
  if [[ "$2" == "$3" ]]; then echo "  ok: $1"; else echo "  FAIL: $1 (expected '$2', got '$3')" >&2; failed_checks=$((failed_checks + 1)); fi
}

extract_fn() {
  awk -v name="$1" '
    $0 ~ "^" name "\\(\\) \\{" { p = 1 }
    p { print }
    p && $0 == "}" { exit }
  ' "$STARTUP"
}
for fn in metamate_window_ids metamate_spare_window metamate_sessions metamate_url reconcile_metamate_window wait_for_new_window \
          window_ids_for_app snapshot_windows chrome_id_is_claimed claim_chrome_window \
          find_valid_unclaimed_chrome_window find_valid_unclaimed_chrome_window_on_workspace \
          workspace_has_claimed_chrome_window find_chrome_by_title stray_window_ids; do
  body=$(extract_fn "$fn")
  [[ -n "$body" ]] || { echo "could not extract $fn" >&2; exit 1; }
  eval "$body"
done
eval "$(grep -E '^(SWEEP_WORKSPACE|CHROME_APP|METAMATE_APP_PATTERN|CHROME_BROWSER_TITLE_PATTERN|METAMATE_ORIGIN|CHROME_INVALID_TITLE_PATTERN|T3_ANY_TITLE_PATTERN|OMNIGENT_APP|WS11_WORKSPACE)=' "$STARTUP")"
T3_BROWSER="Brave Browser"
METAMATE_LIST_TIMEOUT=10
METAMATE_SESSIONS_CACHE="$TMP/metamate-sessions.json"
claimed_chrome_ids=""
t3_window_ids_json() { echo '[]'; }
sleep() { :; }

workspaces() {
  printf '%s' '{"workspaces":[
    {"workspace":"1","kind":"local"},
    {"workspace":"2","kind":"devserver","host":"cco.example.com","checkout":"/home/me/checkout1"},
    {"workspace":"4","kind":"devserver","host":"cco.example.com","checkout":"/home/me/checkout2"},
    {"workspace":"5","kind":"devserver","host":"ftw.example.com","checkout":"/home/me/checkout2/"}]}'
}

# agentcloudctl: $SIM/sessions.json, or as $SIM/ctl-mode says (fail, garbage, hang).
SIM="$TMP/sim"
mkdir -p "$TMP/bin" "$SIM"
cat > "$TMP/bin/agentcloudctl" <<'STUB'
#!/bin/bash
echo "$*" >> "$SIM/ctl-calls"
case "$(cat "$SIM/ctl-mode" 2>/dev/null)" in
  fail) echo "note: no credentials" >&2; exit 1 ;;
  garbage) echo "not json" ;;
  hang) exec /bin/sleep 30 ;;
  *) cat "$SIM/sessions.json" ;;
esac
STUB
chmod +x "$TMP/bin/agentcloudctl"
export SIM
PATH="$TMP/bin:$PATH"

session() { # ID NODE WORKSPACE LAST_ACTIVITY [ARCHIVED_AT] [PARENT]
  jq -n --arg id "$1" --arg node "$2" --arg ws "$3" --argjson t "$4" --arg arch "${5:-}" --arg parent "${6:-}" '
    {session_id: $id, title: "Session \($id)", attached_nodes: (if $node == "" then [] else [$node] end),
     workspace: $ws, last_activity_unix_ms: $t,
     archived_at_unix_ms: (if $arch == "" then null else ($arch | tonumber) end),
     parent: (if $parent == "" then null else $parent end),
     tree: {root: (if $parent == "" then $id else $parent end)}}'
}
{
  session older cco.example.com /home/me/checkout2/fbsource 100
  session newest cco.example.com /home/me/checkout2 300
  session archived cco.example.com /home/me/checkout2/fbsource 900 950
  session ftw ftw.example.com /home/me/checkout2/fbsource 1000
  session sibling cco.example.com /home/me/checkout20 950
  session subagent cco.example.com /home/me/checkout2 990 "" newest
  session cloud "" /tmp/agentcloud-1-workspace/cloud 2000
} | jq -s . > "$SIM/sessions.json"
INBOX="https://agentcloud.internalmeta.com/"
fresh_run() { rm -f "$METAMATE_SESSIONS_CACHE" "$SIM/ctl-calls" "$SIM/ctl-mode"; }
ctl_calls() { if [[ -e "$SIM/ctl-calls" ]]; then wc -l < "$SIM/ctl-calls" | tr -d ' '; else echo 0; fi; }

echo "== which session a workspace's window opens on =="
fresh_run
check "the most recently active session on the workspace's devserver, in or under its checkout" \
  "${INBOX}newest" "$(metamate_url 4)"
check "ignoring archived ones, sub-agents, other devservers, a sibling directory and the cloud" \
  "${INBOX}ftw" "$(metamate_url 5)"
check "a workspace with no session there opens the inbox" "$INBOX" "$(metamate_url 2)"
check "and so does the local workspace" "$INBOX" "$(metamate_url 1)"
check "agentcloudctl is asked once a run, with list" "1 list" "$(ctl_calls) $(cat "$SIM/ctl-calls")"

fresh_run
echo fail > "$SIM/ctl-mode"
out=$(metamate_url 4 2>"$TMP/err")
check "when agentcloudctl fails, the inbox, saying so" "$INBOX 1" "$out $(grep -c 'agentcloudctl list failed' "$TMP/err")"
out=$(metamate_url 5 2>"$TMP/err")
check "and the run does not ask again" "$INBOX 1 0" "$out $(ctl_calls) $(grep -c . "$TMP/err" || true)"

fresh_run
echo garbage > "$SIM/ctl-mode"
check "when it prints something other than a list of sessions, the inbox" "$INBOX" "$(metamate_url 4 2>/dev/null)"

fresh_run
echo hang > "$SIM/ctl-mode"
METAMATE_LIST_TIMEOUT=1
started=$SECONDS
out=$(metamate_url 4 2>/dev/null)
check "when it hangs, the inbox after METAMATE_LIST_TIMEOUT seconds" "$INBOX yes" \
  "$out $( (( SECONDS - started < 5 )) && echo yes || echo no)"
METAMATE_LIST_TIMEOUT=10

echo "== a metamate row's window, on a model of Chrome's windows =="
# $SIM/windows: "ID<TAB>WS<TAB>APP<TAB>TITLE". A standalone window (--app) is
# titled by its page alone; a browser window says Google Chrome after it.
aerospace() {
  case "$1" in
    list-windows)
      [[ "$2" == --workspace ]] || set -- "$1" --all
      jq -Rn --arg scope "$2" --arg ws "${3:-}" '[inputs | split("\t")
        | {"window-id": (.[0] | tonumber), workspace: .[1], "app-name": .[2], "window-title": .[3]}]
        | if $scope == "--workspace" then map(select(.workspace == $ws)) else . end' "$SIM/windows" ;;
    move-node-to-workspace)
      awk -F'\t' -v OFS='\t' -v wid="$3" -v ws="$4" '$1 == wid { $2 = ws } 1' "$SIM/windows" > "$SIM/w" && mv "$SIM/w" "$SIM/windows" ;;
  esac
}
win() { printf '%s\t%s\t%s\t%s\n' "$@" >> "$SIM/windows"; }
# A launch lands its window on workspace 1. With SIM_RESTORE, Chrome restores a
# browser window at the same moment, one id lower; with SIM_NO_WINDOW, nothing comes.
open() {
  printf '%s\n' "$*" >> "$SIM/opened"
  [[ -z "${SIM_NO_WINDOW:-}" ]] || return 0
  local n
  n=$(($(cat "$SIM/next") + 2)); echo "$n" > "$SIM/next"
  [[ -z "${SIM_RESTORE:-}" ]] || win "$((n - 1))" 1 "Google Chrome" "Inbox - Google Chrome - Me"
  win "$n" 1 "Google Chrome" "agentcloud.internalmeta.com"
}
sim_reset() {
  : > "$SIM/windows"; : > "$SIM/opened"; echo 500 > "$SIM/next"; failures=0
  fresh_run
  win 41 4 Ghostty "CCO: checkout2"
  win 42 4 "Google Chrome" "New Tab - Google Chrome - Me"
  win 51 5 "Google Chrome" "New Tab - Google Chrome - Me"
}
metamate_on() { # WS -> the Metamate windows' ids on WS, space-separated
  metamate_window_ids "$1" | paste -sd ' ' -
}

sim_reset
reconcile_metamate_window 4 "Metamate: ws4" > "$TMP/out" 2>&1
check "a workspace without one gets one, opened standalone on its session" \
  "--profile-directory=Default --app=${INBOX}newest" "$(sed 's/^-na Google Chrome --args //' "$SIM/opened")"
check "moved to its workspace, next to the browser window, with no warning" "502|42|0" \
  "$(metamate_on 4)|$(find_valid_unclaimed_chrome_window_on_workspace 4)|$failures"

: > "$SIM/opened"
awk -F'\t' -v OFS='\t' '$1 == 502 { $4 = "Session newest - Me" } 1' "$SIM/windows" > "$SIM/w" && mv "$SIM/w" "$SIM/windows"
reconcile_metamate_window 4 "Metamate: ws4" > "$TMP/out" 2>&1
check "a workspace with one keeps exactly that one: nothing opens" "502|" "$(metamate_on 4)|$(cat "$SIM/opened")"
awk -F'\t' -v OFS='\t' '$1 == 502 { $4 = "Another session - Me" } 1' "$SIM/windows" > "$SIM/w" && mv "$SIM/w" "$SIM/windows"
reconcile_metamate_window 4 "Metamate: ws4" > "$TMP/out" 2>&1
check "whichever session it shows" "502|" "$(metamate_on 4)|$(cat "$SIM/opened")"

sim_reset
win 61 6 "Google Chrome" "Session older - Me"
win 62 6 "Google Chrome" "Session ftw - Me"
reconcile_metamate_window 6 "Metamate: ws6" > "$TMP/out" 2>&1
check "one with two keeps both, opening none" "61 62|" "$(metamate_on 6)|$(cat "$SIM/opened")"

sim_reset
SIM_RESTORE=1 reconcile_metamate_window 5 "Metamate: ws5" > "$TMP/out" 2>&1
check "the new window is told from a browser window Chrome restores at the same moment" "502|501 1" \
  "$(metamate_on 5)|$(awk -F'\t' '$1 == 501 { print $1, $2 }' "$SIM/windows")"

sim_reset
win 90 Z "Google Chrome" "Session older - Me"
reconcile_metamate_window 5 "Metamate: ws5" > "$TMP/out" 2>&1
check "a spare one on Z is adopted rather than a new one opened" "90|" "$(metamate_on 5)|$(cat "$SIM/opened")"

sim_reset
win 11 1 "Google Chrome" "Session a - Me"
win 12 1 "Google Chrome" "Session b - Me"
win 13 1 "Google Chrome" "Session c - Me"
reconcile_metamate_window 1 "Metamate: ws1" > /dev/null 2>&1
reconcile_metamate_window 4 "Metamate: ws4" > /dev/null 2>&1
reconcile_metamate_window 5 "Metamate: ws5" > /dev/null 2>&1
check "windows Chrome restored onto one workspace are shared out, none opened" "11|13|12|" \
  "$(metamate_on 1)|$(metamate_on 4)|$(metamate_on 5)|$(cat "$SIM/opened")"

sim_reset
SIM_NO_WINDOW=1 reconcile_metamate_window 4 "Metamate: ws4" > "$TMP/out" 2>&1
check "a launch that lands no window is a warning" "1 1" "$failures $(grep -c 'could not find the new Metamate window' "$TMP/out")"

echo "== a Metamate window is never a chrome row's, nor stray =="
: > "$SIM/windows"
claimed_chrome_ids=""
win 31 3 "Google Chrome" "Session older - Me"
win 32 3 "Google Chrome" "New Tab - Google Chrome - Me"
win 61 6 "Google Chrome" "Fix the build"
win 62 6 Finder "Documents"
win 21 11 "Google Chrome" "Calendar sync bug - Me"
check "on a workspace with both, the browser window fills the Chrome slot" "32" "$(find_valid_unclaimed_chrome_window_on_workspace 3)"
check "on one with only a Metamate window, nothing does (a browser window is opened)" "" \
  "$(find_valid_unclaimed_chrome_window_on_workspace 6 || true)"
claim_chrome_window 32
check "nor is one anywhere handed to another workspace's slot" "" "$(find_valid_unclaimed_chrome_window || true)"
check "a workspace whose browser window is claimed has its slot filled; one with only a Metamate window has not" "yes no" \
  "$(workspace_has_claimed_chrome_window 3 && echo yes || echo no) $(workspace_has_claimed_chrome_window 6 && echo yes || echo no)"
check "on a managed workspace a Metamate window is not stray; another app's is" "62" "$(stray_window_ids 6)"
win 33 Z "Google Chrome" "Calendar - Google Chrome - Me"
check "a Metamate session titled Calendar, even on workspace 11, is not its Calendar" "33" \
  "$(find_chrome_by_title "^Calendar\\b" "$(snapshot_windows)")"

if [[ "$failed_checks" -gt 0 ]]; then
  echo "$failed_checks check(s) failed" >&2
  exit 1
fi
echo "startup-windows Metamate tests passed"
