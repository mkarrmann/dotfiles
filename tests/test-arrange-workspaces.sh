#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/bin"

cat > "$TMP/bin/aerospace" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  list-workspaces)
    [[ "${AEROSPACE_FAIL_DISCOVERY:-false}" == true ]] && exit 1
    printf '[]\n'
    ;;
esac
EOF

cat > "$TMP/bin/jq" <<'EOF'
#!/usr/bin/env bash
cat >/dev/null
EOF

chmod +x "$TMP/bin/aerospace" "$TMP/bin/jq"

output=$(ARRANGEMENT_LOCK_DIR="$TMP/lock" \
  PATH="$TMP/bin:/usr/bin:/bin" \
  /bin/bash "$ROOT/bin-macos/arrange-workspaces")

grep -Fx 'Arranging workspace layouts...' <<< "$output" >/dev/null
grep -Fx 'No workspaces to arrange.' <<< "$output" >/dev/null

if error=$(AEROSPACE_FAIL_DISCOVERY=true \
    ARRANGEMENT_LOCK_DIR="$TMP/failure-lock" \
    PATH="$TMP/bin:/usr/bin:/bin" \
    /bin/bash "$ROOT/bin-macos/arrange-workspaces" 2>&1); then
  echo "workspace discovery failure unexpectedly succeeded" >&2
  exit 1
fi
grep -Fx 'ERROR: failed to discover AeroSpace workspaces' <<< "$error" >/dev/null

# ── An unchanged workspace is skipped by reading alone ───────────────
# Workspace 3: three windows the stub's tree holds as one flat accordion, or,
# with TREE=flat, all in one h_tiles root.
FAKE="$TMP/fake"
mkdir -p "$FAKE/bin"
cat > "$FAKE/bin/aerospace" <<'EOF2'
#!/usr/bin/env bash
echo "$*" >> "$FAKE_STATE/calls"
case "$*" in
  "list-windows --workspace 3 --json")
    printf '%s' '[{"window-id":30,"app-name":"Ghostty","window-title":"CCO: checkout1"},
      {"window-id":31,"app-name":"Google Chrome","window-title":"New Tab"},
      {"window-id":32,"app-name":"Google Chrome","window-title":"Metamate"}]' ;;
  "list-windows --workspace 3 --format %{window-id}|%{window-parent-container-layout}")
    if [[ "$TREE" == flat ]]; then printf '30|h_tiles\n31|h_tiles\n32|h_tiles\n'
    else printf '30|v_accordion\n31|v_accordion\n32|v_accordion\n'; fi ;;
  "list-windows --focused --format %{window-id}|%{workspace}") echo "$(cat "$FAKE_STATE/focused")|1" ;;
  "list-windows --focused --format %{window-id}") cat "$FAKE_STATE/focused" ;;
  "focus --window-id "*) echo "$3" > "$FAKE_STATE/focused" ;;
esac
exit 0
EOF2
chmod +x "$FAKE/bin/aerospace"

# What moves focus, windows or the tree.
MUTATING='^(focus|move|move-node-to-workspace|join-with|layout|resize|flatten-workspace-tree|workspace) |^flatten-workspace-tree$'
arrange() { # STATE_NAME TREE [ARGS...] -> output; its aerospace calls in $FAKE/STATE_NAME/calls
  local state="$FAKE/$1" tree="$2"
  shift 2
  mkdir -p "$state"
  : > "$state/calls"
  echo 99 > "$state/focused"
  FAKE_STATE="$state" TREE="$tree" ARRANGE_MARKER_DIR="$FAKE/markers" ARRANGE_ATTEMPTS=1 \
    ARRANGEMENT_LOCK_DIR="$FAKE/lock" PATH="$FAKE/bin:$PATH" \
    /bin/bash "$ROOT/bin-macos/arrange-workspaces" "$@" 3 2>&1 || true
}
mkdir -p "$FAKE/markers"
printf '30:Ghostty\n31:Google Chrome\n32:Google Chrome\n' | sort | md5 -q > "$FAKE/markers/ws-3"
cp "$FAKE/markers/ws-3" "$FAKE/marker"

