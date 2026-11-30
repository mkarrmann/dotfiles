#!/usr/bin/env bash
# End-to-end tests for the sway window orchestration (bin-linux/), run inside a
# private headless compositor. Complements tests/test-sway-windows.sh, which
# covers the pure helpers; this one exercises the actual orchestration and the
# layout postconditions the unit tests cannot see.
#
# Isolation from the live desktop session is the whole design:
#   - WLR_BACKENDS is pinned to headless and the live SWAYSOCK/WAYLAND_DISPLAY
#     are unset before the compositor starts, so it can never take the seat.
#   - Where dbus-run-session is available the whole suite re-runs itself under
#     a private session bus with a private XDG_RUNTIME_DIR, so the compositor
#     sockets, the startup lock and every ghostty stub are fully separated
#     from the live session. (GTK needs a bus to register an application id;
#     without one every stub reports app_id "GTK Application".) Otherwise the
#     real runtime dir is used: the IPC socket is still named by pid, the
#     display number allocated fresh, and the lock keyed by socket.
#   - Every "app" is a ghostty stub launched by absolute path; the real
#     Chrome/Omnigent/Obsidian desktop entries are shadowed by XDG_DATA_DIRS.
#   - Cleanup kills only PIDs read out of the test compositor's own tree.
#
# Skips (exit 0) when the compositor or a stub dependency is unavailable.
set -uo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
for dep in sway swaymsg ghostty foot jq flock zsh curl python3; do
  command -v "$dep" >/dev/null 2>&1 || { echo "SKIP: $dep not found"; exit 0; }
done

TMP="$(mktemp -d)"
if [[ -z "${SWAY_E2E_PRIVATE:-}" ]] && command -v dbus-run-session >/dev/null 2>&1; then
  export SWAY_E2E_PRIVATE=1
  export XDG_RUNTIME_DIR="$TMP/run"; mkdir -m 700 -p "$XDG_RUNTIME_DIR"
  dbus-run-session -- "$BASH" "${BASH_SOURCE[0]}" "$@"; rc=$?
  # Bus activation can FUSE-mount gvfs inside the private runtime dir.
  { command -v fusermount3 || command -v fusermount; } >/dev/null 2>&1 && \
    "$(command -v fusermount3 || command -v fusermount)" -u "$XDG_RUNTIME_DIR/gvfs" 2>/dev/null
  rm -rf "$TMP" 2>/dev/null; exit "$rc"
fi
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
export XDG_CONFIG_HOME="$TMP/config"
echo "runtime dir: $XDG_RUNTIME_DIR ($([[ -n "${SWAY_E2E_PRIVATE:-}" ]] && echo private bus || echo shared))"
unset WAYLAND_DISPLAY DISPLAY SWAYSOCK
SWAY_PID=""

failures=0
pass() { echo "  ok: $*"; }
fail() { echo "  FAIL: $*" >&2; failures=$((failures + 1)); }
check() { if [[ "$2" == "$3" ]]; then pass "$1"; else fail "$1 (expected '$2', got '$3')"; return 1; fi; }

tree() { swaymsg -t get_tree; }
all_pids() { tree | jq -r '[recurse(.nodes[]?,.floating_nodes[]?)|select(.pid!=null)]|.[].pid' | sort -u; }
window_count() { tree | jq '[recurse(.nodes[]?,.floating_nodes[]?)|select(.pid!=null)]|length'; }
# ws_order WS -> "app_id[marks] -> app_id[marks]" in tree order
ws_order() {
  tree | jq -r --arg ws "$1" '
    [.nodes[]|select(.name!="__i3")|.nodes[]?|select(.type=="workspace" and .name==$ws)]|first // {}
    | [recurse(.nodes[]?,.floating_nodes[]?)|select(.pid!=null)]
    | map("\(.app_id)[\(.marks|join(","))]") | join(" -> ")'
}
# largest stack on WS (window count), 0 if none
ws_stacked() {
  tree | jq -r --arg ws "$1" '
    [.nodes[]|.nodes[]?|select(.type=="workspace" and .name==$ws)]|first // {}
    | [recurse(.nodes[]?)|select(.layout=="stacked")|[.nodes[]?|select(.pid!=null)]|length] | max // 0'
}
# ws_shape WS -> "layout[child child ...]" with containers as layout[...], windows as app_id
ws_shape() {
  tree | jq -r --arg ws "$1" '
    [.nodes[]|.nodes[]?|select(.type=="workspace" and .name==$ws)]|first // {}
    | def f: if .pid then .app_id else "\(.layout|sub("split";""))[" + ([.nodes[]|f]|join(" ")) + "]" end;
      "\(.layout|sub("split";""))[" + ([.nodes[]?|f]|join(" ")) + "]"'
}
ws_sidebar_width() { tree | jq -r --arg ws "$1" '[.nodes[]|.nodes[]?|select(.type=="workspace" and .name==$ws)]|first|.nodes[0].rect.width'; }
focused_ws() { swaymsg -t get_workspaces | jq -r '.[]|select(.focused)|.name'; }
ws_layout() { tree | jq -r --arg ws "$1" '[.nodes[]|.nodes[]?|select(.type=="workspace" and .name==$ws)]|first|.layout // "none"'; }
ws_floating() { tree | jq -r --arg ws "$1" '[.nodes[]|.nodes[]?|select(.type=="workspace" and .name==$ws)]|first // {} | [.floating_nodes[]?|recurse(.nodes[]?)|select(.pid!=null)|.id]|join(",")'; }
id_by_mark() { tree | jq -r --arg m "$1" '[recurse(.nodes[]?,.floating_nodes[]?)|select(.pid!=null and (.marks|index($m)))]|first|.id // empty'; }
id_by_app() { tree | jq -r --arg a "$1" '[recurse(.nodes[]?,.floating_nodes[]?)|select(.pid!=null and .app_id==$a)]|first|.id // empty'; }
ws_of_id() { tree | jq -r --argjson i "$1" '[.nodes[]|.nodes[]?|select(.type=="workspace")|.name as $w|[recurse(.nodes[]?,.floating_nodes[]?)]|.[]|select(.id==$i)|$w]|first // empty'; }
title_of() { tree | jq -r --argjson i "$1" '[recurse(.nodes[]?,.floating_nodes[]?)|select(.id==$i)]|first|.name // empty'; }
marks_of() { tree | jq -r --argjson i "$1" '[recurse(.nodes[]?,.floating_nodes[]?)|select(.id==$i)]|first|.marks|join(",")'; }
# close_window ID -- kill the window's process and wait for it to go
close_window() {
  kill "$(tree | jq -r --argjson i "$1" '[recurse(.nodes[]?,.floating_nodes[]?)|select(.id==$i)]|first|.pid')" 2>/dev/null
  for _ in $(seq 1 20); do [[ -z "$(ws_of_id "$1")" ]] && break; sleep 0.25; done
}

reset_windows() {
  local pids i
  pids=$(all_pids); [[ -n "$pids" ]] && kill $pids 2>/dev/null
  for i in $(seq 1 20); do [[ "$(window_count)" == 0 ]] && break; sleep 0.3; done
  pids=$(all_pids); [[ -n "$pids" ]] && kill -9 $pids 2>/dev/null
  rm -f "$TMP/count."* "$TMP/alpha.ran"
}

