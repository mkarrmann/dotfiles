#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
TUNNELS="$ROOT/bin-macos/nvs-tunnels"
STARTUP="$ROOT/bin-macos/startup-windows"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

failures=0
fail() { echo "  FAIL: $*" >&2; failures=$((failures + 1)); }

mkdir -p "$TMP/bin"
cat > "$TMP/bin/nvs-clip-listen" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
cat > "$TMP/bin/x2ssh" <<'EOF'
#!/usr/bin/env bash
host="$2"
printf '%s\n' "$*" >> "$FAKE_ARGS"
case "$FAKE_MODE" in
  retry)
    count=$(cat "$FAKE_COUNT" 2>/dev/null || echo 0)
    count=$((count + 1))
    echo "$count" > "$FAKE_COUNT"
    if [[ "$count" -eq 1 ]]; then
      trap 'echo terminated > "$FAKE_TERMINATED"; exit 0' TERM INT
      echo "Error connecting to server: 3: Client is not registered"
      while true; do sleep 1; done
    fi
    echo "NVS_TUNNEL_READY"
    sleep 0.3
    ;;
  ready)
    echo "NVS_TUNNEL_READY"
    ;;
  connected)
    echo "NVS_TUNNEL_READY"
    sleep 0.3
    ;;
  serialize)
    echo "$host" >> "$FAKE_ENTRIES"
    if [[ "$host" == primary.example.com ]]; then
      while [[ ! -e "$FAKE_RELEASE" ]]; do sleep 0.05; done
    fi
    echo "NVS_TUNNEL_READY"
    ;;
  *) exit 2 ;;
esac
EOF
chmod +x "$TMP/bin/nvs-clip-listen" "$TMP/bin/x2ssh"

run_tunnels() {
  PATH="$TMP/bin:/usr/bin:/bin" \
    TMPDIR="$TMP" \
    NVS_TUNNEL_BOOTSTRAP_LOCK_DIR="$TMP/bootstrap.lock" \
    NVS_TUNNEL_MONITOR_INTERVAL=0.05 \
    NVS_TUNNEL_RETRY_DELAY=0 \
    NVS_TUNNEL_MAX_ATTEMPTS="$1" \
    "$TUNNELS" "${@:2}"
}

echo "1. a stuck registration attempt is terminated and retried"
export FAKE_MODE=retry
export FAKE_COUNT="$TMP/count"
export FAKE_TERMINATED="$TMP/terminated"
export FAKE_ARGS="$TMP/args"
if ! run_tunnels 2 primary.example.com TEST-checkout1 > "$TMP/retry.out" 2>&1; then
  fail "nvs-tunnels did not recover from the simulated registration failure"
fi
[[ "$(cat "$FAKE_COUNT" 2>/dev/null || true)" == 2 ]] \
  || fail "expected two x2ssh attempts"
[[ -e "$FAKE_TERMINATED" ]] \
  || fail "the stuck x2ssh attempt was not terminated"
grep -Fq "ET bootstrap failed; terminating this attempt so it can retry." "$TMP/retry.out" \
  || fail "retry reason was not reported"
[[ ! -e "$TMP/bootstrap.lock" ]] \
  || fail "bootstrap lock survived after nvs-tunnels exited"
grep -Fq -- "-c zsh -lc 'echo NVS_TUNNEL_READY;" "$FAKE_ARGS" \
  || fail "remote readiness command is not safely nested inside zsh -lc"

echo "2. concurrent tunnel processes serialize interactive bootstrap"
export FAKE_MODE=serialize
export FAKE_ENTRIES="$TMP/entries"
export FAKE_RELEASE="$TMP/release"
: > "$FAKE_ENTRIES"
run_tunnels 1 primary.example.com TEST-primary > "$TMP/primary.out" 2>&1 &
primary_pid=$!
for _ in $(seq 1 100); do
  grep -Fq primary.example.com "$FAKE_ENTRIES" && break
  sleep 0.05
done
run_tunnels 1 standby.example.com TEST-standby > "$TMP/standby.out" 2>&1 &
standby_pid=$!
sleep 0.25
if grep -Fq standby.example.com "$FAKE_ENTRIES"; then
  fail "standby x2ssh started before primary released the bootstrap lock"
fi
touch "$FAKE_RELEASE"
wait "$primary_pid" || fail "primary serialized run failed"
wait "$standby_pid" || fail "standby serialized run failed"
[[ "$(sed -n '1p' "$FAKE_ENTRIES")" == primary.example.com ]] \
  || fail "primary did not enter bootstrap first"
[[ "$(sed -n '2p' "$FAKE_ENTRIES")" == standby.example.com ]] \
  || fail "standby did not enter bootstrap second"

echo "2b. a --range tunnel forwards the nvim range and starts nvs-control"
export FAKE_MODE=ready
: > "$FAKE_ARGS"
run_tunnels 1 od.example.com --range 32000 --label od > "$TMP/od.out" 2>&1 \
  || fail "a --range tunnel failed"