out=$(arrange skip accordion)
grep -Fq '[3] already arranged, skipping' <<< "$out" \
  || { echo "an unchanged, arranged workspace was not skipped: $out" >&2; exit 1; }
if grep -Eq "$MUTATING" "$FAKE/skip/calls"; then
  echo "skipping an unchanged workspace moved focus, windows or the tree:" >&2
  grep -E "$MUTATING" "$FAKE/skip/calls" >&2
  exit 1
fi

out=$(arrange flattened flat)
grep -Fq '[3] same windows, but the layout changed; rearranging' <<< "$out" \
  || { echo "a workspace with the same windows but a flattened tree was skipped: $out" >&2; exit 1; }
grep -Fxq 'flatten-workspace-tree' "$FAKE/flattened/calls" \
  || { echo "a flattened workspace was not rearranged" >&2; exit 1; }
grep -Fxq 'layout accordion vertical' "$FAKE/flattened/calls" \
  || { echo "a flattened workspace was not made an accordion" >&2; exit 1; }
grep -Fxq 'focus --window-id 99' "$FAKE/flattened/calls" \
  || { echo "focus was not given back after rearranging" >&2; exit 1; }

cp "$FAKE/marker" "$FAKE/markers/ws-3"
out=$(arrange forced accordion --force)
grep -Fq '[3] flat accordion already correct → marker only' <<< "$out" \
  || { echo "--force did not re-check an unchanged workspace: $out" >&2; exit 1; }
grep -Fxq 'workspace 3' "$FAKE/forced/calls" \
  || { echo "--force skipped the unchanged workspace" >&2; exit 1; }

echo "arrange-workspaces tests passed"

# ── --insert checks the shape without showing the workspace ──────────
# Workspace 5: 50 and 51 in a flat accordion; with BROKEN set, 51 is a nested
# tile and the workspace is out of shape.
INS="$TMP/insert"
mkdir -p "$INS/bin" "$INS/state"
cat > "$INS/bin/aerospace" <<'EOF2'
#!/usr/bin/env bash
echo "$*" >> "$INS_STATE/calls"
case "$1" in
  list-windows)
    if [[ "$*" == *--focused* ]]; then echo "1|9"; exit 0; fi
    p51=v_accordion; [[ -n "${BROKEN:-}" ]] && p51=h_tiles
    printf '[{"window-id":50,"app-name":"A","window-parent-container-layout":"v_accordion","workspace-root-container-layout":"v_accordion"},'
    printf '{"window-id":51,"app-name":"B","window-parent-container-layout":"%s","workspace-root-container-layout":"v_accordion"}]' "$p51" ;;
esac
EOF2
chmod +x "$INS/bin/aerospace"
run_insert() {
  INS_STATE="$INS/state" ARRANGEMENT_LOCK_DIR="$INS/lock" ARRANGE_MARKER_DIR="$INS/markers" \
    PATH="$INS/bin:/usr/bin:/bin:/sbin:/opt/homebrew/bin:/usr/local/bin" /bin/bash "$ROOT/bin-macos/arrange-workspaces" "$@"
}
run_insert --insert 5 >/dev/null
if grep -Eq '^(workspace|focus|flatten-workspace-tree|join-with|layout|move|move-node-to-workspace)( |$)' "$INS/state/calls"; then
  echo "--insert showed the workspace or moved something: $(grep -E '^(workspace|focus|flatten|join|layout|move)' "$INS/state/calls" | head -3)" >&2; exit 1
fi
[[ -s "$INS/markers/ws-5" && ! -e "$INS/markers/pending/5" ]] || { echo "--insert did not record workspace 5 as arranged" >&2; exit 1; }

