#!/usr/bin/env bash
# bin-macos/nvs-open against a simulated desktop: stub aerospace (a window list
# in $SIM/windows.json, the focused window in $SIM/focused), chrome-window-url
# (the focused Metamate window's URL), osascript (new Ghostty windows),
# agentcloudctl (session locations), nvs-control-request (a hub's nvs-control,
# up while $SIM/up/PORT names the host) and nvim (the changes RPC). Asserts on
# the windows it opens, where it puts them, what it focuses, and its slots.
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SANDBOX="$(mktemp -d)"
trap 'rm -rf "$SANDBOX"' EXIT
SIM="$SANDBOX/sim"
BIN="$SANDBOX/bin"
STATE="$SANDBOX/state"
mkdir -p "$SIM/up" "$SIM/inspect" "$BIN" "$SANDBOX/home"

JQ="$(command -v jq)"

# focus records itself and moves the focus; with $SIM/steal set, the first
# focus is taken back by that window, as a moved Chrome app window can.
cat > "$BIN/aerospace" <<EOF
#!/bin/bash
W="$SIM/windows.json"
case "\$1" in
  list-windows)
    if [[ " \$* " == *" --focused "* ]]; then
      id="\$(cat "$SIM/focused")"
      if [[ "\$*" == *app-bundle-id* ]]; then
        "$JQ" -r --arg id "\$id" '.[] | select((.["window-id"]|tostring) == \$id) | "\(.["window-id"])|\(.["app-bundle-id"])"' "\$W"
      else
        echo "\$id"
      fi
    elif [[ " \$* " == *" --count "* ]]; then
      "$JQ" --arg ws "\$3" '[.[] | select(.workspace == \$ws)] | length' "\$W"
    elif [[ "\$*" == *"--format %{window-id}" ]]; then
      "$JQ" -r '.[]["window-id"]' "\$W"
    else
      cat "\$W"
    fi ;;
  move-node-to-workspace)
    echo "move \$3 \$4" >> "$SIM/calls"
    "$JQ" --argjson id "\$3" --arg ws "\$4" 'map(if .["window-id"] == \$id then .workspace = \$ws else . end)' "\$W" > "\$W.tmp" && mv "\$W.tmp" "\$W" ;;
  workspace) echo "workspace \$2" >> "$SIM/calls" ;;
  focus)
    echo "focus \$3" >> "$SIM/calls"
    if [[ -s "$SIM/steal" ]]; then cat "$SIM/steal" > "$SIM/focused"; : > "$SIM/steal"; else echo "\$3" > "$SIM/focused"; fi ;;
esac
EOF

# osascript: a new Ghostty window, appended to the window list; dialogs and
# notifications are recorded as "say".
cat > "$BIN/osascript" <<EOF
#!/bin/bash
all="\$*"
while [[ \$# -gt 0 && "\$1" != -- ]]; do shift; done
shift
if [[ "\$all" == *"display notification"* || "\$all" == *"display dialog"* ]]; then echo "say \$1" >> "$SIM/calls"; exit 0; fi
if [[ "\$all" == *"new surface configuration"* ]]; then
  echo "ghostty \$1 | \$2" >> "$SIM/calls"
  id=\$(( \$("$JQ" '[.[]["window-id"]] | max' "$SIM/windows.json") + 1 ))
  "$JQ" --argjson id "\$id" --arg t "\$1" '. + [{"window-id": \$id, "app-bundle-id": "com.mitchellh.ghostty", "app-name": "Ghostty", "workspace": "1", "window-title": \$t}]' \
    "$SIM/windows.json" > "$SIM/windows.tmp" && mv "$SIM/windows.tmp" "$SIM/windows.json"
fi
EOF

printf '#!/bin/bash\ncat "%s/url"\n' "$SIM" > "$BIN/chrome-window-url"
printf '#!/bin/bash\ncat "%s/inspect/$3.json" 2>/dev/null\n' "$SIM" > "$BIN/agentcloudctl"
cat > "$BIN/nvs-control-request" <<EOF
#!/bin/bash
[[ -e "$SIM/up/\$1" ]] || exit 0
read -r verb _rest <<< "\$2"
case "\$verb" in
  ping) echo "ok \$(cat "$SIM/up/\$1")" ;;
  ensure) cat "$SIM/ensure" ;;
