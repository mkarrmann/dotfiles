#!/usr/bin/env bash
# shellcheck disable=SC2034  # variables below are read by the extracted functions
# Checks bin-macos/startup-windows' fast path: the digest a clean full run
# records (what it covers and what it ignores), when a run takes the fast path,
# and, running the real script against a simulated desktop (stub aerospace,
# Chrome and helpers on PATH, HOME in a temp dir), that a login runs in full, a
# run with nothing changed takes the fast path, anything changed makes it a full
# run, and a run that finds another going leaves the work to it.
# Run with: bash tests/test-startup-windows-fast-path.sh
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
STARTUP="${STARTUP_UNDER_TEST:-$ROOT/bin-macos/startup-windows}"
TMP="$(mktemp -d)"
bg_pids=""
cleanup() {
  local pid
  for pid in $bg_pids; do kill "$pid" 2>/dev/null || true; done
  rm -rf "$TMP"
}
trap cleanup EXIT

# Not "failures": that is startup-windows' own count of warnings, which the
# functions under test add to.
failed_checks=0
exists() { [[ -e "$1" ]] && echo yes || echo no; }
check() {
  if [[ "$2" == "$3" ]]; then echo "  ok: $1"; else echo "  FAIL: $1 (expected '$2', got '$3')" >&2; failed_checks=$((failed_checks + 1)); fi
}

# ── The simulated desktop ────────────────────────────────────────────
# $SIM/windows: one window a line, "ID<TAB>WS<TAB>APP<TAB>TITLE<TAB>PARENT<TAB>ROOT".
# $SIM/focused: the focused window's id. $SIM/calls: every stub call worth asserting on.
BIN="$TMP/bin"
mkdir -p "$BIN"

cat > "$BIN/aerospace" <<'STUB'
#!/bin/bash
W="$SIM/windows"
cmd="${1:-}"; shift || true
rewrite() { awk -F'\t' -v OFS='\t' "$@" "$W" > "$W.tmp.$$" && mv "$W.tmp.$$" "$W"; }
case "$cmd" in
  list-windows)
    scope=all ws="" json=false
    while [ $# -gt 0 ]; do
      case "$1" in
        --all) scope=all ;;
        --workspace) scope=ws; ws="$2"; shift ;;
        --focused) scope=focused ;;
        --json) json=true ;;
        --format) shift ;;
      esac
      shift
    done
    awk -F'\t' -v scope="$scope" -v ws="$ws" -v focused="$(cat "$SIM/focused" 2>/dev/null)" -v json="$json" '
      function esc(s) { gsub(/\\/, "\\\\", s); gsub(/"/, "\\\"", s); return s }
      NF >= 6 && (scope == "all" || (scope == "ws" && $2 == ws) || (scope == "focused" && $1 == focused)) {
        if (json == "true")
          out = out (n++ ? "," : "") sprintf("{\"window-id\":%s,\"workspace\":\"%s\",\"app-name\":\"%s\",\"window-title\":\"%s\",\"window-parent-container-layout\":\"%s\",\"workspace-root-container-layout\":\"%s\"}", $1, esc($2), esc($3), esc($4), $5, $6)
        else print $1 " | " $3 " | " $4
      }
      END { if (json == "true") print "[" out "]" }' "$W"
    ;;
  list-apps) cat "$SIM/apps" ;;
  list-workspaces) printf '%s\n' 1 2 3 4 5 6 7 8 T 11 Z ;;
  move-node-to-workspace)
    wid=$(cat "$SIM/focused" 2>/dev/null)
    if [ "${1:-}" = --window-id ]; then wid="$2"; shift 2; fi
    echo "aerospace move $wid $1" >> "$SIM/calls"
    rewrite -v wid="$wid" -v ws="$1" '$1 == wid { $2 = ws } 1'
    ;;
  focus)
    [ "${1:-}" = --window-id ] && echo "$2" > "$SIM/focused"
    echo "aerospace focus $*" >> "$SIM/calls"
    ;;
  close)
    wid=$(cat "$SIM/focused" 2>/dev/null)
    [ "${1:-}" = --window-id ] && wid="$2"
    echo "aerospace close $wid" >> "$SIM/calls"
    rewrite -v wid="$wid" '$1 != wid'
    ;;
  *) echo "aerospace $cmd $*" >> "$SIM/calls" ;;
esac
exit 0
STUB