T3_SERVER_PIDS=()
cleanup() {
  [[ ${#T3_SERVER_PIDS[@]} -eq 0 ]] || kill "${T3_SERVER_PIDS[@]}" 2>/dev/null
  if [[ -n "$SWAY_PID" ]] && kill -0 "$SWAY_PID" 2>/dev/null; then
    local pids; pids=$(all_pids 2>/dev/null); [[ -n "$pids" ]] && kill -9 $pids 2>/dev/null
    swaymsg exit >/dev/null 2>&1; sleep 0.5
    kill -9 "$SWAY_PID" 2>/dev/null
  fi
  rm -rf "$TMP"
}
trap cleanup EXIT

# ── compositor ─────────────────────────────────────────────────────────
cat > "$TMP/sway.conf" <<'CONF'
output HEADLESS-1 mode 1920x1080
for_window [title="^Omnigent Update$"] floating enable, move scratchpad
CONF
WLR_BACKENDS=headless WLR_RENDERER=pixman WLR_LIBINPUT_NO_DEVICES=1 LIBGL_ALWAYS_SOFTWARE=1 \
  sway -c "$TMP/sway.conf" >"$TMP/sway.log" 2>&1 </dev/null &
SWAY_PID=$!
export SWAYSOCK="$XDG_RUNTIME_DIR/sway-ipc.$(id -u).$SWAY_PID.sock"
for _ in $(seq 1 40); do swaymsg -t get_version >/dev/null 2>&1 && break; sleep 0.25; done
swaymsg -t get_version >/dev/null 2>&1 || { echo "SKIP: headless sway did not start (see $TMP/sway.log)"; cat "$TMP/sway.log" | tail -5; exit 0; }
swaymsg exec -- "sh -c 'echo \$WAYLAND_DISPLAY > $TMP/wd'" >/dev/null
for _ in $(seq 1 20); do [[ -s "$TMP/wd" ]] && break; sleep 0.25; done
export WAYLAND_DISPLAY; WAYLAND_DISPLAY="$(cat "$TMP/wd")"
[[ -n "$WAYLAND_DISPLAY" ]] || { echo "SKIP: could not discover the test WAYLAND_DISPLAY"; exit 0; }
echo "headless sway pid=$SWAY_PID display=$WAYLAND_DISPLAY"

# ── stubs ──────────────────────────────────────────────────────────────
# Each stub is a ghostty window whose class carries the identity the real app
# would present. Chrome and Omnigent get a distinct class per launch so the
# order windows were created in is visible in assertions.
mkdir -p "$TMP/bin" "$TMP/data/applications"
stub() { # NAME CLASS_EXPR
  cat > "$TMP/bin/$1" <<EOF
#!/bin/bash
n=\$(( \$(cat "$TMP/count.$1" 2>/dev/null || echo 0) + 1 )); echo "\$n" > "$TMP/count.$1"
exec ghostty --class=$2 -e sleep 600
EOF
  chmod +x "$TMP/bin/$1"
}
stub chrome-stub    'google-chrome.stub$n'
stub chrome-fixed   'google-chrome.fixed'
stub omnigent-stub  'Omnigent.stub$n'
stub obsidian-stub  'obsidian.stub'
cat > "$TMP/bin/wtype" <<EOF
#!/bin/bash
# Stand-in for the accelerator: the stub has no menu, so emulate Ctrl+Shift+N.
setsid "$TMP/bin/omnigent-stub" >/dev/null 2>&1 &
EOF
chmod +x "$TMP/bin/wtype"
printf '[Desktop Entry]\nExec=%s %%U\nType=Application\n' "$TMP/bin/omnigent-stub" > "$TMP/data/applications/omnigent-desktop-electron.desktop"
printf '[Desktop Entry]\nExec=%s %%U\nType=Application\n' "$TMP/bin/obsidian-stub"  > "$TMP/data/applications/obsidian.desktop"
# T3 Code. The Chrome stand-in maps a foot window the way Chrome maps an --app
# window: app_id chrome-<host>_<path>-Default, titled T3 Code's way when the
# server answered and with the host (Chrome's error page) when it did not
# (STUB_APP_ID and STUB_TITLE override both). Its command line carries
# --user-data-dir, the one thing startup-windows knows the window by, the way a
# real Chrome browser's does: inside one space-joined string, which is what
# Chrome leaves after rewriting its process title. `t3 pair` mints numbered
# tokens; `systemctl --user is-enabled t3@NAME` answers from $TMP/t3-enabled, and every
# other systemctl call (app-scope's) goes to the real one as before. The T3
# Code server both t3 rows share is a python http.server on T3_BASE+1
# answering T3 Code's descriptor route, and `t3 pair` mints tokens only
# against that server's state (T3CODE_HOME=$TMP/t3-homes/stub), as the real one
# reaches only the server whose state it is given. The scope command stands in for
# bin/t3-window-scope, which needs a real Chrome (tests/test-sway-windows.sh
# covers its state merge): it logs its arguments and fails while
# $TMP/t3-scope-fails exists.
cat > "$TMP/bin/t3-chrome-stub" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$TMP/t3-chrome.log"
for a; do case "\$a" in --app=*) url=\${a#*=} ;; esac; done
rest=\${url#http://}; host=\${rest%%[:/]*}; port=\${rest#*:}; port=\${port%%/*}
path=/\${rest#*/}; path=\${path%%#*}
title=\$host
curl -sf --noproxy '*' -o /dev/null -m 2 "http://127.0.0.1:\$port/.well-known/t3/environment" && title="T3 Code (Beta)"
exec -a "/opt/google/chrome/chrome \$*" foot --app-id="\${STUB_APP_ID:-chrome-\${host}_\${path//\//_}-Default}" \\
  --title="\${STUB_TITLE:-\$title}" -- "$TMP/bin/t3-page"
EOF
printf '#!/bin/sh\nexec sleep 600\n' > "$TMP/bin/t3-page"
cat > "$TMP/bin/t3-stub" <<EOF
#!/bin/bash
[[ "\$T3CODE_HOME" == "$TMP/t3-homes/stub" ]] || { echo "No running T3 Code server found." >&2; exit 1; }
echo "\$T3CODE_HOME \$*" >> "$TMP/t3-pair.log"
n=\$(( \$(cat "$TMP/count.t3-pair" 2>/dev/null || echo 0) + 1 )); echo "\$n" > "$TMP/count.t3-pair"
printf 'Pairing with stub.\n\nToken: STUBTOKEN%s\nExpires: never\n' "\$n"
EOF
cat > "$TMP/bin/systemctl" <<EOF
#!/bin/bash
if [[ " \$* " == *" is-enabled "* ]]; then
  unit=\${*: -1}; name=\${unit#t3@}; name=\${name%.service}
  grep -qx -- "\$name" "$TMP/t3-enabled" 2>/dev/null
  exit
fi
exec $(command -v systemctl || echo false) "\$@"
EOF
cat > "$TMP/bin/t3-scope-stub" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$TMP/t3-scope.log"
[[ ! -e "$TMP/t3-scope-fails" ]] || { echo "t3-window-scope: no page to scope" >&2; exit 1; }
EOF
chmod +x "$TMP/bin/t3-chrome-stub" "$TMP/bin/t3-page" "$TMP/bin/t3-stub" "$TMP/bin/systemctl" "$TMP/bin/t3-scope-stub"
mkdir -p "$TMP/t3-www/.well-known/t3"
echo '{"serverVersion":"stub"}' > "$TMP/t3-www/.well-known/t3/environment"
start_t3_server() { # PORT
  python3 -m http.server --bind 127.0.0.1 --directory "$TMP/t3-www" "$1" >/dev/null 2>&1 &
  T3_SERVER_PIDS[$1]=$!
  for _ in $(seq 1 40); do curl -sf -o /dev/null "http://127.0.0.1:$1/.well-known/t3/environment" && return 0; sleep 0.1; done
  return 1
}
stop_t3_server() { # PORT
  kill "${T3_SERVER_PIDS[$1]}" 2>/dev/null; wait "${T3_SERVER_PIDS[$1]}" 2>/dev/null; unset "T3_SERVER_PIDS[$1]"
}
# Four free consecutive ports for the stand-in servers, well away from the live
# one on 3780.
T3_BASE=$(python3 -c '
import random, socket
while True:
    base = random.randrange(20000, 60000)
    try:
        for port in range(base + 1, base + 5):
            socket.create_server(("127.0.0.1", port)).close()
        print(base); break
    except OSError:
        pass')

# The workspace-1 terminal command is hostile to every layer between the
# table and zsh on purpose: `;` (sway's own command separator, which once cut
# the real command in half), both quote kinds, a backslash, a non-ASCII
# character. Truncated or re-quoted anywhere, zsh fails to parse it and the
# marker is never written. The marker's content records whether the startup
# lock's environment marker leaked into the launched process.
HOSTILE_CMD="true 'a b' \"c;d\" \\; — ; echo \"\${SWAY_STARTUP_WINDOWS_LOCKED:-unset}\" > alpha.ran; sleep 600"

layout_main() {
  cat > "$TMP/layout.sh" <<EOF
WORKSPACES=(
  $(printf '%q' "1|term|alpha|$TMP|$HOSTILE_CMD")
  "1|chrome"
  "1|omnigent"
  "2|term|beta|~|sleep 600"
  "2|chrome"
  "2|omnigent"
)
DASHBOARD_WS=${1:-9}
DASHBOARD_PANES=("obsidian.stub|__desktop_entry__ obsidian.desktop" "orchest-overview|__orchest__|30")
CHROME_CMD=("$TMP/bin/chrome-stub")
OMNIGENT_NEW_WINDOW_MIN_VERSION=""
ORCHEST_ENABLED=false
EOF
}
layout_retired() {   # slot "1|chrome" deleted, terminal slot alpha renamed to gamma
  cat > "$TMP/layout.sh" <<EOF
WORKSPACES=(
  "1|term|gamma|~|sleep 600"
  "1|omnigent"
  "2|term|beta|~|sleep 600"
  "2|chrome"
  "2|omnigent"
)
DASHBOARD_WS=9
DASHBOARD_PANES=("obsidian.stub|__desktop_entry__ obsidian.desktop")
CHROME_CMD=("$TMP/bin/chrome-stub")
OMNIGENT_NEW_WINDOW_MIN_VERSION=""
ORCHEST_ENABLED=false
EOF
}
layout_prefix() {    # custom terminal app_id prefix
  cat > "$TMP/layout.sh" <<EOF
TERM_APP_ID_PREFIX="custom.term."
WORKSPACES=(
  "1|term|alpha|~|sleep 600"
  "1|chrome"
  "1|omnigent"
)
DASHBOARD_WS=9
DASHBOARD_PANES=()
CHROME_CMD=("$TMP/bin/chrome-stub")
OMNIGENT_NEW_WINDOW_MIN_VERSION=""
ORCHEST_ENABLED=false
EOF
}
layout_steal() {
  cat > "$TMP/layout.sh" <<EOF
WORKSPACES=(
  "1|term|alpha|~|sleep 600"
  "1|chrome"
)
DASHBOARD_WS=9
DASHBOARD_PANES=("google-chrome.fixed|$TMP/bin/chrome-fixed")
CHROME_CMD=("$TMP/bin/chrome-fixed")
ORCHEST_ENABLED=false
EOF
}

run_startup() {
  PATH="$TMP/bin:$PATH" XDG_DATA_HOME="$TMP/data" XDG_DATA_DIRS="$TMP/data" \
  SWAY_WINDOWS_LAYOUT="$TMP/layout.sh" \
    "$ROOT/bin-linux/startup-windows" "$@" >"$TMP/run.log" 2>&1
  local rc=$?
  # A run that bowed out to a lock did nothing; every assertion after it
  # would be checking stale state. Treat it as its own failure.
  if grep -q "already running" "$TMP/run.log"; then
    fail "startup-windows refused to run: lock still held (leaked to a child?)"
    return 99
  fi
  return "$rc"
}
run_arrange() { "$ROOT/bin-linux/arrange-workspaces" "$@" >"$TMP/arrange.log" 2>&1; }
show_log() { sed 's/^/      | /' "$1" | tail -12; }

WS1_EXPECT='sway-ws.term.alpha[] -> google-chrome.stub1[sw:1:chrome] -> Omnigent.stub1[sw:1:omnigent]'
WS2_EXPECT='sway-ws.term.beta[] -> google-chrome.stub2[sw:2:chrome] -> Omnigent.stub2[sw:2:omnigent]'

# ── 0. dry run ─────────────────────────────────────────────────────────
echo "== --dry-run =="
layout_main
run_startup --dry-run; rc=$?
check "exits 0" "0" "$rc"
check "creates nothing" "0" "$(window_count)"
grep -q "DRY-RUN launch" "$TMP/run.log" && pass "prints the plan" || fail "no plan printed"

# ── 1. fresh build ─────────────────────────────────────────────────────
echo "== fresh build =="
run_startup; rc=$?
check "exits 0 with no warnings" "0" "$rc"; [[ "$rc" == 0 ]] || show_log "$TMP/run.log"
check "workspace 1 order and claims" "$WS1_EXPECT" "$(ws_order 1)"
check "workspace 2 order and claims" "$WS2_EXPECT" "$(ws_order 2)"
check "workspace 1 is one stack of 3" "3" "$(ws_stacked 1)"
check "workspace 2 is one stack of 3" "3" "$(ws_stacked 2)"
check "dashboard holds the pane, claimed" "obsidian.stub[sw:9:obsidian.stub]" "$(ws_order 9)"
check "dashboard is laid out side by side, not stacked" "0" "$(ws_stacked 9)"
grep -q '^\[dash:orchest-overview\] Orchest is not enabled; skipping' "$TMP/run.log" \
  && pass "the Overview pane row is inert without Orchest" || fail "the Overview pane was not skipped cleanly"
grep -q 'WARNING.*orchest-overview' "$TMP/run.log" && fail "the inert Overview row produced a warning" || pass "and produced no warning"
grep -q 'NOTE: one output active; the dashboard is workspace 9' "$TMP/run.log" \
  && pass "single-output fallback is reported" || fail "no single-output NOTE in the run log"
for _ in $(seq 1 40); do [[ -s "$TMP/alpha.ran" ]] && break; sleep 0.25; done
[[ -s "$TMP/alpha.ran" ]] && pass "terminal command ran intact through every launch layer" \
                          || fail "terminal command never ran (truncated or re-quoted on the way to zsh?)"
check "launched terminal did not inherit the startup lock marker" "unset" "$(cat "$TMP/alpha.ran" 2>/dev/null)"
grep -q '^\[omnigent:2\] creating' "$TMP/run.log" && \
  [[ "$(grep -n -E '^\[(term:beta|chrome:2|omnigent:2)\]' "$TMP/run.log" | tail -1)" == *"[omnigent:2]"* ]] \
  && pass "Omnigent slots are reconciled after every other slot" \
  || fail "Omnigent slots were not reconciled last: $(grep -n -E '^\[(term|chrome|omnigent):' "$TMP/run.log" | tr '\n' ' ')"

# ── 2. idempotent ──────────────────────────────────────────────────────
echo "== idempotent re-run =="
before=$(window_count); run_startup; rc=$?
check "re-run exits 0" "0" "$rc"
check "re-run creates no windows" "$before" "$(window_count)"
check "workspace 1 unchanged" "$WS1_EXPECT" "$(ws_order 1)"

# ── 3. self-healing ────────────────────────────────────────────────────
echo "== self-healing =="
swaymsg "[con_id=$(id_by_mark sw:1:chrome)] move container to workspace 7" >/dev/null
swaymsg "[con_id=$(id_by_app sway-ws.term.beta)] move container to workspace 7" >/dev/null
sleep 0.5; run_startup
check "displaced claimed window returns to its workspace, in order" "$WS1_EXPECT" "$(ws_order 1)"
check "displaced terminal returns to its workspace, in order" "$WS2_EXPECT" "$(ws_order 2)"
check "nothing left on workspace 7" "" "$(ws_order 7)"

# ── 4. stray sweep ─────────────────────────────────────────────────────
echo "== stray sweep =="
swaymsg "workspace 2" >/dev/null
swaymsg exec -- "ghostty --class=intruder.app -e sleep 600" >/dev/null
for _ in $(seq 1 20); do [[ -n "$(id_by_app intruder.app)" ]] && break; sleep 0.25; done
run_startup
check "an unmanaged window on a managed workspace is swept to Z" "Z" "$(ws_of_id "$(id_by_app intruder.app)")"
check "workspace 2 intact after the sweep" "$WS2_EXPECT" "$(ws_order 2)"

# ── 5. floating repair (arranger) ──────────────────────────────────────
echo "== floating managed window =="
cid=$(id_by_mark sw:1:chrome)
swaymsg "[con_id=$cid] floating enable" >/dev/null; sleep 0.3
check "setup: the window is floating" "$cid" "$(ws_floating 1)"
run_arrange --dashboard-ws 9 1 2 9; rc=$?
check "arranger exits 0" "0" "$rc"; [[ "$rc" == 0 ]] || show_log "$TMP/arrange.log"
grep -q '^\[1\] rebuilding' "$TMP/arrange.log" && pass "workspace 1 was rebuilt" || fail "workspace 1 was not rebuilt"
grep -q '^\[2\] stack of 3' "$TMP/arrange.log" && pass "workspace 2 was left alone" || fail "workspace 2 was rebuilt for nothing"
check "the window is tiled again" "" "$(ws_floating 1)"
check "and back in the stack, in order" "$WS1_EXPECT" "$(ws_order 1)"
check "stack is whole again" "3" "$(ws_stacked 1)"

# ── 6. --no-dashboard ──────────────────────────────────────────────────
echo "== --no-dashboard =="
oid=$(id_by_mark sw:9:obsidian.stub)
swaymsg "[con_id=$oid] move container to workspace 2" >/dev/null; sleep 0.3
check "setup: pane moved to workspace 2" "2" "$(ws_of_id "$oid")"
run_startup --no-dashboard; rc=$?
check "exits 0" "0" "$rc"
check "the dashboard pane is left where it was" "2" "$(ws_of_id "$oid")" || show_log "$TMP/run.log"
run_startup
check "a normal run brings it back" "9" "$(ws_of_id "$oid")"

# ── 6b. slots removed or renamed retire their windows ──────────────────
echo "== retired slots =="
old_chrome=$(id_by_mark sw:1:chrome); old_term=$(id_by_app sway-ws.term.alpha)
layout_retired; run_startup; rc=$?
check "exits 0" "0" "$rc"; [[ "$rc" == 0 ]] || show_log "$TMP/run.log"
check "the deleted chrome slot's window is swept to Z" "Z" "$(ws_of_id "$old_chrome")"
check "and its stale claim is removed" "" "$(tree | jq -r --argjson i "$old_chrome" '[recurse(.nodes[]?,.floating_nodes[]?)|select(.id==$i)]|first|.marks|join(",")')"
check "the renamed terminal slot's old window is swept to Z" "Z" "$(ws_of_id "$old_term")"
check "workspace 1 holds the new terminal and its remaining slot, in order" \
  "sway-ws.term.gamma[] -> Omnigent.stub1[sw:1:omnigent]" "$(ws_order 1)"
check "workspace 2 untouched" "$WS2_EXPECT" "$(ws_order 2)"

# ── 6c. a custom terminal prefix reaches the arranger ──────────────────
echo "== TERM_APP_ID_PREFIX override =="
reset_windows; layout_prefix
run_startup; rc=$?
check "exits 0" "0" "$rc"; [[ "$rc" == 0 ]] || show_log "$TMP/run.log"
check "custom-prefix terminal is placed and ordered first" \
  "custom.term.alpha[] -> google-chrome.stub1[sw:1:chrome] -> Omnigent.stub1[sw:1:omnigent]" "$(ws_order 1)"
check "and is part of the stack" "3" "$(ws_stacked 1)"

# ── 7. dashboard must not steal a claimed window ───────────────────────
echo "== dashboard pane vs a claimed window of the same app =="
reset_windows; layout_steal
run_startup; rc=$?
check "exits 0" "0" "$rc"; [[ "$rc" == 0 ]] || show_log "$TMP/run.log"
w1=$(id_by_mark sw:1:chrome); w9=$(id_by_mark sw:9:google-chrome.fixed)
check "workspace 1 keeps its Chrome" "1" "$(ws_of_id "${w1:-0}")"
check "the dashboard got a window of its own" "9" "$(ws_of_id "${w9:-0}")"
[[ -n "$w1" && -n "$w9" && "$w1" != "$w9" ]] && pass "two distinct windows" || fail "expected two distinct windows (ws1=$w1 ws9=$w9)"

# ── 8. a relocated dashboard is still laid out as a dashboard ──────────
echo "== DASHBOARD_WS override =="
reset_windows; layout_main 8
run_startup; rc=$?
check "exits 0" "0" "$rc"; [[ "$rc" == 0 ]] || show_log "$TMP/run.log"
check "pane lands on workspace 8" "obsidian.stub[sw:8:obsidian.stub]" "$(ws_order 8)"
check "workspace 8 is not stacked like a standard workspace" "0" "$(ws_stacked 8)"
check "standard workspaces unaffected" "3" "$(ws_stacked 1)"

# ── 9. Orchest windows, late windows, keyboard moves ───────────────────
# The stub is a foot window titled the way Orchest titles its workspace
# windows. startup-windows no longer opens sidebars, so it sweeps one, stale
# sidebar mark and all; the arranger's sidebar branch is dormant but still
# exercised below by arranging directly.
echo "== Orchest workspace windows are swept =="
reset_windows; layout_main
run_startup; rc=$?
check "setup: fresh build" "0" "$rc"; [[ "$rc" == 0 ]] || show_log "$TMP/run.log"
swaymsg "workspace 1" >/dev/null
swaymsg "[app_id=Omnigent.stub1] focus" >/dev/null
foot --app-id=orchest.stub --title='Workspace — Orchest [abcd0001]' sleep 600 >/dev/null 2>&1 &
for _ in $(seq 1 20); do [[ -n "$(id_by_app orchest.stub)" ]] && break; sleep 0.25; done
sid=$(id_by_app orchest.stub)
check "setup: the Orchest stub is on workspace 1" "1" "$(ws_of_id "$sid")"
swaymsg "[con_id=$sid] mark --add sw:1:orchest" >/dev/null
swaymsg "workspace 2" >/dev/null
run_startup; rc=$?
check "exits 0" "0" "$rc"; [[ "$rc" == 0 ]] || show_log "$TMP/run.log"
check "an Orchest workspace window is swept" "Z" "$(ws_of_id "$sid")"
check "and its stale sidebar mark removed" "" "$(marks_of "$sid")"
check "workspace 1 is a bare stack" "h[stacked[sway-ws.term.alpha google-chrome.stub1 Omnigent.stub1]]" "$(ws_shape 1)"

echo "== dormant: arrange-workspaces still builds sidebar | stack =="
swaymsg "[con_id=$sid] move container to workspace 1" >/dev/null
swaymsg "[con_id=$sid] mark --add sw:1:orchest" >/dev/null
run_arrange 1; rc=$?
check "exits 0" "0" "$rc"; [[ "$rc" == 0 ]] || show_log "$TMP/arrange.log"
check "workspace 1 is sidebar | stack" "h[orchest.stub stacked[sway-ws.term.alpha google-chrome.stub1 Omnigent.stub1]]" "$(ws_shape 1)"
check "the sidebar keeps the 300px floor on a 1920px output" "300" "$(ws_sidebar_width 1)"

echo "== a window opened beside the sidebar joins the stack (sway-auto-stack) =="
SWAY_WINDOWS_LAYOUT="$TMP/layout.sh" "$ROOT/bin-linux/sway-auto-stack" >"$TMP/auto-stack.log" 2>&1 &
AUTO_PID=$!; sleep 0.5
swaymsg "workspace 1" >/dev/null; swaymsg "[con_id=$sid] focus" >/dev/null
swaymsg exec -- "ghostty --class=late.app -e sleep 600" >/dev/null
for _ in $(seq 1 20); do [[ -n "$(id_by_app late.app)" ]] && break; sleep 0.25; done
for _ in $(seq 1 12); do [[ "$(ws_shape 1)" == *"late.app]]" ]] && break; sleep 0.25; done
check "the late window was moved into the stack" "h[orchest.stub stacked[sway-ws.term.alpha google-chrome.stub1 Omnigent.stub1 late.app]]" "$(ws_shape 1)"
kill "$(tree | jq -r '[recurse(.nodes[]?,.floating_nodes[]?)|select(.app_id=="late.app")]|first|.pid')" 2>/dev/null
for _ in $(seq 1 20); do [[ -z "$(id_by_app late.app)" ]] && break; sleep 0.25; done
# The orchest slot's T3 Code window has "orchest" in its browser's profile path
# and URL. sway-auto-stack must stack it like any window, not spare it as an
# Orchest window.
swaymsg "[con_id=$sid] focus" >/dev/null
"$TMP/bin/t3-chrome-stub" --no-first-run "--user-data-dir=$HOME/.t3-workspace-chrome/orchest" \
  "--app=http://orchest.t3.localhost:9/" >/dev/null 2>&1 &
for _ in $(seq 1 20); do [[ -n "$(id_by_app chrome-orchest.t3.localhost__-Default)" ]] && break; sleep 0.25; done
for _ in $(seq 1 12); do [[ "$(ws_shape 1)" == *"chrome-orchest.t3.localhost__-Default]]" ]] && break; sleep 0.25; done
check "the orchest slot's T3 Code window was moved into the stack" \
  "h[orchest.stub stacked[sway-ws.term.alpha google-chrome.stub1 Omnigent.stub1 chrome-orchest.t3.localhost__-Default]]" "$(ws_shape 1)"
close_window "$(id_by_app chrome-orchest.t3.localhost__-Default)"
swaymsg "workspace 7" >/dev/null
swaymsg exec -- "ghostty --class=loose.app -e sleep 600" >/dev/null
for _ in $(seq 1 20); do [[ -n "$(id_by_app loose.app)" ]] && break; sleep 0.25; done
sleep 1
check "a window on a workspace without a stack is left alone" "h[loose.app]" "$(ws_shape 7)"
kill "$(tree | jq -r '[recurse(.nodes[]?,.floating_nodes[]?)|select(.app_id=="loose.app")]|first|.pid')" 2>/dev/null
kill "$AUTO_PID" 2>/dev/null; wait "$AUTO_PID" 2>/dev/null

echo "== Alt+Shift+N (sway-move-to-workspace) =="
swaymsg "workspace 1" >/dev/null
cid=$(id_by_mark sw:1:chrome); swaymsg "[con_id=$cid] focus" >/dev/null
SWAY_WINDOWS_LAYOUT="$TMP/layout.sh" "$ROOT/bin-linux/sway-move-to-workspace" 2 >"$TMP/move.log" 2>&1; rc=$?
check "exits 0" "0" "$rc"; [[ "$rc" == 0 ]] || show_log "$TMP/move.log"
check "the window moved to workspace 2" "2" "$(ws_of_id "$cid")"
check "and joined workspace 2's stack, after its own windows" "h[stacked[sway-ws.term.beta google-chrome.stub2 Omnigent.stub2 google-chrome.stub1]]" "$(ws_shape 2)"
check "workspace 1 is still sidebar | stack" "h[orchest.stub stacked[sway-ws.term.alpha Omnigent.stub1]]" "$(ws_shape 1)"
check "focus stayed on the source workspace" "1" "$(focused_ws)"
run_startup
check "the next rebuild brings the claimed window home (and sweeps the sidebar)" "$WS1_EXPECT" "$(ws_order 1)"
check "and workspace 2 is back to its own three" "3" "$(ws_stacked 2)"
swaymsg "workspace 1" >/dev/null; swaymsg "[con_id=$cid] focus" >/dev/null
SWAY_WINDOWS_LAYOUT="$TMP/layout.sh" "$ROOT/bin-linux/sway-move-to-workspace" Z >"$TMP/move.log" 2>&1
check "moving to the overflow workspace arranges nothing there" "0" "$(grep -c '^\[Z\]' "$TMP/move.log")"
check "the moved window is on Z" "Z" "$(ws_of_id "$cid")"
run_startup

echo "== Overview pane on the dashboard =="
# The pane is provided by orchest-open-workspaces (a mark), never launched
# by the dashboard pass; here a foot window stands in for the Overview.
run_startup
swaymsg "workspace 9" >/dev/null
foot --app-id=overview.stub --title='Orchest' sleep 600 >/dev/null 2>&1 &
for _ in $(seq 1 20); do [[ -n "$(id_by_app overview.stub)" ]] && break; sleep 0.25; done
ovid=$(id_by_app overview.stub)
swaymsg "[con_id=$ovid] mark --add sw:9:orchest-overview" >/dev/null
swaymsg "[con_id=$ovid] move container to workspace 3" >/dev/null; sleep 0.3
run_startup; rc=$?
check "exits 0" "0" "$rc"; [[ "$rc" == 0 ]] || show_log "$TMP/run.log"
check "the marked Overview is brought to the dashboard" "9" "$(ws_of_id "$ovid")"
check "panes follow the table order: Obsidian then Overview" "h[obsidian.stub overview.stub]" "$(ws_shape 9)"
check "the Overview takes 30% of a 1920px dashboard" "576" "$(tree | jq -r --argjson i "$ovid" '[recurse(.nodes[]?)|select(.id==$i)]|first|.rect.width')"
swaymsg "[con_id=$ovid] swap container with con_id $(id_by_mark sw:9:obsidian.stub)" >/dev/null
swaymsg "[con_id=$ovid] resize set width 900 px" >/dev/null; sleep 0.2
# A standalone arrange is told the table the way startup-windows tells it.
DASHBOARD_ORDER="obsidian.stub orchest-overview" DASHBOARD_WIDTHS="orchest-overview:30" run_arrange --dashboard-ws 9 9; rc=$?
check "arranger exits 0" "0" "$rc"; [[ "$rc" == 0 ]] || show_log "$TMP/arrange.log"
check "a standalone arrange restores the order and width" "h[obsidian.stub overview.stub]" "$(ws_shape 9)"
check "width restored" "576" "$(tree | jq -r --argjson i "$ovid" '[recurse(.nodes[]?)|select(.id==$i)]|first|.rect.width')"
kill "$(tree | jq -r --argjson i "$ovid" '[recurse(.nodes[]?)|select(.id==$i)]|first|.pid')" 2>/dev/null
for _ in $(seq 1 20); do [[ -z "$(id_by_app overview.stub)" ]] && break; sleep 0.25; done

echo "== a workspace whose name has spaces (marks must be quoted) =="
swaymsg 'workspace "7: code"' >/dev/null
foot --app-id=named.one sleep 600 >/dev/null 2>&1 &
foot --app-id=named.two sleep 600 >/dev/null 2>&1 &
for _ in $(seq 1 20); do [[ -n "$(id_by_app named.one)" && -n "$(id_by_app named.two)" ]] && break; sleep 0.25; done
run_arrange --dashboard-ws 9 "7: code"; rc=$?
check "arranger exits 0" "0" "$rc"; [[ "$rc" == 0 ]] || show_log "$TMP/arrange.log"
check "the stack is built and marked" "sw:7: code:stack" "$(tree | jq -r '[recurse(.nodes[]?)|select(.type=="workspace" and .name=="7: code")]|first|.nodes[0].marks|join(",")')"
kill "$(tree | jq -r '[recurse(.nodes[]?,.floating_nodes[]?)|select(.app_id=="named.one" or .app_id=="named.two")]|.[].pid' | tr '\n' ' ')" 2>/dev/null

# ── 10. T3 Code windows ────────────────────────────────────────────────
# Workspace 1's server answers; workspace 2's is not enabled at first, then
# enabled with nothing listening. The t3 row precedes the Chrome and Omnigent
# rows, so the T3 Code window is the oldest of them: the layout must still put
# it last.
layout_t3() {
  cat > "$TMP/layout.sh" <<EOF
WORKSPACES=(
  "1|term|alpha|$TMP|sleep 600"
  "1|t3"
  "1|chrome"
  "1|omnigent"
  "2|term|beta|~|sleep 600"
  "2|t3"
)
DASHBOARD_WS=9
DASHBOARD_PANES=()
CHROME_CMD=("$TMP/bin/chrome-stub")
OMNIGENT_NEW_WINDOW_MIN_VERSION=""
ORCHEST_ENABLED=false
T3_SERVER=stub
T3_PORT=$((T3_BASE + 1))
T3_CHROME_CMD=("$TMP/bin/t3-chrome-stub" --no-first-run --no-default-browser-check)
T3_CHROME_PROFILES_DIR="$TMP/t3-chrome"
T3_BIN="$TMP/bin/t3-stub"
T3_HOMES_DIR="$TMP/t3-homes"
T3_SERVER_WAIT=2
T3_SCOPE_CMD=("$TMP/bin/t3-scope-stub")
EOF
}
echo "== T3 Code windows =="
reset_windows; layout_t3
: > "$TMP/t3-chrome.log"; : > "$TMP/t3-pair.log"; : > "$TMP/t3-scope.log"; echo stub > "$TMP/t3-enabled"
T3_PORT=$((T3_BASE + 1))
start_t3_server "$T3_PORT" || fail "setup: the stand-in T3 Code server did not start"
T3_APP="chrome-alpha.t3.localhost__pair-Default"
# t3_launches -> "PROFILE APP_URL" per Chrome launch the stub logged.
t3_launches() {
  local line a profile app
  local -a args
  while IFS= read -r line; do
    profile=""; app=""
    read -ra args <<< "$line"
    for a in "${args[@]}"; do
      case "$a" in --user-data-dir=*) profile=${a#*=} ;; --app=*) app=${a#*=} ;; esac
    done
    echo "$profile $app"
  done < "$TMP/t3-chrome.log"
}
# planned_t3_launch SLOT -> whether the dry run's plan opens SLOT's /pair in SLOT's profile
planned_t3_launch() {
  grep -F "DRY-RUN launch (app.slice): $TMP/bin/t3-chrome-stub " "$TMP/run.log" \
    | grep -F -- " --user-data-dir=$TMP/t3-chrome/$1 " | grep -qF -- " --app=http://$1.t3.localhost:$T3_PORT/pair#token="
}
T3_SCOPE="$TMP/t3-chrome/alpha http://alpha.t3.localhost:$T3_PORT $TMP"
T3_SCOPE_BETA="$TMP/t3-chrome/beta http://beta.t3.localhost:$T3_PORT $HOME"
WS1_T3_EXPECT="sway-ws.term.alpha[] -> google-chrome.stub1[sw:1:chrome] -> Omnigent.stub1[sw:1:omnigent] -> ${T3_APP}[sw:1:t3]"
WS2_T3_EXPECT="sway-ws.term.beta[] -> chrome-beta.t3.localhost__pair-Default[sw:2:t3]"

run_startup --dry-run; rc=$?
check "a dry run exits 0" "0" "$rc"; [[ "$rc" == 0 ]] || show_log "$TMP/run.log"
check "opens nothing" "0" "$(window_count)"
check "mints no token" "" "$(cat "$TMP/t3-pair.log")"
planned_t3_launch alpha && planned_t3_launch beta \
  && pass "and prints a T3 Code launch per row, both on the one server" || fail "missing a T3 Code launch in the plan"
grep -qF "DRY-RUN scope it to $TMP: $TMP/bin/t3-scope-stub $T3_SCOPE" "$TMP/run.log" \
  && grep -qF "DRY-RUN scope it to $HOME: $TMP/bin/t3-scope-stub $T3_SCOPE_BETA" "$TMP/run.log" \
  && pass "and the scope each new window would get" || fail "missing a scope step in the plan"
check "scopes nothing" "" "$(cat "$TMP/t3-scope.log")"

run_startup; rc=$?
check "a fresh build exits 0 with no warnings" "0" "$rc"; [[ "$rc" == 0 ]] || show_log "$TMP/run.log"
check "workspace 1's T3 Code window is claimed and last in its stack" "$WS1_T3_EXPECT" "$(ws_order 1)"
check "workspace 1 is one stack of 4" "4" "$(ws_stacked 1)"
check "workspace 2 gets its own window, on the same server" "$WS2_T3_EXPECT" "$(ws_order 2)"
t3id=$(id_by_mark sw:1:t3); t3id2=$(id_by_mark sw:2:t3)
check "its page loaded" "T3 Code (Beta)" "$(title_of "${t3id:-0}")"
grep -q "^Sweeping stray window ${t3id:-0} " "$TMP/run.log" && fail "the sweep moved the T3 Code window" || pass "the sweep keeps it"
# The stub mints STUBTOKENn only against the stub server's state, so each
# token below is one that server minted, and no two windows share one.
check "one Chrome launch per row, each in its own profile, on /pair with a token of its own from the server" \
  "$(printf '%s\n' "$TMP/t3-chrome/alpha http://alpha.t3.localhost:$T3_PORT/pair#token=STUBTOKEN1" \
                   "$TMP/t3-chrome/beta http://beta.t3.localhost:$T3_PORT/pair#token=STUBTOKEN2")" "$(t3_launches)"
check "each new window scoped once, to its own row's workdir on its own origin" \
  "$(printf '%s\n' "$T3_SCOPE" "$T3_SCOPE_BETA")" "$(cat "$TMP/t3-scope.log")"
grep -q '^WARNING:' "$TMP/run.log" && fail "the run warned: $(grep '^WARNING:' "$TMP/run.log")" || pass "and does not warn"

run_startup; rc=$?
check "a re-run exits 0" "0" "$rc"; [[ "$rc" == 0 ]] || show_log "$TMP/run.log"
grep -q "^\[t3:1\] holding mark sw:1:t3 (id=$t3id)" "$TMP/run.log" \
  && grep -q "^\[t3:2\] holding mark sw:2:t3 (id=$t3id2)" "$TMP/run.log" \
  && pass "holds both claimed windows" || fail "did not hold windows $t3id and $t3id2"
check "launches no Chrome" "2" "$(wc -l < "$TMP/t3-chrome.log")"
check "mints no token" "2" "$(wc -l < "$TMP/t3-pair.log")"
check "rescopes neither" "2" "$(wc -l < "$TMP/t3-scope.log")"
check "and the layout is unchanged" "$WS1_T3_EXPECT" "$(ws_order 1)"

swaymsg "[con_id=$t3id] unmark sw:1:t3" >/dev/null
swaymsg "[con_id=$t3id] move container to workspace 7" >/dev/null; sleep 0.3
run_startup; rc=$?
check "with the claim gone, a re-run exits 0" "0" "$rc"; [[ "$rc" == 0 ]] || show_log "$TMP/run.log"
grep -q "^\[t3:1\] adopting unclaimed window $t3id" "$TMP/run.log" && pass "adopts the profile's window" || fail "did not adopt window $t3id"
check "brings it home and claims it" "$WS1_T3_EXPECT" "$(ws_order 1)"
check "without launching" "2" "$(wc -l < "$TMP/t3-chrome.log")"
check "or rescoping it" "2" "$(wc -l < "$TMP/t3-scope.log")"

echo "== a Chrome slot never takes a window of a T3 Code profile =="
# A link opened from T3 Code lands in a regular browser window of its profile,
# which is a Chrome window by app_id but must not fill the Chrome slot.
swaymsg "workspace 7" >/dev/null
STUB_APP_ID=google-chrome STUB_TITLE='Pull request - Google Chrome' "$TMP/bin/t3-chrome-stub" \
  "--user-data-dir=$TMP/t3-chrome/alpha" "--app=http://alpha.t3.localhost:$T3_PORT/" >/dev/null 2>&1 &
for _ in $(seq 1 20); do [[ -n "$(id_by_app google-chrome)" ]] && break; sleep 0.25; done
linkid=$(id_by_app google-chrome)
close_window "$(id_by_mark sw:1:chrome)"
run_startup; rc=$?
check "exits 0" "0" "$rc"; [[ "$rc" == 0 ]] || show_log "$TMP/run.log"
check "the Chrome slot gets a Chrome window of its own" \
  "sway-ws.term.alpha[] -> google-chrome.stub2[sw:1:chrome] -> Omnigent.stub1[sw:1:omnigent] -> ${T3_APP}[sw:1:t3]" "$(ws_order 1)"
check "the T3 Code profile's browser window stays where it was" "7" "$(ws_of_id "${linkid:-0}")"
check "unclaimed" "" "$(marks_of "${linkid:-0}")"
close_window "${linkid:-0}"

echo "== a t3 claim found on another window is removed =="
chromeid=$(id_by_mark sw:1:chrome)
swaymsg "[con_id=$chromeid] mark --add sw:2:t3" >/dev/null; sleep 0.3
check "setup: the Chrome window holds workspace 2's claim, taken from its T3 Code window" \
  "sw:1:chrome,sw:2:t3 " "$(marks_of "$chromeid") $(marks_of "${t3id2:-0}")"
launches=$(wc -l < "$TMP/t3-chrome.log")
run_startup; rc=$?
check "exits 0" "0" "$rc"; [[ "$rc" == 0 ]] || show_log "$TMP/run.log"
check "the Chrome window keeps only its own claim" "sw:1:chrome" "$(marks_of "$chromeid")"
check "workspace 2's T3 Code window is claimed again" "${t3id2:-0}" "$(id_by_mark sw:2:t3)"
check "without launching" "$launches" "$(wc -l < "$TMP/t3-chrome.log")"
check "workspace 2 is as it was" "$WS2_T3_EXPECT" "$(ws_order 2)"

echo "== a held T3 Code window on a page other than the error page is kept =="
# Chrome titles a page by its URL until the page sets a title; only the bare
# host (the error page) marks a window to replace.
close_window "$t3id"
STUB_TITLE="alpha.t3.localhost:$T3_PORT/pair" "$TMP/bin/t3-chrome-stub" "--user-data-dir=$TMP/t3-chrome/alpha" \
  "--app=http://alpha.t3.localhost:$T3_PORT/" >/dev/null 2>&1 &
for _ in $(seq 1 20); do [[ -n "$(id_by_app chrome-alpha.t3.localhost__-Default)" ]] && break; sleep 0.25; done
keptid=$(id_by_app chrome-alpha.t3.localhost__-Default)
swaymsg "[con_id=$keptid] mark --add sw:1:t3" >/dev/null
: > "$TMP/t3-chrome.log"
run_startup; rc=$?
check "exits 0" "0" "$rc"; [[ "$rc" == 0 ]] || show_log "$TMP/run.log"
grep -q "^\[t3:1\] holding mark sw:1:t3 (id=$keptid)" "$TMP/run.log" && pass "holds the window" || fail "did not hold window $keptid"
check "launches no Chrome" "" "$(cat "$TMP/t3-chrome.log")"
check "and keeps it, claimed, in its place in the stack" \
  "sway-ws.term.alpha[] -> google-chrome.stub2[sw:1:chrome] -> Omnigent.stub1[sw:1:omnigent] -> chrome-alpha.t3.localhost__-Default[sw:1:t3]" "$(ws_order 1)"
close_window "${keptid:-0}"

echo "== a T3 Code window on an error page is replaced =="
stop_t3_server "$T3_PORT"
"$TMP/bin/t3-chrome-stub" "--user-data-dir=$TMP/t3-chrome/alpha" "--app=http://alpha.t3.localhost:$T3_PORT/" >/dev/null 2>&1 &
for _ in $(seq 1 20); do [[ -n "$(id_by_app chrome-alpha.t3.localhost__-Default)" ]] && break; sleep 0.25; done
errid=$(id_by_app chrome-alpha.t3.localhost__-Default)
check "setup: a window opened while the server was down shows the error page" "alpha.t3.localhost" "$(title_of "${errid:-0}")"
swaymsg "[con_id=$errid] mark --add sw:1:t3" >/dev/null
start_t3_server "$T3_PORT" || fail "setup: the stand-in T3 Code server did not restart"
: > "$TMP/t3-chrome.log"; : > "$TMP/t3-scope.log"
run_startup; rc=$?
check "exits 0" "0" "$rc"; [[ "$rc" == 0 ]] || show_log "$TMP/run.log"
grep -qF "[t3:1] window $errid is on Chrome's error page (titled 'alpha.t3.localhost'); replacing it" "$TMP/run.log" \
  && pass "says it is replacing it" || fail "no replacement line in the run log"
check "the error page is closed" "" "$(ws_of_id "${errid:-0}")"
check "a new window opened in its profile on /pair with a fresh token" \
  "$TMP/t3-chrome/alpha http://alpha.t3.localhost:$T3_PORT/pair#token=STUBTOKEN3" "$(t3_launches)"
check "and scoped" "$T3_SCOPE" "$(cat "$TMP/t3-scope.log")"
check "holds the claim, on T3 Code's page" "T3 Code (Beta)" "$(title_of "$(id_by_mark sw:1:t3)")"
check "in its place in the stack" \
  "sway-ws.term.alpha[] -> google-chrome.stub2[sw:1:chrome] -> Omnigent.stub1[sw:1:omnigent] -> ${T3_APP}[sw:1:t3]" "$(ws_order 1)"
check "workspace 2's window is left alone" "$WS2_T3_EXPECT" "$(ws_order 2)"

echo "== a T3 Code window that cannot be scoped stays =="
close_window "$(id_by_mark sw:1:t3)"
: > "$TMP/t3-chrome.log"; : > "$TMP/t3-scope.log"; touch "$TMP/t3-scope-fails"
run_startup; rc=$?
rm -f "$TMP/t3-scope-fails"
check "the run reports it" "1" "$rc"
grep -qF "WARNING: [t3:1] could not scope window $(id_by_mark sw:1:t3) to $TMP;" "$TMP/run.log" \
  && grep -qF "t3-window-scope: no page to scope" "$TMP/run.log" \
  && pass "with a warning naming the window and the helper's reason" || { fail "no scope warning"; show_log "$TMP/run.log"; }
check "after one scope attempt" "$T3_SCOPE" "$(cat "$TMP/t3-scope.log")"
check "the window is still claimed, on T3 Code's page" "T3 Code (Beta)" "$(title_of "$(id_by_mark sw:1:t3)")"
check "in its place in the stack" \
  "sway-ws.term.alpha[] -> google-chrome.stub2[sw:1:chrome] -> Omnigent.stub1[sw:1:omnigent] -> ${T3_APP}[sw:1:t3]" "$(ws_order 1)"

echo "== a T3 Code server that never answers =="
stop_t3_server "$T3_PORT"
close_window "$(id_by_mark sw:1:t3)"; close_window "$(id_by_mark sw:2:t3)"
: > "$TMP/t3-chrome.log"; : > "$TMP/t3-pair.log"; : > "$TMP/t3-scope.log"
started=$(date +%s); run_startup; rc=$?; elapsed=$(( $(date +%s) - started ))
check "the run reports it" "1" "$rc"
for ws in 1 2; do
  grep -qF "WARNING: [t3:$ws] the T3 Code server (t3@stub) did not answer on port $T3_PORT within 2s; not opening a window" "$TMP/run.log" \
    && pass "row $ws warns, naming the server" || { fail "no warning for row $ws"; show_log "$TMP/run.log"; }
done
check "opens no window" "" "$(cat "$TMP/t3-chrome.log")"
check "mints no token" "" "$(cat "$TMP/t3-pair.log")"
check "scopes nothing" "" "$(cat "$TMP/t3-scope.log")"
check "workspace 2 holds only its terminal" "sway-ws.term.beta[]" "$(ws_order 2)"
(( elapsed < 20 )) && pass "the rows share one bounded wait (${elapsed}s run)" || fail "the run took ${elapsed}s"
check "workspace 1 keeps the rest of its stack" \
  "sway-ws.term.alpha[] -> google-chrome.stub2[sw:1:chrome] -> Omnigent.stub1[sw:1:omnigent]" "$(ws_order 1)"

echo "== a server whose unit is not enabled =="
: > "$TMP/t3-enabled"
run_startup; rc=$?
check "the run exits 0" "0" "$rc"; [[ "$rc" == 0 ]] || show_log "$TMP/run.log"
grep -q '^\[t3:1\] t3@stub is not enabled' "$TMP/run.log" && grep -q '^\[t3:2\] t3@stub is not enabled' "$TMP/run.log" \
  && pass "each row says so" || fail "no not-enabled lines for t3@stub"
grep -q '^WARNING:' "$TMP/run.log" && fail "the run warned: $(grep '^WARNING:' "$TMP/run.log")" || pass "without a warning"
check "and opens nothing" "" "$(cat "$TMP/t3-chrome.log")"

echo
if [[ "$failures" -gt 0 ]]; then echo "$failures e2e test(s) failed." >&2; exit 1; fi
echo "All sway window e2e tests passed."