esac
EOF
printf '#!/bin/bash\necho "arrange $*" >> "%s/calls"\n' "$SIM" > "$BIN/arrange-workspaces"
printf '#!/bin/bash\nprintf "%%s\\n" "$2" "$4" > "%s/nvim"\n' "$SIM" > "$BIN/nvim"
# pgrep -f PATTERN: against the running commands listed in $SIM/procs.
printf '#!/bin/bash\ngrep -Eq -- "$2" "%s/procs"\n' "$SIM" > "$BIN/pgrep"
chmod +x "$BIN"/*

CCO=devvm20365.cco0.facebook.com
OD=devvm9392.hil0.facebook.com
S1=11111111-1111-1111-1111-111111111111
S2=22222222-2222-2222-2222-222222222222
S3=33333333-3333-3333-3333-333333333333
S4=44444444-4444-4444-4444-444444444444
printf '{"attached_nodes":["%s"],"workspace":"/home/mkarrmann/checkout2/fbsource","title":"Fix it"}' "$CCO" > "$SIM/inspect/$S1.json"
printf '{"attached_nodes":["%s"],"workspace":"/data/repos/fbsource","title":"On the OD"}' "$OD" > "$SIM/inspect/$S2.json"
printf '{"attached_nodes":[],"workspace":"/tmp/agentcloud-1-workspace/x"}' > "$SIM/inspect/$S3.json"
printf '{"attached_nodes":["%s"],"workspace":"/home/mkarrmann/wt/foo","title":"Worktree"}' "$CCO" > "$SIM/inspect/$S4.json"

desktop() {
  cat > "$SIM/windows.json" <<'EOF'
[
  {"window-id": 10, "app-bundle-id": "com.google.Chrome.app.abdabdhdamlffffgfanggnkkfkdggenn", "app-name": "Metamate 3", "workspace": "1", "window-title": ""},
  {"window-id": 11, "app-bundle-id": "com.mitchellh.ghostty", "app-name": "Ghostty", "workspace": "4", "window-title": "CCO-checkout2 — zsh"},
  {"window-id": 12, "app-bundle-id": "com.mitchellh.ghostty", "app-name": "Ghostty", "workspace": "T", "window-title": "CCO: tunnels"},
  {"window-id": 13, "app-bundle-id": "com.google.Chrome", "app-name": "Google Chrome", "workspace": "1", "window-title": "Docs"}
]
EOF
  echo 10 > "$SIM/focused"
  : > "$SIM/calls"
  : > "$SIM/steal"
  rm -f "$SIM/up/"* "$SIM/nvim"
  echo "$CCO" > "$SIM/up/30999"
  echo "bash /Users/me/bin/nvs-tunnels $CCO --t3-pairing --range 30000 CCO-checkout1:~/checkout1" > "$SIM/procs"
}

nvs_open() {
  env -i HOME="$SANDBOX/home" PATH="$BIN:/usr/bin:/bin" NVS_OPEN_STATE_DIR="$STATE" \
    NVS_OPEN_NO_LOG=1 NVS_OPEN_REFOCUS_DELAY=0 "$REPO/bin-macos/nvs-open" "$@" >"$SIM/out" 2>&1
}

fails=0
check() {
  local what="$1" got="$2" want="$3"
  if [[ "$got" == "$want" ]]; then
    echo "  ok: $what"
  else
    echo "  FAIL: $what"
    echo "    want: $want"
    echo "    got:  $got"
    fails=$((fails + 1))
  fi
}
calls() { grep -E "^($1)" "$SIM/calls" | tr '\n' ';'; }
ws_of() { "$JQ" -r --argjson id "$1" '.[] | select(.["window-id"] == $id) | .workspace' "$SIM/windows.json"; }

echo "1. a session in a hub checkout: its workspace's open terminal is focused"
desktop
echo "https://agentcloud.internalmeta.com/$S1?dock=files" > "$SIM/url"
echo "ok CCO-checkout2 7123 /home/mkarrmann/checkout2" > "$SIM/ensure"
nvs_open
check "exit" "$?" "0"
check "no new window" "$(calls ghostty)" ""
check "the session's window joins the checkout's workspace" "$(ws_of 10)" "4"
check "focus ends on the terminal" "$(cat "$SIM/focused")|$(calls workspace)" "11|workspace 4;"
check "no changes pushed into a terminal already open" "$(cat "$SIM/nvim" 2>/dev/null)" ""

echo "2. a session in a hub worktree: a new terminal in the first free slot, with the changes listed"
desktop
echo "https://agentcloud.internalmeta.com/$S4" > "$SIM/url"
echo "ok CCO-wt-foo 7123 /home/mkarrmann/wt/foo" > "$SIM/ensure"
nvs_open
check "exit" "$?" "0"
check "terminal opened on the hub's tunnel" "$(calls ghostty)" "ghostty CCO-wt-foo | nvs --port 30123 CCO-wt-foo;"
check "it and the session's window in slot 9, the terminal focused" "$(ws_of 14) $(ws_of 10) $(cat "$SIM/focused")" "9 9 14"
check "changes listed in that nvim" "$(head -n 1 "$SIM/nvim")" "localhost:30123"
expr="$(sed -n 2p "$SIM/nvim")"
check "for the session's folder" \
  "$(printf '%s' "$expr" | sed -E "s/.*\\['[^']*', '([^']*)'.*/\\1/" | base64 -d)" "/home/mkarrmann/wt/foo"