cat > "$BIN/open" <<'STUB'
#!/bin/bash
echo "open $*" >> "$SIM/calls"
# A Chrome launch lands a window on workspace 1: a standalone one (--app), titled
# by its page alone, or a browser window.
if [ "${1:-}" = -na ] && [ "${2:-}" = "Google Chrome" ]; then
  id=$(( $(cat "$SIM/next-id" 2>/dev/null || echo 9500) + 1 ))
  echo "$id" > "$SIM/next-id"
  case "$*" in
    *--app=*) title="Metamate - Me" ;;
    *) title="New Tab - Google Chrome - Me" ;;
  esac
  printf '%s\t1\tGoogle Chrome\t%s\tv_accordion\th_tiles\n' "$id" "$title" >> "$SIM/windows"
  exit 0
fi
exit 0
STUB

cat > "$BIN/arrange-workspaces" <<'STUB'
#!/bin/bash
echo "arrange-workspaces $*" >> "$SIM/calls"
sleep "${SIM_ARRANGE_SLEEP:-0}"
[ ! -e "$SIM/arrange-fails" ]
STUB

cat > "$BIN/osascript" <<'STUB'
#!/bin/bash
case "$*" in *"is running"*) echo true ;; esac
exit 0
STUB

cat > "$BIN/workspaces" <<'STUB'
#!/bin/bash
cat "$SIM/workspaces.json"
STUB

cat > "$BIN/agentcloudctl" <<'STUB'
#!/bin/bash
echo "agentcloudctl $*" >> "$SIM/calls"
cat "$SIM/agentcloud.json"
STUB

