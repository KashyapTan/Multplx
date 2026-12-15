#!/usr/bin/env bash
# Compatibility spawn/teardown on a private tmux socket with hostile old markers.
set -eu
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
REAL_TMUX=$(command -v tmux) || fail 'tmux is required for this compatibility smoke test'
# Keep the private socket short enough for both Darwin and Linux.
TMP_ROOT=$(mktemp -d /tmp/mx-detect.XXXXXXXX)
TMP_ROOT=$(cd "$TMP_ROOT" && pwd -P)
export HOME="$TMP_ROOT/user" SHELL=/bin/bash MX_HOME="$TMP_ROOT/home"
export MX_ROOT_OVERRIDE="$ROOT" MX_STATE_OVERRIDE="$MX_HOME/state" MX_DATA_OVERRIDE="$MX_HOME/data"
export MX_PROJECTS_OVERRIDE="$MX_HOME/projects" MX_CONFIG_OVERRIDE="$MX_HOME/config" MX_SPAWN_NO_GUARD=1
export HERDR_ENV=1 HERDR_SESSION=obsolete HERDR_PANE_ID=w1:p2 HERDR_MANAGED=1
export MX_HERDR_BIN="$TMP_ROOT/bin/herdr" MX_TMUX_BIN="$TMP_ROOT/bin/tmux"
export PATH="$TMP_ROOT/bin:$PATH"
unset MX_BACKEND TMUX TMUX_PANE CMUX_WORKSPACE_ID __CFBundleIdentifier
ID=autodetectsmoke1
PROJ="$TMP_ROOT/scratch-project"
SOCKET="$TMP_ROOT/server.sock"
cleanup() {
  "$REAL_TMUX" -S "$SOCKET" kill-server >/dev/null 2>&1 || true
  rm -rf "$TMP_ROOT"
}
trap cleanup EXIT
mkdir -p "$TMP_ROOT/bin" "$HOME" "$PROJ" "$MX_STATE_OVERRIDE" "$MX_CONFIG_OVERRIDE" "$MX_DATA_OVERRIDE/$ID"
cat > "$MX_TMUX_BIN" <<SH
#!/bin/sh
exec "$REAL_TMUX" -f /dev/null -S "$SOCKET" "\$@"
SH
cat > "$MX_HERDR_BIN" <<'SH'
#!/bin/sh
echo attempted >> "$0.invoked"
exit 97
SH
cat > "$TMP_ROOT/bin/codex" <<'SH'
#!/usr/bin/env python3
import os, signal
print('autodetect-smoke-ok', flush=True)
with open(os.path.join(os.path.dirname(__file__), 'started'), 'a') as f:
    print(os.getcwd(), file=f)
signal.pause()
SH
chmod +x "$TMP_ROOT/bin/"*
# Create an unrelated owner on the same private server, without selecting a test session.
tmux new-session -d -s sentinel -n keep 'exec sleep 180'
sentinel() { tmux display-message -p -t sentinel:keep '#{session_id}:#{window_id}:#{pane_id}:#{pane_pid}'; }
before=$(sentinel)
[ -n "$before" ] || fail 'missing reference owner'
tmux new-session -d -s primary -n control
printf 'trivial autodetect-smoke brief: nothing to do.\n' > "$MX_DATA_OVERRIDE/$ID/brief.md"
git -C "$PROJ" init -q
printf '# scratch\n' > "$PROJ/README.md"
git -C "$PROJ" add README.md
git -C "$PROJ" -c user.name='Multplx Tests' -c user.email='tests@example.invalid' commit -qm initial

# Use the private server's actual marker, never the inherited caller's socket.
TMUX=$(tmux display-message -p -t primary:control '#{socket_path},#{pid},#{session_id}' | tr -d '$')
export TMUX
"$ROOT/bin/mx-spawn.sh" "$ID" "$PROJ" codex >"$TMP_ROOT/out" 2>"$TMP_ROOT/err" \
  || fail "spawn failed: $(cat "$TMP_ROOT/out" "$TMP_ROOT/err")"
if grep -Eqi 'NOTICE|herdr' "$TMP_ROOT/err"; then fail 'spurious autodetection notice'; fi
META="$MX_STATE_OVERRIDE/$ID.meta"
assert_present "$META" 'missing spawn record'
if grep -qi herdr "$META"; then fail 'obsolete endpoint recorded'; fi
assert_no_grep 'backend=' "$META" 'default tmux must use the compatibility encoding'
sed -n 's/^canonical_model=//p' "$META" | jq -e '.runtime.provider == "tmux"' >/dev/null \
  || fail 'incorrect recorded provider'
target=$(sed -n 's/^window=//p' "$META")
[ "$target" = "primary:mx-$ID" ] || fail "unexpected target $target"
wt=$(sed -n 's/^worktree=//p' "$META")
[ -d "$wt" ] || fail 'no worktree for task'
pane=$(tmux display-message -p -t "$target" '#{pane_id}')
[ -n "$pane" ] || fail 'task pane missing'
for ((sample=0; sample<100; sample++)); do
  if [ -s "$TMP_ROOT/bin/started" ] && tmux capture-pane -p -t "$pane" | grep -q autodetect-smoke-ok; then break; fi
  sleep 0.1
