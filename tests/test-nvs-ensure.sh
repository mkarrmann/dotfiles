#!/usr/bin/env bash
# bin/nvs-ensure against a sandbox HOME, with systemctl, nvim, sl and ss stubbed:
# which workspace a path maps to, reuse of declared and earlier sessions, port
# choice, cleanup of sessions whose workspace is gone, and refusals.
set -uo pipefail

if ! command -v flock >/dev/null; then
  echo "nvs-ensure tests skipped: no flock (bin/nvs-ensure is Linux-only)"
  exit 0
fi

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SANDBOX="$(mktemp -d)"
trap 'rm -rf "$SANDBOX"' EXIT
H="$SANDBOX/home"
SIM="$SANDBOX/sim"
BIN="$SANDBOX/bin"
mkdir -p "$H" "$SIM/live" "$BIN"
H="$(cd "$H" && pwd -P)"
: > "$SIM/listening"
: > "$SIM/calls"

# sl root: the nearest ancestor holding a .sl directory.
cat > "$BIN/sl" <<'EOF'
#!/bin/bash
[[ "$1" == root ]] || exit 1
d="$PWD"
while [[ "$d" != / ]]; do
  [[ -d "$d/.sl" ]] && { echo "$d"; exit 0; }
  d="$(dirname "$d")"
done
exit 1
EOF
# systemctl --user enable --now nvs@NAME.service: the server comes up on the
# port its env file (or name) gives it.
cat > "$BIN/systemctl" <<EOF
#!/bin/bash
echo "systemctl \$*" >> "$SIM/calls"
unit="\${@: -1}"
name="\${unit#nvs@}"; name="\${name%.service}"
case " \$* " in
  *" enable --now "*) touch "$SIM/live/\$("$REPO/bin/nvs-port" "\$name")" ;;
esac
exit 0
EOF
cat > "$BIN/nvim" <<EOF
#!/bin/bash
port="\${2#localhost:}"
[[ -e "$SIM/live/\$port" ]]
EOF
cat > "$BIN/ss" <<EOF
#!/bin/bash
while read -r p; do [[ -n "\$p" ]] && echo "LISTEN 0 128 127.0.0.1:\$p 0.0.0.0:*"; done < "$SIM/listening"
EOF
printf '#!/bin/bash\necho testhost\n' > "$BIN/hostname"
chmod +x "$BIN"/*

run() {
  env -i HOME="$H" USER="$(id -un)" PATH="$BIN:/usr/bin:/bin" "$REPO/bin/nvs-ensure" "$@"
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

mkdir -p "$H/checkout2/fbsource/.sl" "$H/checkout2/fbsource/fbcode" "$H/checkout2/configerator/.sl" \
  "$H/wt/foo/.sl" "$H/wt/foo/fbcode/sub" "$H/wt/bar/.sl" "$H/scratch/ws"
mkdir -p "$H/.config/nvs"
printf 'CCO-checkout2 ~/checkout2\n' > "$H/.config/nvs/sessions.testhost"
declared_port="$("$REPO/bin/nvs-port" CCO-checkout2)"

echo "1. a path in a declared workspace reuses its session, starting it if down"
out="$(run --prefix CCO "$H/checkout2/fbsource/fbcode")"
check "reply" "$out" "CCO-checkout2 $declared_port $H/checkout2"
check "started the declared unit" "$(grep -c 'enable --now nvs@CCO-checkout2.service' "$SIM/calls")" "1"

echo "2. a worktree with no sibling repos is its own workspace, on the lowest free port"
echo 7000 > "$SIM/listening"
out="$(run --prefix CCO "$H/wt/foo/fbcode/sub")"
check "reply" "$out" "CCO-wt-foo 7001 $H/wt/foo"
check "env file" "$(cat "$H/.local/state/nvs/CCO-wt-foo.env")" "WORKDIR=$H/wt/foo
PORT=7001"

echo "3. asking again reuses it"
out="$(run --prefix CCO "$H/wt/foo")"
check "reply" "$out" "CCO-wt-foo 7001 $H/wt/foo"
check "one env file" "$(ls "$H/.local/state/nvs" | grep -c '\.env$')" "1"

echo "4. a port another session holds is skipped"
out="$(run --prefix CCO "$H/wt/bar")"
check "reply" "$out" "CCO-wt-bar 7002 $H/wt/bar"

echo "5. a folder outside any repository is its own workspace"
out="$(run --prefix CCO "$H/scratch/ws")"
check "reply" "$out" "CCO-scratch-ws 7003 $H/scratch/ws"

echo "6. a session whose workspace is gone is stopped and forgotten on the next request"
rm -rf "$H/wt/foo"
run --prefix CCO "$H/wt/bar" >/dev/null 2>&1
check "env file removed" "$(ls "$H/.local/state/nvs/CCO-wt-foo.env" 2>/dev/null)" ""
check "unit disabled" "$(grep -c 'disable --now nvs@CCO-wt-foo.service' "$SIM/calls")" "1"

echo "7. refusals"
run --prefix CCO /etc >/dev/null 2>&1
check "a directory not yours" "$?" "1"
run --prefix CCO "$H/nope" >/dev/null 2>&1
check "a missing path" "$?" "1"
run --prefix 'bad/prefix' "$H/wt/bar" >/dev/null 2>&1
check "a prefix with a slash" "$?" "1"

if (( fails )); then
  echo "nvs-ensure tests: $fails failure(s)"
  exit 1
fi
echo "nvs-ensure tests passed"