# Apps have been up for a day, so nothing waits on a session restore.
printf '#!/bin/bash\ncase "$*" in *etime=*) echo 1-00:00:00 ;; esac\nexit 0\n' > "$BIN/ps"
printf '#!/bin/bash\necho 4242\n' > "$BIN/pgrep"
printf '#!/bin/bash\ncat "$SIM/boot"\n' > "$BIN/sysctl"
printf '#!/bin/bash\nexec /sbin/md5 "$@"\n' > "$BIN/md5"
for stub in lsof; do printf '#!/bin/bash\nexit 1\n' > "$BIN/$stub"; done
for stub in sketchybar; do printf '#!/bin/bash\nexit 0\n' > "$BIN/$stub"; done
chmod +x "$BIN"/*

# new_desktop DIR -- a desktop in DIR/sim with every window in place, and a
# HOME in DIR/home.
new_desktop() {
  local dir="$1" sim home entry ws i
  sim="$dir/sim" home="$dir/home"
  mkdir -p "$sim" "$home"
  : > "$sim/calls"
  echo "{ sec = 1000, usec = 0 } Mon Nov 16 06:00:00 2026" > "$sim/boot"
  printf '%s\n' "100 | com.mitchellh.ghostty | Ghostty" "200 | com.google.Chrome | Google Chrome" \
    "600 | md.obsidian | Obsidian" "700 | com.apple.finder | Finder" "800 | com.todoist.mac.Todoist | Todoist" > "$sim/apps"
  {
    printf '161\t1\tGhostty\tLocal MacOS\tv_accordion\th_tiles\n'
    printf '201\tT\tGhostty\tFTW: tunnels\tv_accordion\tv_accordion\n'
    printf '204\tT\tGhostty\tCCO: tunnels\tv_accordion\tv_accordion\n'
    i=0
    for entry in "2 CCO: checkout1" "3 FTW: checkout1" "4 CCO: checkout2" "5 FTW: checkout2" "6 CCO: checkout3" "7 FTW: checkout3" "8 CCO: checkout4"; do
      printf '%s\t%s\tGhostty\t%s\tv_accordion\th_tiles\n' "$((210 + i))" "${entry%% *}" "${entry#* }"
      i=$((i + 1))
    done
    for ws in 1 2 3 4 5 6 7 8; do
      printf '%s\t%s\tGoogle Chrome\tNew Tab - Google Chrome - Me\tv_accordion\th_tiles\n' "$((4090 + ws))" "$ws"
      [ "$ws" = 8 ] || printf '%s\t%s\tGoogle Chrome\tSession %s - Me\tv_accordion\th_tiles\n' "$((4800 + ws))" "$ws" "$ws"
    done
    printf '4074\t11\tGoogle Chrome\tCalendar - Google Chrome - Me\th_tiles\tv_tiles\n'
    printf '4087\t11\tGoogle Chrome\tSomeone (DM) - Meta - Slack - Google Chrome - Me\th_tiles\tv_tiles\n'
    printf '514\t11\tObsidian\tVault - Obsidian\th_tiles\tv_tiles\n'
    printf '85\t11\tTodoist\tToday\th_tiles\tv_tiles\n'
    printf '86\tZ\tFinder\tDownloads\tv_accordion\tv_accordion\n'
  } > "$sim/windows"
  echo 161 > "$sim/focused"
  jq -n '{workspaces: [
    {workspace: "1", kind: "local", origin: "local.omnigent.localhost", cwd: "/Users/me"},
    ( [["2","cco","devvm20365.cco0.facebook.com","1"], ["3","ftw","devvm36111.ftw0.facebook.com","1"],
       ["4","cco","devvm20365.cco0.facebook.com","2"], ["5","ftw","devvm36111.ftw0.facebook.com","2"],
       ["6","cco","devvm20365.cco0.facebook.com","3"], ["7","ftw","devvm36111.ftw0.facebook.com","3"],
       ["8","cco","devvm20365.cco0.facebook.com","4"]][]
      | {workspace: .[0], kind: "devserver", origin: "\(.[1])-checkout\(.[3]).omnigent.localhost", host: .[2],
         checkout: "/home/me/checkout\(.[3])", nvsSession: "\(.[1] | ascii_upcase)-checkout\(.[3])"} )],
    tlsPort: "6443"}' > "$sim/workspaces.json"
  # Workspace 8's newest session is m8; an archived one there is newer.
  jq -n '[
    {session_id: "m8-old", attached_nodes: ["devvm20365.cco0.facebook.com"], workspace: "/home/me/checkout4", last_activity_unix_ms: 100, archived_at_unix_ms: null},
    {session_id: "m8", attached_nodes: ["devvm20365.cco0.facebook.com"], workspace: "/home/me/checkout4/fbsource", last_activity_unix_ms: 200, archived_at_unix_ms: null},
    {session_id: "m8-archived", attached_nodes: ["devvm20365.cco0.facebook.com"], workspace: "/home/me/checkout4", last_activity_unix_ms: 300, archived_at_unix_ms: 400}]' \
    > "$sim/agentcloud.json"
}

# ── 1. The digest ────────────────────────────────────────────────────
echo "== the digest =="
extract_fn() {
  awk -v name="$1" '
    $0 ~ "^" name "\\(\\) \\{" { p = 1 }
    p { print }
    p && $0 == "}" { exit }
  ' "$STARTUP"
}
for fn in steady_snapshot steady_windows steady_titles steady_state \
          fast_path_applies record_steady_state managed_workspaces find_window_id \
          find_window_id_for_workspace find_chrome_by_title; do
  body=$(extract_fn "$fn")
  [[ -n "$body" ]] || { echo "could not extract $fn" >&2; exit 1; }
  eval "$body"
done
eval "$(awk '/^WORKSPACES=\(/{p=1} p{print} p && /^\)$/{exit}' "$STARTUP")"
eval "$(grep -E '^(CHROME_APP|CHROME_INVALID_TITLE_PATTERN|CHROME_BROWSER_TITLE_PATTERN|SWEEP_WORKSPACE|WS11_WORKSPACE|WS11_CAL_TITLE_RE|WS11_SLACK_TITLE_RE|STEADY_SNAPSHOT_FORMAT)=' "$STARTUP")"

UNIT="$TMP/unit"
new_desktop "$UNIT"
export SIM="$UNIT/sim"
aerospace() { "$BIN/aerospace" "$@"; }
workspaces() { "$BIN/workspaces" "$@"; }

titles_digest() { local s; s=$(steady_snapshot); steady_windows "$s"; steady_titles "$s"; }
edit_windows() { awk -F'\t' -v OFS='\t' "$@" "$SIM/windows" > "$SIM/w" && mv "$SIM/w" "$SIM/windows"; }
BASE_WINDOWS=$(cat "$SIM/windows")
base=$(titles_digest)
reset_windows() { printf '%s\n' "$BASE_WINDOWS" > "$SIM/windows"; }

# changes CASE AWK... -- the digest differs once the windows are edited.
changes() {
  local name="$1"; shift
  reset_windows; edit_windows "$@"
  check "changes it: $name" "yes" "$([[ "$(titles_digest)" != "$base" ]] && echo yes || echo no)"
}
keeps() {
  local name="$1"; shift
  reset_windows; edit_windows "$@"
  check "leaves it: $name" "yes" "$([[ "$(titles_digest)" == "$base" ]] && echo yes || echo no)"
}
changes "a window moved to another workspace" '$1 == 4093 { $2 = 5 } 1'
changes "a window moved to the sweep workspace" '$1 == 4093 { $2 = "Z" } 1'
changes "a new window on a managed workspace" '1; END { print 9100, 3, "Finder", "Docs", "v_accordion", "h_tiles" }'
changes "a Chrome window appearing on an unmanaged workspace" '1; END { print 9101, 9, "Google Chrome", "New Tab - Google Chrome", "h_tiles", "h_tiles" }'
changes "a terminal whose title no longer matches its row" '$1 == 212 { $4 = "zsh" } 1'
changes "a Chrome window that became a profile picker" '$1 == 4093 { $4 = "Who'"'"'s using Chrome?" } 1'
changes "a layout container change" '$1 == 4093 { $5 = "h_tiles" } 1'
changes "a workspace root layout change" '$2 == 3 { $6 = "v_accordion" } 1'
changes "a Slack window whose title no longer says Slack" '$1 == 4087 { $4 = "Calendar - Google Chrome - Me" } 1'
changes "a profile picker on the sweep workspace" '1; END { print 9102, "Z", "Google Chrome", "Who'"'"'s using Chrome?", "v_accordion", "v_accordion" }'
changes "Todoist leaving workspace 11" '$1 == 85 { $2 = 2 } 1'
changes "a browser window that became a standalone one (a Metamate window)" '$1 == 4093 { $4 = "Session 3 - Me" } 1'
keeps "a Chrome tab title change" '$1 == 4093 { $4 = "Inbox - Gmail - Google Chrome - Me" } 1'
keeps "a Todoist title change" '$1 == 85 { $4 = "Inbox" } 1'
keeps "a Metamate window showing another session" '$1 == 4803 { $4 = "Another session - Me" } 1'
keeps "a Slack unread count" '$1 == 4087 { $4 = "Someone (DM) - Meta - 3 new items - Slack - Google Chrome - Me" } 1'
keeps "windows on the sweep workspace coming and going" '$1 != 86; END { print 9104, "Z", "Google Chrome", "Old tab - Google Chrome", "v_accordion", "v_accordion" }'
keeps "window order in AeroSpace's listing" '{ l[NR] = $0 } END { for (i = NR; i >= 1; i--) print l[i] }'
reset_windows

echo "-- the rows' windows, as the full run's lookups pick them"
row_of() { steady_titles "$(steady_snapshot)" | awk -v ws="$1" '$1 == "row" && $2 == ws { print $4 }'; }
lookup_of() { find_window_id_for_workspace Ghostty "$2" "$1" "$(steady_snapshot)"; }
edit_windows '1; END { print 300, 3, "Ghostty", "CCO: checkout1", "v_accordion", "h_tiles" }'
check "a matching terminal on the row's workspace wins over a lower id elsewhere" "$(lookup_of 2 'CCO.*checkout1\b')" "$(row_of 2)"
check "which is the one on workspace 2" "210" "$(row_of 2)"
edit_windows '$1 == 210 { $2 = "Z" } 1'
check "with none there, the lowest matching id anywhere" "$(lookup_of 2 'CCO.*checkout1\b')" "$(row_of 2)"
edit_windows '$1 == 210 { $2 = 2; $4 = "cco: CHECKOUT1" } 1'
check "matched case-insensitively" "$(lookup_of 2 'CCO.*checkout1\b')|210" "$(row_of 2)|210"
reset_windows
edit_windows '1; END { print 4000, 5, "Google Chrome", "Calendar - Google Chrome - Me", "v_accordion", "h_tiles" }'
ws11=$(steady_titles "$(steady_snapshot)" | grep '^ws11 ')
check "workspace 11's windows are the ones find_chrome_by_title picks" \
  "ws11 cal $(find_chrome_by_title "$WS11_CAL_TITLE_RE" "$(steady_snapshot)") slack $(find_chrome_by_title "$WS11_SLACK_TITLE_RE" "$(steady_snapshot)")" "$ws11"
check "preferring the one on workspace 11 over a lower id" "ws11 cal 4074 slack 4087" "$ws11"
reset_windows

echo "-- when a run takes the fast path"
STEADY_STATE_FILE="$TMP/steady"
STARTUP_FULL=false
rm -f "$STEADY_STATE_FILE"
check "not without a recorded digest (a login, or a run that ended with something to fix)" "no" "$(fast_path_applies && echo yes || echo no)"
steady_state > "$STEADY_STATE_FILE"
check "with the digest unchanged" "yes" "$(fast_path_applies && echo yes || echo no)"
STARTUP_FULL=true
check "not with --full" "no" "$(fast_path_applies && echo yes || echo no)"
STARTUP_FULL=false
edit_windows '$1 == 4093 { $2 = 5 } 1'
check "not with a window moved" "no" "$(fast_path_applies && echo yes || echo no)"
reset_windows
check "and again once it is back" "yes" "$(fast_path_applies && echo yes || echo no)"

echo "-- what a full run records"
steady_state() { echo "STATE"; }
record() { # FAST FAILURES
  fast_path="$1" failures="$2"
  record_steady_state
}
rm -f "$STEADY_STATE_FILE"
record false 0
check "a clean run records its digest" "STATE" "$(cat "$STEADY_STATE_FILE")"
record false 1
check "a run with a warning forgets the last digest" "no" "$(exists "$STEADY_STATE_FILE")"
echo "RECORDED" > "$STEADY_STATE_FILE"
record true 3
check "a fast run leaves the digest as it was" "RECORDED" "$(cat "$STEADY_STATE_FILE")"
unset -f aerospace workspaces
unset SIM

# ── 2. The real script on a simulated desktop ────────────────────────
echo "== whole runs on a simulated desktop =="

# use_desk DIR -- point the helpers below at the desktop in DIR.
use_desk() {
  DESK="$1" SIM="$1/sim" SANDBOX="$1/home" LOCK="$1/lock"
  STEADY="$SANDBOX/.local/state/startup-windows-steady"
}
# run_sw [ARGS...] -- the real script in a clean environment: only the stubs
# and the system's own tools on PATH, HOME in the sandbox.
run_sw() {
  env -i HOME="$SANDBOX" PATH="$BIN:/usr/bin:/bin" SIM="$SIM" TMPDIR="$DESK" \
    STARTUP_LOCK_DIR="$LOCK" STARTUP_WINDOWS_TIMESTAMPS=0 \
    SIM_ARRANGE_SLEEP="${SIM_ARRANGE_SLEEP:-0}" "$STARTUP" "$@"
}
calls() { grep -c -- "$1" "$SIM/calls" || true; }
fresh_calls() { : > "$SIM/calls"; }
fast_taken() { grep -q 'Nothing a full run fixes changed' "$1" && echo fast || echo full; }
wait_for_output() {
  for _ in $(seq 1 200); do
    grep -Fq "$2" "$1" 2>/dev/null && return 0
    sleep 0.05
  done
  return 1
}

echo "-- a login: no digest yet"
use_desk "$TMP/login"
new_desktop "$DESK"
fresh_calls
run_sw > "$DESK/run.out" 2>&1 || true
check "runs in full" "full" "$(fast_taken "$DESK/run.out")"
check "reconciling the rows" "yes" "$(grep -q '\[Chrome: ws3\]' "$DESK/run.out" && echo yes || echo no)"
check "leaving Todoist on workspace 11 (arrange-ws11's)" "11" "$(awk -F'\t' '$1 == 85 { print $2 }' "$SIM/windows")"
check "laying out workspaces 1-8 and T" "1" "$(calls 'arrange-workspaces 1 2 3 4 5 6 7 8 T$')"
metamate_windows() { awk -F'\t' '$3 == "Google Chrome" && $4 !~ / - Google Chrome/ { print $2 }' "$SIM/windows" | sort | paste -sd ' ' -; }
check "keeping workspaces 1-7's Metamate windows and opening one for 8, standalone on its newest session" \
  "1 2 3 4 5 6 7 8|1|1|1" \
  "$(metamate_windows)|$(calls '--app=')|$(calls 'open -na Google Chrome --args --profile-directory=Default --app=https://agentcloud.internalmeta.com/m8$')|$(calls 'agentcloudctl list')"
check "ending clean" "Done." "$(tail -n 1 "$DESK/run.out")"
check "and recording its digest" "yes" "$([[ -s "$STEADY" ]] && echo yes || echo no)"
check "leaving no lock behind" "no" "$(exists "$LOCK")"
[[ "$(tail -n 1 "$DESK/run.out")" == "Done." ]] || { echo "--- login run output:"; cat "$DESK/run.out"; } >&2
STEADY_DESK="$DESK"

# Each group below starts from a copy of that desktop, the digest recorded, and
# runs alongside the others; its checks print to its own report.
group_steady() {
  local recorded rc
  recorded=$(cat "$STEADY")
  echo "-- nothing changed since"
  fresh_calls
  rc=0; run_sw > "$DESK/run2.out" 2>&1 || rc=$?
  check "takes the fast path" "fast" "$(fast_taken "$DESK/run2.out")"
  check "exiting 0, clean" "0 Done." "$rc $(tail -n 1 "$DESK/run2.out")"
  check "with no Chrome or terminal row" "0" "$(grep -cE '^\[Chrome: ws|^\[(CCO|FTW): checkout|^\[Local MacOS\]|\[ws11\] reserved' "$DESK/run2.out" || true)"
  check "arranging workspace 11" "1" "$(calls 'arrange-workspaces --ensure-windows 11')"
  check "but not laying out workspaces 1-8 and T" "0" "$(calls 'arrange-workspaces 1 2')"
  check "nor anything else of theirs" "1" "$(calls 'arrange-workspaces')"
  check "moving no window but onto the workspace it is on (the tunnel checks before)" \
    "aerospace move 201 T|aerospace move 204 T" "$(grep 'aerospace move' "$SIM/calls" | sort | paste -sd '|' -)"
  check "leaving the digest as it was" "$recorded" "$(cat "$STEADY")"
  [[ "$(fast_taken "$DESK/run2.out")" == fast ]] || { echo "--- run output:"; cat "$DESK/run2.out"; } >&2

  echo "-- a window changed between runs"
  awk -F'\t' -v OFS='\t' '$1 == 4093 { $2 = "Z" } 1' "$SIM/windows" > "$SIM/w" && mv "$SIM/w" "$SIM/windows"
  fresh_calls
  run_sw > "$DESK/run3.out" 2>&1 || true
  check "a Chrome window moved off its workspace: a full run, which puts it back" "full 4093 3" \
    "$(fast_taken "$DESK/run3.out") $(awk -F'\t' '$1 == 4093 { print $1, $2 }' "$SIM/windows")"
  printf '9200\t4\tFinder\tDocuments\tv_accordion\th_tiles\n' >> "$SIM/windows"
  fresh_calls
  run_sw > "$DESK/run4.out" 2>&1 || true
  check "a stray window on a managed workspace: a full run, which sweeps it, leaving Todoist on 11" "full Z 11" \
    "$(fast_taken "$DESK/run4.out") $(awk -F'\t' '$1 == 9200 { print $2 }' "$SIM/windows") $(awk -F'\t' '$1 == 85 { print $2 }' "$SIM/windows")"
  fresh_calls
  run_sw > "$DESK/run5.out" 2>&1 || true
  check "after which the fast path again" "fast" "$(fast_taken "$DESK/run5.out")"
}

group_reasons() {
  echo "-- other reasons for a full run"
  fresh_calls
  run_sw --full > "$DESK/run10.out" 2>&1 || true
  check "--full" "full" "$(fast_taken "$DESK/run10.out")"
  echo "{ sec = 2000, usec = 0 } Tue Nov 17 06:00:00 2026" > "$SIM/boot"
  fresh_calls
  run_sw > "$DESK/run11.out" 2>&1 || true
  check "a reboot, even with every window id the same" "full" "$(fast_taken "$DESK/run11.out")"
}

group_warnings() {
  echo "-- warnings"
  touch "$SIM/arrange-fails"
  fresh_calls
  run_sw --full > "$DESK/run12.out" 2>&1 || true
  check "a full run with a warning a rerun might fix forgets the digest" "full no" \
    "$(fast_taken "$DESK/run12.out") $(exists "$STEADY")"
  rm -f "$SIM/arrange-fails"
  fresh_calls
  run_sw > "$DESK/run13.out" 2>&1 || true
  check "so the next run is full, and records it again" "full yes" "$(fast_taken "$DESK/run13.out") $(exists "$STEADY")"
}

group_concurrent() {
  local slow
  echo "-- runs at the same time"
  fresh_calls
  SIM_ARRANGE_SLEEP=3 run_sw > "$DESK/slow.out" 2>&1 &
  slow=$!
  wait_for_output "$DESK/slow.out" "Nothing a full run fixes changed" || true
  check "(a slow fast run holds the lock)" "yes" "$([[ -s "$LOCK/pid" ]] && echo yes || echo no)"
  run_sw > "$DESK/second.out" 2>&1 || true
  check "a second run exits, leaving it to the running one" "yes running" \
    "$(grep -q 'startup-windows is already running as PID' "$DESK/second.out" && echo yes || echo no) $(kill -0 "$slow" 2>/dev/null && echo running || echo done)"
  wait "$slow" || true
  check "the fast run having ended clean" "Done." "$(tail -n 1 "$DESK/slow.out")"
  check "with no lock left behind" "no" "$(exists "$LOCK")"
}

group_metamate() {
  local rc
  echo "-- Metamate windows in a full run"
  # Workspace 5 loses its browser window, keeping its Metamate one; 3 gets a
  # second Metamate window, Z one; 8 loses its own.
  awk -F'\t' -v OFS='\t' '$1 != 4095 && !($2 == 8 && $3 == "Google Chrome" && $4 !~ / - Google Chrome/)' "$SIM/windows" > "$SIM/w"
  printf '4900\t3\tGoogle Chrome\tSecond session - Me\tv_accordion\th_tiles\n4901\tZ\tGoogle Chrome\tOld session - Me\tv_accordion\tv_accordion\n' >> "$SIM/w"
  mv "$SIM/w" "$SIM/windows"
  fresh_calls
  rc=0; run_sw > "$DESK/mm.out" 2>&1 || rc=$?
  check "runs in full and ends clean" "full 0 Done." "$(fast_taken "$DESK/mm.out") $rc $(tail -n 1 "$DESK/mm.out")"
  check "a workspace whose Metamate window closed adopts the spare one on Z rather than opening one" "1 0 8" \
    "$(awk -F'\t' '$2 == 8 && $3 == "Google Chrome" && $4 !~ / - Google Chrome/' "$SIM/windows" | wc -l | tr -d ' ') $(calls '--app=') $(awk -F'\t' '$1 == 4901 { print $2 }' "$SIM/windows")"
  check "and the two on 3 stay" "3 3" \
    "$(awk -F'\t' '$1 == 4803 || $1 == 4900 { print $2 }' "$SIM/windows" | paste -sd ' ' -)"
  # The chrome rows fill workspace 5's slot with the next unclaimed browser window
  # (6's, then 6 takes 7's...), and the last opens one.
  check "workspace 5's Metamate window is not taken for its Chrome window: it stays, and one browser window opens" "5|1" \
    "$(awk -F'\t' '$1 == 4805 { print $2 }' "$SIM/windows")|$(calls '--new-window')"
  check "every workspace 1-8 has one browser window" "1 2 3 4 5 6 7 8" \
    "$(awk -F'\t' '$3 == "Google Chrome" && $4 ~ / - Google Chrome/ && $2 ~ /^[1-8]$/ { print $2 }' "$SIM/windows" | sort | paste -sd ' ' -)"
  [[ "$(tail -n 1 "$DESK/mm.out")" == "Done." ]] || { echo "--- run output:"; cat "$DESK/mm.out"; } >&2
  fresh_calls
  run_sw > "$DESK/mm2.out" 2>&1 || true
  check "the next run is fast and opens nothing" "fast 0" "$(fast_taken "$DESK/mm2.out") $(calls 'open -na')"
}

groups=(group_steady group_reasons group_warnings group_concurrent group_metamate)
for group in "${groups[@]}"; do
  rm -rf "$TMP/$group"
  cp -Rp "$STEADY_DESK" "$TMP/$group"
  ( use_desk "$TMP/$group"; "$group" ) > "$TMP/$group.report" 2>&1 &
  bg_pids+=" $!"
done
wait
for group in "${groups[@]}"; do
  cat "$TMP/$group.report"
  failed_checks=$((failed_checks + $(grep -c '^  FAIL' "$TMP/$group.report" || true)))
done

if [[ "$failed_checks" -gt 0 ]]; then
  echo "$failed_checks check(s) failed" >&2
  exit 1
fi
echo "startup-windows fast path tests passed"