echo "3. a session on an OnDemand: one window, the connection and the editor, focused in its slot"
desktop
rm -f "$STATE/slots.tsv"
echo "https://agentcloud.internalmeta.com/$S2" > "$SIM/url"
nvs_open
check "exit" "$?" "0"
check "one window, no tunnel window" "$(calls ghostty | sed -E 's/ [A-Za-z0-9+\/=]+;$/ B64;/')" \
  "ghostty devvm9392: /data/repos/fbsource | nvs-remote $OD /data/repos/fbsource devvm9392 B64;"
check "the title it carries" "$(calls ghostty | sed -E 's/.* ([A-Za-z0-9+\/=]+);$/\1/' | base64 -d)" "Metamate: On the OD"
check "it and the session's window in slot 9, the terminal focused" "$(ws_of 14) $(ws_of 10) $(cat "$SIM/focused")" "9 9 14"
check "slot recorded" "$(cat "$STATE/slots.tsv")" "$(printf '9\t%s\t/data/repos/fbsource\t14\t10' "$OD")"

echo "4. the same session again: its terminal is focused, nothing opened"
"$JQ" 'map(if .["window-id"] == 10 then .workspace = "1" else . end)' "$SIM/windows.json" > "$SIM/w" && mv "$SIM/w" "$SIM/windows.json"
echo 10 > "$SIM/focused"
: > "$SIM/calls"
nvs_open
check "exit" "$?" "0"
check "no new window" "$(calls ghostty)" ""
check "the session's window back in slot 9, the terminal focused" "$(ws_of 10) $(cat "$SIM/focused")" "9 14"

echo "5. pressed in that terminal: back to its session's window"
echo 14 > "$SIM/focused"
: > "$SIM/calls"
nvs_open
check "exit" "$?" "0"
check "the session's window focused" "$(cat "$SIM/focused")|$(calls 'ghostty|move')" "10|"

echo "6. focus taken back by the session's window is taken again"
"$JQ" 'map(if .["window-id"] == 10 then .workspace = "1" else . end)' "$SIM/windows.json" > "$SIM/w" && mv "$SIM/w" "$SIM/windows.json"
echo 10 > "$SIM/focused"
echo 10 > "$SIM/steal"
: > "$SIM/calls"
nvs_open
check "focus ends on the terminal" "$(cat "$SIM/focused")|$(calls focus)" "14|focus 14;focus 14;"