rm -rf "$INS/state" "$INS/markers"; mkdir -p "$INS/state"
BROKEN=1 run_insert --insert 5 >/dev/null
[[ -e "$INS/markers/pending/5" ]] || { echo "--insert did not leave an out-of-shape workspace for its next visit" >&2; exit 1; }
if grep -Eq '^(workspace|focus) ' "$INS/state/calls"; then echo "--insert showed an out-of-shape workspace" >&2; exit 1; fi

: > "$INS/state/calls"
run_insert --pending 7 >/dev/null
[[ ! -s "$INS/state/calls" ]] || { echo "--pending on a workspace with nothing pending did work" >&2; exit 1; }

echo "arrange-workspaces --insert tests passed"

# ── untileable_ids: windows AeroSpace refuses to tile leave the layout ──
# Extracted from the real script so the assertions run against shipped source.
(
  set +e
  load_fn() {
    local body
    body=$(awk -v fn="$2" 'index($0, fn "() {") == 1 { p = 1 } p { print } p && $0 == "}" { exit }' "$1")
    [[ -n "$body" ]] || { echo "could not extract $2 from $1" >&2; exit 1; }
    eval "$body"
  }
  load_fn "$ROOT/bin-macos/arrange-workspaces" untileable_ids

  PARENTS="$TMP/parents" FOCUSED="$TMP/focused" TILEABLE="$TMP/tileable" LIST_CALLS="$TMP/list-calls"
  : > "$TILEABLE"; : > "$LIST_CALLS"
  # `layout tiling` succeeds only for ids listed in $TILEABLE, mirroring
  # AeroSpace's refusal to tile a resizable:false window.
  aerospace() {
    case "$1 ${2:-}" in
      "focus --window-id") printf '%s' "$3" > "$FOCUSED" ;;
      "layout tiling")
        local f; f=$(cat "$FOCUSED")
        if grep -qx "$f" "$TILEABLE"; then
          awk -F'|' -v w="$f" 'BEGIN{OFS="|"} $1==w{$2="h_tiles"} {print}' \
            "$PARENTS" > "$PARENTS.new" && mv "$PARENTS.new" "$PARENTS"
        fi ;;
      "list-windows --workspace") echo x >> "$LIST_CALLS"; cat "$PARENTS" ;;
    esac
    return 0
  }
  WINDOWS='[{"window-id":175},{"window-id":6659},{"window-id":17721},{"window-id":244}]'

  printf '175|h_tiles\n6659|h_tiles\n17721|floating\n244|h_tiles\n' > "$PARENTS"
  got=$(untileable_ids 2 "$WINDOWS" 2>/dev/null | tr '\n' ' ')
  [[ "$got" == "17721 " ]] || { echo "untileable: got [$got], want [17721 ]" >&2; exit 1; }

  printf '175|h_tiles\n6659|h_tiles\n17721|floating\n244|h_tiles\n' > "$PARENTS"
  printf '17721\n' > "$TILEABLE"
  got=$(untileable_ids 2 "$WINDOWS" 2>/dev/null | tr '\n' ' ')
  [[ -z "$got" ]] || { echo "a floating window that tiles was reported: [$got]" >&2; exit 1; }
  grep -q '17721|h_tiles' "$PARENTS" || { echo "the unfloat attempt never ran" >&2; exit 1; }

  printf '175|h_tiles\n6659|h_tiles\n17721|h_tiles\n244|h_tiles\n' > "$PARENTS"
  : > "$LIST_CALLS"
  got=$(untileable_ids 2 "$WINDOWS" 2>/dev/null | tr '\n' ' ')
  [[ -z "$got" ]] || { echo "no floating windows, but reported [$got]" >&2; exit 1; }
  [[ "$(wc -l < "$LIST_CALLS" | tr -d ' ')" == "1" ]] \
    || { echo "queried parent layouts $(wc -l < "$LIST_CALLS") times, want 1" >&2; exit 1; }
) || exit 1

echo "arrange-workspaces untileable_ids tests passed"