od_args="$(cat "$FAKE_ARGS")"
[[ "$od_args" == *"-t 32000-32999:7000-7999 "* ]] \
  || fail "the tunnel does not forward the nvim range alone: $od_args"
[[ "$od_args" == *"systemctl --user start nvs-control.socket"* ]] \
  || fail "the tunnel does not start nvs-control: $od_args"

extract_fn() {
  awk -v fn="$1" '
    index($0, fn "() {") == 1 { p = 1 }
    p { print }
    p && $0 == "}" { exit }
  ' "$STARTUP"
}

for fn in tunnel_command_is_current tunnel_et_is_stuck; do
  body=$(extract_fn "$fn")
  [[ -n "$body" ]] || { echo "could not extract $fn" >&2; exit 1; }
  eval "$body"
done

TRANSPORT_STATE=connected
TUNNEL_HOST=primary.example.com
TUNNEL_FORWARDS="7001:7001,30000-30999:7000-7999"
TUNNEL_REMOTE='nvs-status; exec sleep infinity'
# TUNNEL_COMMAND, when set, is the whole x2ssh command line ps shows.
TUNNEL_COMMAND=""

ps() {
  if [[ "$*" == "-axo command" ]]; then
    if [[ -n "$TUNNEL_COMMAND" ]]; then
      echo "$TUNNEL_COMMAND"
    else
      echo "x2ssh -et $TUNNEL_HOST -t $TUNNEL_FORWARDS -c zsh -lc 'echo NVS_TUNNEL_READY; $TUNNEL_REMOTE'"
    fi
  else
    echo "123|50001"
  fi
}

# The production function asks ps for ET command lines and parses them with awk.
# Feed its parser an already-delimited fixture by shadowing awk for that call.
awk() {
  if [[ "$*" == *'HostName='* ]]; then
    cat >/dev/null
    echo "123|50001"
  else
    command awk "$@"
  fi
}

lsof() {
  if [[ "$*" == *ESTABLISHED* ]]; then
    if [[ "$TRANSPORT_STATE" == connected ]]; then
      echo "et 123 user 9u IPv4 0t0 TCP 127.0.0.1:40000->127.0.0.1:50001 (ESTABLISHED)"
      return 0
    fi
    return 1
  fi
  if [[ "$TRANSPORT_STATE" == stuck ]]; then
    echo "et 123 user 11u IPv4 0t0 TCP 127.0.0.1:7001 (LISTEN)"
    return 0
  fi
  return 1
}

echo "3. startup-windows accepts a tunnel with a connected ET transport"
TRANSPORT_STATE=connected
tunnel_command_is_current primary.example.com \
  || fail "connected ET transport was classified as stale"

echo "4. startup-windows rejects listeners left by an unregistered ET client"
TRANSPORT_STATE=stuck
if tunnel_command_is_current primary.example.com; then
  fail "listener-only ET process was classified as healthy"
fi

echo "5. startup-windows preserves an ET process still waiting for Duo"
TRANSPORT_STATE=pending
tunnel_command_is_current primary.example.com \
  || fail "pre-listener ET bootstrap was classified as stale"

echo "6. startup-windows keeps the tunnel nvs-tunnels builds for a startup-windows row"
TRANSPORT_STATE=connected
: > "$FAKE_ARGS"
run_tunnels 1 primary.example.com --range 30000 TEST-checkout1 > /dev/null 2>&1 \
  || fail "a --range tunnel to primary.example.com failed"
TUNNEL_COMMAND="x2ssh $(head -n 1 "$FAKE_ARGS")"
tunnel_command_is_current primary.example.com \
  || fail "the tunnel nvs-tunnels builds is rebuilt by startup-windows: $TUNNEL_COMMAND"
TUNNEL_COMMAND=""

echo "7. startup-windows keeps a tunnel started with the forwards nvs-tunnels used to add"
TUNNEL_FORWARDS="7001:7001,30000-30999:7000-7999,16767:6767,13780:3780"
TUNNEL_REMOTE='($HOME/bin/omnigent-hub cache-routing --force-remount --json || true) & ($HOME/dotfiles/bin/t3-pairing-tokens 16 || true) & nvs-status; exec sleep infinity'
tunnel_command_is_current primary.example.com \
  || fail "a running tunnel with the old Omnigent and T3 Code forwards would be rebuilt"

echo "8. startup-windows rebuilds a tunnel from before its nvim range forward"
TUNNEL_FORWARDS="7001:7001"
TUNNEL_REMOTE='nvs-status; exec sleep infinity'
if tunnel_command_is_current primary.example.com; then
  fail "tunnel without the 7000-7999 range forward was classified as current"
fi

if [[ "$failures" -ne 0 ]]; then
  echo "nvs tunnel recovery tests: $failures failure(s)" >&2
  exit 1
fi
echo "nvs tunnel recovery tests passed"