echo "7. a press while another run holds the lock does nothing"
mkdir -p "$STATE/run.lock" && echo $$ > "$STATE/run.lock/pid"
: > "$SIM/calls"
nvs_open
check "exit" "$?" "0"
check "nothing done" "$(cat "$SIM/calls")" ""
rm -rf "$STATE/run.lock"

echo "8. a hub tunnel window from before --range is refused"
desktop
rm -f "$SIM/up/30999"
echo "bash /Users/me/bin/nvs-tunnels $CCO --t3-pairing CCO-checkout1:~/checkout1" > "$SIM/procs"
echo "https://agentcloud.internalmeta.com/$S4" > "$SIM/url"
nvs_open
check "exit" "$?" "1"
check "message" "$(calls say)" "say The CCO tunnel on T predates --range: run startup-windows, which rebuilds it (approve Duo), then alt-e again.;"
check "no new window" "$(calls ghostty)" ""

echo "8b. and one that is reconnecting says so"
desktop
rm -f "$SIM/up/30999"
nvs_open
check "message" "$(calls say)" "say The CCO tunnel on T is not connected; approve Duo there, then alt-e again.;"

echo "8c. another machine answering on the hub's block is refused"
desktop
echo "devvm36111.ftw0.facebook.com" > "$SIM/up/30999"
nvs_open
check "exit" "$?" "1"
check "message" "$(calls say)" "say Local ports 30000-30999 reach devvm36111.ftw0.facebook.com, not $CCO; the hub blocks in nvs-open and startup-windows disagree.;"

echo "9. a session in Metamate's cloud is refused with a reason"
desktop
echo "https://agentcloud.internalmeta.com/$S3" > "$SIM/url"
nvs_open
check "exit" "$?" "1"
check "message" "$(calls say)" "say This session runs in Metamate's cloud, which has no machine to open in Neovim. Sessions on a devserver or an OnDemand open with alt-e.;"
check "nothing moved" "$(calls 'move|ghostty')" ""

echo "10. a focused window that is neither Metamate's nor a terminal this opened is refused"
desktop
echo 12 > "$SIM/focused"
nvs_open
check "exit" "$?" "1"
check "nothing moved" "$(calls 'move|ghostty')" ""

echo "10b. a Metamate tab in plain Chrome works too"
desktop
echo 13 > "$SIM/focused"
echo "https://agentcloud.internalmeta.com/$S1" > "$SIM/url"
echo "ok CCO-checkout2 7123 /home/mkarrmann/checkout2" > "$SIM/ensure"
nvs_open
check "exit" "$?" "0"
check "its window joins the checkout's workspace" "$(ws_of 13)" "4"

echo "10c. a focused Metamate window whose URL cannot be read is refused with a reason"
desktop
: > "$SIM/url"
nvs_open
check "exit" "$?" "1"
check "message" "$(calls say)" "say Could not read the focused window's URL; two Metamate windows in one workspace look alike to chrome-window-url.;"

echo "11. a slot whose workspace emptied is given to the next workspace"
desktop
printf '9\thostx\t/a\t90\t91\nA\thostx\t/b\t92\t93\nB\thostx\t/c\t94\t95\n' > "$STATE/slots.tsv"
"$JQ" '. + [{"window-id": 20, "app-bundle-id": "x", "app-name": "x", "workspace": "9", "window-title": "x"},
            {"window-id": 21, "app-bundle-id": "x", "app-name": "x", "workspace": "B", "window-title": "x"}]' \
  "$SIM/windows.json" > "$SIM/w" && mv "$SIM/w" "$SIM/windows.json"
echo "https://agentcloud.internalmeta.com/$S2" > "$SIM/url"
nvs_open
check "exit" "$?" "0"
check "took slot A" "$(cut -f1-3 "$STATE/slots.tsv" | sort | tr '\t\n' ' ;')" "9 hostx /a;A $OD /data/repos/fbsource;B hostx /c;"

if (( fails )); then
  echo "nvs-open tests: $fails failure(s)"
  exit 1
fi
echo "nvs-open tests passed"