done
[ "$sample" -lt 100 ] || fail 'verified harness did not start in the recorded pane'
[ "$(cat "$TMP_ROOT/bin/started")" = "$wt" ] || fail 'wrong starting directory or duplicate harness'
pass 'supported detection runs one verified harness in its recorded worktree'

"$ROOT/bin/mx-teardown.sh" "$ID" >"$TMP_ROOT/teardown" 2>&1 || fail "teardown failed: $(cat "$TMP_ROOT/teardown")"
assert_absent "$META" 'teardown retained active task metadata'
assert_absent "$wt" 'teardown left a worktree'
if tmux list-panes -a -F '#{pane_id}' | grep -Fxq "$pane"; then fail 'task pane still present'; fi
[ "$(sentinel)" = "$before" ] || fail 'changed unrelated owner'
assert_absent "$MX_HERDR_BIN.invoked" 'invoked retired backend'
pass 'exact task teardown preserves the unrelated session and never probes obsolete tools'

# Race two distinct launches in a single repository. Each rollback owns only
# its endpoint and retains a separate allocation for explicit reconciliation.
before_windows=$(tmux list-windows -a -F '#{session_id}:#{window_id}:#{window_name}:#{window_active}')
fail_after_endpoint() {
  local id=$1
  mkdir -p "$MX_DATA_OVERRIDE/$id"
  printf 'retain %s\n' "$id" > "$MX_DATA_OVERRIDE/$id/brief.md"
  if MX_SPAWN_FAULT=after-endpoint "$ROOT/bin/mx-spawn.sh" "$id" "$PROJ" codex > "$TMP_ROOT/$id.out" 2>&1; then
    fail "$id ignored the endpoint fault"
  fi
  assert_grep 'injected failure after endpoint before metadata' "$TMP_ROOT/$id.out" "wrong failure for $id: $(cat "$TMP_ROOT/$id.out")"
}
fail_after_endpoint abort-a &
a=$!
fail_after_endpoint abort-b &
b=$!
status=0
wait "$a" || status=1
wait "$b" || status=1
[ "$status" = 0 ] || fail 'concurrent endpoint rollback failed'
common=$(git -C "$PROJ" rev-parse --path-format=absolute --git-common-dir)
git -C "$PROJ" worktree list --porcelain > "$TMP_ROOT/worktrees"
for id in abort-a abort-b; do
  intent="$MX_STATE_OVERRIDE/.spawn-$id.intent"
  assert_absent "$MX_STATE_OVERRIDE/$id.meta" "$id published metadata after failure"
  [ -f "$intent" ] && [ ! -L "$intent" ] || fail "unsafe or missing $id intent"
  record="$common/multplx-worktrees/records/$(jq -er '.allocation.allocation_id' "$intent").json"
  [ -f "$record" ] && [ ! -L "$record" ] || fail "unsafe or missing $id allocation"
  jq -e --slurpfile intent "$intent" --arg id "$id" '
    .state == "active" and .binding == $intent[0].allocation and .project == $intent[0].project and
    .binding.task_id == $id and .binding.attempt_id == $intent[0].attempt.id and
    .binding.generation >= 1 and (.binding.lease_id | length) > 0 and
    (.directory_identity | length) == 2
  ' "$record" >/dev/null || fail "$id lost its exact active allocation"
  wt=$(jq -er '.binding.path' "$record")
  [ "$(git -C "$wt" rev-parse HEAD)" = "$(jq -er '.binding.base_revision' "$record")" ] || fail "wrong base for $id"
  cp "$intent" "$TMP_ROOT/$id.intent"
  cp "$record" "$TMP_ROOT/$id.record"
  if "$ROOT/bin/mx-spawn.sh" "$id" "$PROJ" codex --model changed > "$TMP_ROOT/$id.retry" 2>&1; then
    fail "$id let a changed retry take over its intent"
  fi
  assert_grep 'admission request conflicts with its durable receipt' "$TMP_ROOT/$id.retry" "wrong retry fence for $id"
  cmp "$intent" "$TMP_ROOT/$id.intent" || fail "changed retry modified $id intent"
  cmp "$record" "$TMP_ROOT/$id.record" || fail "changed retry modified $id allocation"
done
git -C "$PROJ" worktree list --porcelain | cmp "$TMP_ROOT/worktrees" - || fail 'retry created another worktree'
[ "$(tmux list-windows -a -F '#{session_id}:#{window_id}:#{window_name}:#{window_active}')" = "$before_windows" ] || fail 'rollback leaked a task window or changed focus'
[ "$(sentinel)" = "$before" ] || fail 'fault changed unrelated owner'
assert_absent "$MX_HERDR_BIN.invoked" 'recovery probed retired backend'
pass 'concurrent aborts preserve both exact allocations, reject changed retries and leave unrelated windows untouched'
