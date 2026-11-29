#!/usr/bin/env bash
# bin-macos/nvs-open against a simulated desktop: stub aerospace (a window list
# in $SIM/windows.json), chrome-window-url (the focused Metamate window's URL),
# osascript (new Ghostty windows, notifications), agentcloudctl (session locations) and nvs-control-request (each
# host's nvs-control, up once its tunnel window exists). Asserts on the windows it
# opens, where it puts them, and the host and slot state it keeps.
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SANDBOX="$(mktemp -d)"
trap 'rm -rf "$SANDBOX"' EXIT
SIM="$SANDBOX/sim"
BIN="$SANDBOX/bin"
STATE="$SANDBOX/state"
mkdir -p "$SIM/up" "$SIM/inspect" "$BIN" "$SANDBOX/home"

JQ="$(command -v jq)"

cat > "$BIN/aerospace" <<EOF
#!/bin/bash
W="$SIM/windows.json"
case "\$1" in
  list-windows)
    if [[ " \$* " == *" --focused "* ]]; then
      "$JQ" -r --arg id "\$(cat "$SIM/focused")" '.[] | select((.["window-id"]|tostring) == \$id) | "\(.["window-id"])|\(.["app-bundle-id"])|\(.workspace)"' "\$W"
    elif [[ " \$* " == *" --count "* ]]; then
      "$JQ" --arg ws "\$3" '[.[] | select(.workspace == \$ws)] | length' "\$W"
    else
      cat "\$W"
    fi ;;
  move-node-to-workspace)
    echo "move \$3 \$4" >> "$SIM/calls"
    "$JQ" --argjson id "\$3" --arg ws "\$4" 'map(if .["window-id"] == \$id then .workspace = \$ws else . end)' "\$W" > "\$W.tmp" && mv "\$W.tmp" "\$W" ;;
  close)
    echo "close \$3" >> "$SIM/calls"
    "$JQ" --argjson id "\$3" 'map(select(.["window-id"] != \$id))' "\$W" > "\$W.tmp" && mv "\$W.tmp" "\$W" ;;
  workspace) echo "workspace \$2" >> "$SIM/calls" ;;
  focus) echo "focus \$3" >> "$SIM/calls" ;;
esac
EOF

# osascript: a new Ghostty window (appended to the window
# list; a tunnel window brings its host's nvs-control up), notifications.
cat > "$BIN/osascript" <<EOF
#!/bin/bash
all="\$*"
while [[ \$# -gt 0 && "\$1" != -- ]]; do shift; done
shift
if [[ "\$all" == *"display notification"* ]]; then echo "notify \$1" >> "$SIM/calls"; exit 0; fi
if [[ "\$all" == *"new surface configuration"* ]]; then
  title="\$1" cmd="\$2"
  echo "ghostty \$title | \$cmd" >> "$SIM/calls"
  id=\$(( \$("$JQ" '[.[]["window-id"]] | max' "$SIM/windows.json") + 1 ))
  "$JQ" --argjson id "\$id" --arg t "\$title" '. + [{"window-id": \$id, "app-bundle-id": "com.mitchellh.ghostty", "app-name": "Ghostty", "workspace": "1", "window-title": \$t}]' \
    "$SIM/windows.json" > "$SIM/windows.tmp" && mv "$SIM/windows.tmp" "$SIM/windows.json"
  if [[ "\$cmd" =~ ^nvs-tunnels\ ([^ ]+)\ --range\ ([0-9]+) ]]; then
    echo "\${BASH_REMATCH[1]}" > "$SIM/up/\$(( BASH_REMATCH[2] + 999 ))"
  fi
fi
EOF

printf '#!/bin/bash\ncat "%s/url"\n' "$SIM" > "$BIN/chrome-window-url"

cat > "$BIN/agentcloudctl" <<EOF
#!/bin/bash
cat "$SIM/inspect/\$3.json" 2>/dev/null
EOF

# nvs-control-request PORT REQUEST: the nvs-control of the host whose tunnel
# holds PORT; nothing when none does.
cat > "$BIN/nvs-control-request" <<EOF
#!/bin/bash
port="\$1"
[[ -e "$SIM/up/\$port" ]] || exit 0
read -r verb _rest <<< "\$2"
case "\$verb" in
  ping) echo "ok \$(cat "$SIM/up/\$port")" ;;
  ensure) cat "$SIM/ensure" ;;
