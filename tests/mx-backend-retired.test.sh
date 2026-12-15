#!/usr/bin/env bash
# Unsupported records stay inert, even with old tooling on PATH and a live-looking target.
set -eu
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
mx_test_tmproot_into TMP_ROOT mx-backend-retired
export HOME="$TMP_ROOT/user" MX_HOME="$TMP_ROOT/home" MX_ROOT_OVERRIDE="$ROOT"
export MX_STATE_OVERRIDE="$MX_HOME/state" MX_CONFIG_OVERRIDE="$MX_HOME/config"
export MX_DATA_OVERRIDE="$MX_HOME/data" MX_PROJECTS_OVERRIDE="$MX_HOME/projects"
mkdir -p "$HOME" "$MX_STATE_OVERRIDE" "$MX_CONFIG_OVERRIDE" "$MX_DATA_OVERRIDE" "$TMP_ROOT/bin"
unset TMUX TMUX_PANE MX_BACKEND CMUX_WORKSPACE_ID MX_SUPERVISOR_TARGET MX_SUPERVISOR_BACKEND
export PATH="$TMP_ROOT/bin:$PATH" MX_HERDR_BIN="$TMP_ROOT/bin/herdr" HERDR_ENV=1 HERDR_MANAGED=1
export HERDR_PANE_ID=wB:p2 HERDR_SESSION=default HERDR_SOCKET_PATH="$TMP_ROOT/obsolete.sock"
export MX_TMUX_BIN="$TMP_ROOT/bin/tmux" MX_BACKEND_CMUX_BIN="$TMP_ROOT/bin/cmux"
# The trap logs directly next to the executable even if the child scrubs its environment.
for tool in herdr tmux cmux brew curl; do
  cat > "$TMP_ROOT/bin/$tool" <<'SH'
#!/bin/sh
echo "$0" >> "${0%/*}/invoked"
exit 98
SH
  chmod +x "$TMP_ROOT/bin/$tool"
done
if "$MX_HERDR_BIN" probe; then fail 'trap executable returned success'; fi
assert_grep "$MX_HERDR_BIN" "$TMP_ROOT/bin/invoked" 'invalid trap fixture'
rm "$TMP_ROOT/bin/invoked"

expect_refusal() {
  local pattern=$1 out
  shift
  if out=$("$@" 2>&1); then fail "$* succeeded"; fi
  printf '%s\n' "$out" | grep -Eiq "$pattern" || fail "wrong diagnostic from $*: $out"
  assert_absent "$TMP_ROOT/bin/invoked" "$* probed an executable"
}

assert_absent "$ROOT/bin/mx-install-treehouse.sh" "retired worktree installer adapter exists"
assert_absent "$ROOT/crates/multplx-backend/src/treehouse_tools.rs" "retired worktree installer exists"
expect_refusal 'unrecognized subcommand' "$MX_RUST_BIN" install-treehouse "$TMP_ROOT/install"
pass 'retired worktree installer cannot download assets'

for command in herdr herdr-lab herdr-ci-cleanup herdr-session-cleanup install-herdr; do
  expect_refusal 'unrecognized subcommand|unknown (command|subcommand)' "$MX_RUST_BIN" "$command" --help
done
for command in '' brief spawn; do
  help=$("$MX_RUST_BIN" ${command:+"$command"} --help)
  if printf '%s\n' "$help" | grep -qi herdr; then fail "retired backend in $command help"; fi
done
pass 'retired commands have no executable dispatch or help entry'

printf '%s\n' herdr > "$MX_CONFIG_OVERRIDE/backend"
printf '%s\n' project > "$MX_CONFIG_OVERRIDE/herdr-workspace-layout"
printf '%s\n' manual > "$MX_CONFIG_OVERRIDE/backlog-backend"
diagnostics=$(MX_BOOTSTRAP_DETECT_ONLY=1 "$ROOT/bin/mx-bootstrap.sh")
assert_contains "$diagnostics" 'BACKEND_INVALID: herdr' 'stale backend is not visible to inspection'
assert_absent "$TMP_ROOT/bin/invoked" 'inspection tried to launch a backend or installer'
expect_refusal 'unknown tool herdr' "$ROOT/bin/mx-bootstrap.sh" install herdr
[ "$(cat "$MX_CONFIG_OVERRIDE/backend")" = herdr ] || fail 'configuration rewritten'
pass 'stale configuration remains visible without setup or a backend probe'

record="$MX_STATE_OVERRIDE/old.meta"
mx_write_meta "$record" 'kind=delivery' 'backend=herdr' 'window=default:wB:p2' \
  'herdr_session=default' 'herdr_pane_id=wB:p2' 'herdr_workspace_id=wB' 'herdr_tab_id=wB:t2'
cp "$record" "$TMP_ROOT/original"
for selector in old mx-old default:wB:p2 wB:p2; do
  expect_refusal 'unsupported|unknown backend|invalid backend' "$ROOT/bin/mx-send.sh" "$selector" 'must not arrive'
  cmp "$record" "$TMP_ROOT/original" || fail "send mutated $selector"
done
pass 'exact task, legacy label, explicit target and prefixless pane cannot address a retired execution'

expect_refusal 'unsupported legacy backend[.] Recorded execution retained' "$ROOT/bin/mx-actor-state.sh" old
expect_refusal 'unreadable endpoints: old .*unsupported' "$ROOT/bin/mx-doctor.sh" --check stateless-sessions --json
"$ROOT/bin/mx-system-snapshot.sh" --json > "$TMP_ROOT/snapshot"
jq -e '.tasks | length == 1 and (.[0] |
  .backend == "herdr" and .endpoint.exists == null and .endpoint.agent_alive == "not_checked"
  and (.endpoint.detail | contains("unsupported")) and .current_state.state == "unknown"
  and (.current_state.detail | contains("unsupported")))' "$TMP_ROOT/snapshot" >/dev/null \
  || fail 'historical execution was misclassified as absent, live or actionable'
assert_absent "$TMP_ROOT/bin/invoked" 'passive observations touched a retired or alternate transport'
cmp "$record" "$TMP_ROOT/original" || fail 'passive observation rewrote a historical execution'
pass 'passive observations surface an unsupported execution without inferring presence or liveness'