esac
EOF
printf '#!/bin/bash\necho "arrange $*" >> "%s/calls"\n' "$SIM" > "$BIN/arrange-workspaces"
# nvim --server ADDR --remote-expr EXPR: the RPC call that lists the changes.
printf '#!/bin/bash\nprintf "%%s\\n" "$2" "$4" > "%s/nvim"\n' "$SIM" > "$BIN/nvim"
# pgrep -f PATTERN: against the running commands listed in $SIM/procs.
printf '#!/bin/bash\ngrep -Eq -- "$2" "%s/procs"\n' "$SIM" > "$BIN/pgrep"
chmod +x "$BIN"/*

CCO=devvm20365.cco0.facebook.com
OD=devvm9392.hil0.facebook.com
S1=11111111-1111-1111-1111-111111111111
S2=22222222-2222-2222-2222-222222222222
S3=33333333-3333-3333-3333-333333333333
printf '{"attached_nodes":["%s"],"workspace":"/home/mkarrmann/checkout2/fbsource"}' "$CCO" > "$SIM/inspect/$S1.json"
printf '{"attached_nodes":["%s"],"workspace":"/data/repos/fbsource"}' "$OD" > "$SIM/inspect/$S2.json"
printf '{"attached_nodes":[],"workspace":"/tmp/agentcloud-1-workspace/x"}' > "$SIM/inspect/$S3.json"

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
  : > "$SIM/procs"
}

nvs_open() {
  env -i HOME="$SANDBOX/home" PATH="$BIN:/usr/bin:/bin" NVS_OPEN_STATE_DIR="$STATE" \
    NVS_OPEN_NO_LOG=1 NVS_OPEN_NO_DIALOG=1 NVS_OPEN_TUNNEL_WAIT=4 "$REPO/bin-macos/nvs-open" "$@" >"$SIM/out" 2>&1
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

echo "1. a session in a hub checkout: its own workspace and its open nvim"
desktop
echo "$CCO" > "$SIM/up/30999"
echo "https://agentcloud.internalmeta.com/$S1?dock=files" > "$SIM/url"
echo "ok CCO-checkout2 7123 /home/mkarrmann/checkout2" > "$SIM/ensure"
nvs_open
check "exit" "$?" "0"
check "no new window" "$(calls ghostty)" ""
check "session window moved to the checkout's workspace" "$(ws_of 10)" "4"
check "focus" "$(calls 'workspace|focus')" "workspace 4;focus 11;"
check "the session's changes are listed in its nvim" "$(head -n 1 "$SIM/nvim")" "localhost:30123"
expr="$(sed -n 2p "$SIM/nvim")"
check "for the session's folder" \
  "$(printf '%s' "$expr" | sed -E "s/.*\\['[^']*', '([^']*)'.*/\\1/" | base64 -d)" "/home/mkarrmann/checkout2/fbsource"

echo "2. a session on a machine with no tunnel: tunnel window on T, nvim in the first free slot"
desktop
echo "https://agentcloud.internalmeta.com/$S2" > "$SIM/url"
echo "ok devvm9392-data-repos 7000 /data/repos" > "$SIM/ensure"
nvs_open
check "exit" "$?" "0"
check "windows opened" "$(calls ghostty)" \
  "ghostty devvm9392: tunnels | nvs-tunnels $OD --range 32000 --label devvm9392;ghostty devvm9392-data-repos | nvs --port 32000 devvm9392-data-repos;"
check "tunnel window on T" "$(ws_of 14)" "T"
check "nvim in slot 9" "$(ws_of 15)" "9"
check "session window in slot 9" "$(ws_of 10)" "9"
check "host block recorded" "$(cat "$STATE/hosts")" "$OD 32000"
check "slot recorded" "$(cat "$STATE/slots")" "9 $OD devvm9392-data-repos"

echo "3. the same session again: nothing new, same slot"
"$JQ" 'map(if .["window-id"] == 10 then .workspace = "1" else . end)' "$SIM/windows.json" > "$SIM/w" && mv "$SIM/w" "$SIM/windows.json"
: > "$SIM/calls"
nvs_open
check "exit" "$?" "0"
check "no new window" "$(calls ghostty)" ""
check "session window back in slot 9" "$(ws_of 10)" "9"

echo "3b. a machine's tunnel window whose nvs-tunnels gave up is replaced"
desktop
rm -f "$SIM/up/32999"
"$JQ" '. + [{"window-id": 30, "app-bundle-id": "com.mitchellh.ghostty", "app-name": "Ghostty", "workspace": "T", "window-title": "devvm9392: tunnels"}]' \
  "$SIM/windows.json" > "$SIM/w" && mv "$SIM/w" "$SIM/windows.json"
echo "https://agentcloud.internalmeta.com/$S2" > "$SIM/url"
echo "ok devvm9392-data-repos 7000 /data/repos" > "$SIM/ensure"
nvs_open
check "exit" "$?" "0"
check "old window closed, new one opened" "$(calls 'close|ghostty devvm9392: tunnels')" \
  "close 30;ghostty devvm9392: tunnels | nvs-tunnels $OD --range 32000 --label devvm9392;"

echo "3c. with every port block taken, a machine with no tunnel running gives its up"
desktop
cp "$STATE/hosts" "$SANDBOX/hosts.saved"
: > "$STATE/hosts"
for ((b = 32000; b <= 48000; b += 1000)); do echo "host$b.example.com $b" >> "$STATE/hosts"; done
echo "bash /Users/me/bin/nvs-tunnels host32000.example.com --range 32000 --label host32000" > "$SIM/procs"
echo "https://agentcloud.internalmeta.com/$S2" > "$SIM/url"
echo "ok devvm9392-data-repos 7000 /data/repos" > "$SIM/ensure"
nvs_open
check "exit" "$?" "0"
check "the live one kept, the dead ones freed, the new machine on the first free block" \
  "$(tr '\n' ';' < "$STATE/hosts")" "host32000.example.com 32000;$OD 33000;"
cp "$SANDBOX/hosts.saved" "$STATE/hosts"

echo "4. a hub tunnel window from before --range is refused, not doubled"
desktop
rm -f "$SIM/up/30999"
echo "bash /Users/me/bin/nvs-tunnels $CCO --t3-pairing CCO-checkout1:~/checkout1" > "$SIM/procs"
echo "https://agentcloud.internalmeta.com/$S1" > "$SIM/url"
nvs_open
check "exit" "$?" "1"
check "message" "$(calls notify)" "notify The CCO tunnel on T predates --range: run startup-windows, which rebuilds it (approve Duo), then alt-e again.;"
check "no new window" "$(calls ghostty)" ""

echo "4b. a hub tunnel window with --range that is reconnecting is waited for"
desktop
echo "bash /Users/me/bin/nvs-tunnels $CCO --t3-pairing --range 30000 CCO-checkout1:~/checkout1" > "$SIM/procs"
nvs_open
check "exit" "$?" "1"
check "no new window" "$(calls ghostty)" ""
check "waited" "$(calls notify)" "notify Connecting to $CCO: approve Duo if asked.;notify No tunnel to $CCO after 4s (see its window on workspace T).;"

echo "5. a session in Metamate's cloud is refused with a reason"
desktop
echo "https://agentcloud.internalmeta.com/$S3" > "$SIM/url"
nvs_open
check "exit" "$?" "1"
check "message" "$(calls notify)" "notify This session runs in Metamate's cloud, which has no machine to open in Neovim. Sessions on a devserver or an OnDemand open with alt-e.;"
check "nothing moved" "$(calls 'move|ghostty')" ""

echo "6. a focused window that is not Chrome is refused"
desktop
echo 11 > "$SIM/focused"
nvs_open
check "exit" "$?" "1"
check "nothing moved" "$(calls 'move|ghostty')" ""

echo "6b. a Metamate tab in plain Chrome works too"
desktop
echo 13 > "$SIM/focused"
echo "https://agentcloud.internalmeta.com/$S1" > "$SIM/url"
echo "$CCO" > "$SIM/up/30999"
echo "ok CCO-checkout2 7123 /home/mkarrmann/checkout2" > "$SIM/ensure"
nvs_open
check "exit" "$?" "0"
check "its window moved to the checkout's workspace" "$(ws_of 13)" "4"

echo "6c. a focused Metamate window whose URL cannot be read is refused with a reason"
desktop
: > "$SIM/url"
nvs_open
check "exit" "$?" "1"
check "message" "$(calls notify)" "notify Could not read the focused window's URL; two Metamate windows in one workspace look alike to chrome-window-url.;"

echo "7. a slot whose workspace emptied is given to the next workspace"
desktop
printf '9 hostx a\nA hostx b\nB hostx c\n' > "$STATE/slots"
"$JQ" '. + [{"window-id": 20, "app-bundle-id": "x", "app-name": "x", "workspace": "9", "window-title": "x"},
            {"window-id": 21, "app-bundle-id": "x", "app-name": "x", "workspace": "B", "window-title": "x"}]' \
  "$SIM/windows.json" > "$SIM/w" && mv "$SIM/w" "$SIM/windows.json"
echo "https://agentcloud.internalmeta.com/$S2" > "$SIM/url"
echo "ok devvm9392-wt-x 7004 /home/mkarrmann/wt/x" > "$SIM/ensure"
nvs_open
check "exit" "$?" "0"
check "took slot A" "$(sort "$STATE/slots" | tr '\n' ';')" "9 hostx a;A $OD devvm9392-wt-x;B hostx c;"

echo "8. another machine answering on the host's block is refused"
desktop
echo "devvm36111.ftw0.facebook.com" > "$SIM/up/30999"
echo "https://agentcloud.internalmeta.com/$S1" > "$SIM/url"
nvs_open
check "exit" "$?" "1"
check "message" "$(calls notify)" "notify Local ports 30000-30999 reach devvm36111.ftw0.facebook.com, not $CCO; the hub blocks in nvs-open and startup-windows disagree.;"
check "nothing moved" "$(calls 'move|ghostty')" ""

if (( fails )); then
  echo "nvs-open tests: $fails failure(s)"
  exit 1
fi
echo "nvs-open tests passed"
