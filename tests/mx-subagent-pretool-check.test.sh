#!/usr/bin/env bash
# Explicitly human-selected native capability and the narrow remote PR merge backstop.
# The contract chooses managed delegation; this hook is not an authorization framework.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

export MX_RUST_BIN=${MX_RUST_BIN:-$ROOT/target/release/mx}
CHECK="$ROOT/bin/mx-subagent-pretool-check.sh"
SETTINGS="$ROOT/cli/Runtime/.claude/settings.json"
TMP_ROOT=$(mx_test_tmproot mx-subagent-pretool-check)

# A live session retains the original commands across an in-place update.
check_retained_hooks() {
  local cwd=$1 command=$2 expected=$3 mode=${4:-managed} hook rc reason= restart=
  while IFS= read -r hook; do
    rc=0
    (
      cd "$cwd" || exit 1
      unset MX_ROOT_OVERRIDE MX_RUST_SOURCE_ROOT MX_HOME MX_CODEX_IDLE_CLI MX_CODEX_SHARED_WORKER_HOOKS MX_TASK_ID
      if [ "$mode" = managed ]; then
        export MX_ROOT_OVERRIDE="$source" MX_RUST_SOURCE_ROOT="$source" \
          MX_HOME="$source" MX_CODEX_IDLE_CLI=1 MX_CODEX_SHARED_WORKER_HOOKS=1
      fi
      jq -nc --arg command "$command" \
        '{hook_event_name:"PreToolUse",tool_name:"Bash",tool_input:{command:$command}}' | bash -c "$hook"
    ) >"$source/out" 2>"$source/err" || rc=$?
    if [ "$rc" -ne 0 ]; then
      [ "$rc" -eq 2 ] && [ -z "$reason" ] || fail "unexpected hook failure: $(cat "$source/err")"
      reason=$(cat "$source/err")
      jq -e '.hookSpecificOutput.permissionDecision == "deny"' "$source/err" >/dev/null \
        || fail "wrong denial format: $reason"
    elif [ "$mode" = direct ] && [ "$expected" = restart ] && [ -s "$source/out" ]; then
      jq -e '.systemMessage | contains("Restart") and contains("turn-end")' "$source/out" >/dev/null \
        && [ ! -s "$source/err" ] && [ -z "$restart" ] || fail "unexpected restart notice"
      restart=yes
    else
      [ ! -s "$source/out" ] && [ ! -s "$source/err" ] || fail "unexpected output for a permitted command"
    fi
  done <"$source/commands"
  if [ "$expected" = restart ]; then
    [ -z "$reason" ] && [ "$restart" = yes ] || fail "missing restart notice for a retained direct session"
  elif [ "$expected" = allow ]; then
    [ -z "$reason" ] || fail "unexpected denial in $cwd: $reason"
  else
    assert_contains "$reason" "$expected" "lost $expected in $cwd"
  fi
}

check_direct_stop() {
  local cwd=$1
  (cd "$cwd" && unset MX_CODEX_SHARED_WORKER_HOOKS &&
   printf '%s' '{"hook_event_name":"Stop"}' | bash -c "$stop_hook") >"$source/stop.out" \
    || fail "could not replay direct Stop command"
  [ "$(cat "$source/stop.out")" = stopped ] || fail "direct session missed its turn-end hook in $cwd"
}

test_retained_primary_guards() {
  local source="$TMP_ROOT/live-primary" runtime cwd stop_hook
  mkdir -p "$source"/{bin,.codex}
  source=$(cd "$source" && pwd -P)
  runtime="$source/cli/Runtime"
  git -C "$source" init -q || fail "could not create a primary checkout"
  cp "$ROOT"/bin/mx-{arm,cd,subagent}-pretool-check.sh "$source/bin/"
  cp "$ROOT/cli/Runtime/.codex/hooks.json" "$source/.codex/"
  cp "$ROOT/cli/Runtime/AGENTS.md" "$source/"
  jq -r '.hooks.PreToolUse[0].hooks[].command' "$source/.codex/hooks.json" >"$source/commands"
  stop_hook=$(jq -er '.hooks.Stop[0].hooks[0].command' "$source/.codex/hooks.json")
  printf '#!/bin/sh\necho stopped\n' >"$source/bin/mx-turnend-guard.sh"
  chmod +x "$source/bin/mx-turnend-guard.sh"
  check_direct_stop "$source"
  check_retained_hooks "$source" 'git status' allow direct
  check_retained_hooks "$source" 'cd projects/example' persistent-cd
  check_retained_hooks "$source" 'bin/mx-watch-arm.sh &' watcher-background
  mkdir -p "$runtime"
  mv "$source/.codex" "$source/AGENTS.md" "$runtime/"
  printf '# Developer guide\n' >"$source/AGENTS.md"
  ln -s ../../bin "$runtime/bin"
  for cwd in "$source" "$runtime"; do
    check_retained_hooks "$cwd" 'cd projects/example' persistent-cd
    check_retained_hooks "$cwd" 'bin/mx-watch-arm.sh &' watcher-background
    check_retained_hooks "$cwd" 'gh pr merge 17 --auto' remote-pr-merge
    check_retained_hooks "$cwd" 'git status' allow
    check_retained_hooks "$cwd" 'cd projects/example' persistent-cd direct
    check_retained_hooks "$cwd" 'bin/mx-watch-arm.sh &' watcher-background direct
    check_retained_hooks "$cwd" 'gh pr merge 17 --auto' remote-pr-merge direct
  done
  check_retained_hooks "$source" 'git status' restart direct
  check_retained_hooks "$runtime" 'git status' allow direct
  check_direct_stop "$runtime"
  [ ! -e "$source/.codex" ] || fail "the root acquired developer hooks"
  pass "retained and restarted primary sessions keep the original command checks"
}

test_every_tool_shape_is_allowed() {
  local tool output error rc
  output=$(mktemp)
  error=$(mktemp)
  for tool in Agent TaskCreate SpawnWorker DelegateTask WorkflowRun RemoteExec mcp__tracker__create_task Bash; do
    rc=0
    MX_ALLOW_SUBAGENT=0 "$CHECK" --claude --tool "$tool" >"$output" 2>"$error" || rc=$?
    [ "$rc" -eq 0 ] || fail "compatibility entry denied $tool"
    [ ! -s "$output" ] && [ ! -s "$error" ] || fail "compatibility allow for $tool wrote hook output"
  done
  rm -f "$output" "$error"
  pass "native delegation tool shapes are allowed without an escape flag"
}

test_stdin_transport_guards_only_remote_merge_actions() {
  local output rc=0
  output=$(printf '%s' '{"tool_name":"Agent","tool_input":{"prompt":"go"}}' | "$CHECK" --claude) || rc=$?
  [ "$rc" -eq 0 ] || fail "legacy stdin transport denied native delegation"
  [ -z "$output" ] || fail "delegation stdin transport wrote a decision"
  rc=0
  output=$(printf '%s' 'not-json' | "$CHECK") || rc=$?
  [ "$rc" -eq 0 ] && [ -z "$output" ] || fail "compatibility entry depends on JSON tooling"
  rc=0
  printf '%s' '{"tool_name":"Bash","tool_input":{"command":"gh pr merge 17 --auto"}}' \
    | "$CHECK" --claude >"$TMP_ROOT/merge.out" 2>"$TMP_ROOT/merge.err" || rc=$?
  [ "$rc" -eq 2 ] || fail "Claude stdin transport allowed remote PR auto-merge"
  assert_grep 'remote-pr-merge' "$TMP_ROOT/merge.err" "merge refusal omitted its stable reason"
  [ ! -s "$TMP_ROOT/merge.out" ] || fail "Claude denial protocol wrote to stdout"
  pass "hook stdin transports allow delegation and refuse remote PR merge actions"
}

test_cursor_permission_protocol() {
  local tool output rc
  for tool in Read Write Shell; do
    output=$(printf '%s' "{\"tool_name\":\"$tool\",\"tool_input\":{\"command\":\"printf benign\"}}" | "$CHECK" --cursor) \
      || fail "Cursor denied benign $tool"
    printf '%s' "$output" | jq -e '.permission == "allow"' >/dev/null \
      || fail "Cursor $tool omitted required allow JSON"
  done
  for command in 'gh pr merge 17 --auto' 'git push origin HEAD:main'; do
    rc=0
    output=$("$CHECK" --cursor --tool Shell --command "$command" 2>"$TMP_ROOT/cursor.err") || rc=$?
    [ "$rc" -eq 0 ] || fail "Cursor denial did not use its native JSON protocol: $command"
    printf '%s' "$output" | jq -e '.permission == "deny" and (.agent_message | length > 0)' >/dev/null \
      || fail "Cursor denial omitted provider permission JSON"
  done
  if "$CHECK" --cursor --claude >/dev/null 2>&1; then fail "conflicting provider protocols accepted"; fi
  pass "Cursor permission hook emits explicit allow/deny for shell/read/write"
}

test_compatibility_grammar_stays_bounded() {
  "$CHECK" --help | grep -F 'Native delegation is allowed' >/dev/null || fail "help does not explain retained native capability"
  "$CHECK" --help | grep -F 'explicit human request for that scope' >/dev/null || fail "help omits native policy default"
  "$CHECK" --help | grep -F 'never falling back automatically' >/dev/null || fail "help permits native fallback"
  "$CHECK" --help | grep -F 'remote PR merge' >/dev/null || fail "help omits the retained merge boundary"
  if "$CHECK" --tool >/dev/null 2>&1; then fail "missing --tool value was accepted"; fi
  if "$CHECK" --command >/dev/null 2>&1; then fail "missing --command value was accepted"; fi
  if "$CHECK" --unknown >/dev/null 2>&1; then fail "unknown option was accepted"; fi
  pass "merge guard keeps a bounded compatibility grammar"
}

test_claude_settings_keep_supervision_and_merge_guard_without_delegation_fence() {
  jq -e '
    [.hooks.PreToolUse[] | select(.matcher == "Bash") | .hooks[].command]
      | map(select(contains("mx-subagent-pretool-check.sh"))) | length == 1
  ' "$SETTINGS" >/dev/null || fail "Claude settings do not register exactly one remote merge guard"
  jq -e '
    [.hooks.PreToolUse[] | select(.matcher == "Bash") | .hooks[].command]
      == [
        "\"$CLAUDE_PROJECT_DIR\"/bin/mx-arm-pretool-check.sh --claude",
        "\"$CLAUDE_PROJECT_DIR\"/bin/mx-cd-pretool-check.sh --claude",
        "\"$CLAUDE_PROJECT_DIR\"/bin/mx-subagent-pretool-check.sh --claude"
      ]
  ' "$SETTINGS" >/dev/null || fail "Claude Bash supervision hooks changed"
  jq -e '.hooks.Stop[0].hooks[0].command | contains("mx-turnend-guard.sh")' "$SETTINGS" >/dev/null \
    || fail "Claude turn-end ownership changed"
  pass "Claude keeps supervision hooks and applies the merge guard only to Bash"
}

test_remote_merge_matrix_and_local_git_freedom() {
  local command rc
  for command in \
    'bin/mx-pr-merge.sh task https://github.com/acme/app/pull/17' \
    'gh pr merge 17 --squash' \
    "gh api graphql -f 'query=mutation { enablePullRequestAutoMerge(input: {}) }'" \
    "gh api graphql -f 'query=mutation { enqueuePullRequest(input: {}) }'" \
    'gh api repos/acme/app/pulls/17/merge -X PUT' \
    'git push origin HEAD:main'; do
    rc=0
    "$CHECK" --command "$command" >"$TMP_ROOT/deny.out" 2>"$TMP_ROOT/deny.err" || rc=$?
    [ "$rc" -eq 2 ] || fail "merge guard allowed: $command"
  done
  for command in \
    'git merge feature/one' \
    'git rebase main' \
    'git push origin HEAD:refs/heads/mx/task' \
    'gh pr create --fill' \
    'gh pr view 17 --json mergeStateStatus'; do
    "$CHECK" --command "$command" >/dev/null 2>&1 || fail "merge guard denied ordinary work: $command"
  done
  "$CHECK" --command 'bin/mx-pr-merge.sh --help' >/dev/null 2>&1 \
    || fail "merge guard denied read-only helper help"
  pass "supported remote merge forms are refused while local integration and branch publication remain available"
}

test_native_observers_are_non_authoritative_and_nonblocking() {
  local pi="$ROOT/cli/Runtime/.pi/extensions/mx-native-delegation-observe.ts"
  jq -e '
    .hooks.SubagentStart[0].hooks[0]
      | .async == true and (.command | contains("mx-native-observe.sh"))
  ' "$SETTINGS" >/dev/null || fail "Claude native-start observer is missing or blocking"
  jq -e '
    .hooks.SubagentStop[0].hooks[0]
      | .async == true and (.command | contains("--event result"))
  ' "$SETTINGS" >/dev/null || fail "Claude native-result observer is missing or blocking"
  grep -F 'pi.on("tool_call"' "$pi" >/dev/null || fail "Pi delegation start event is not observed"
  grep -F 'pi.on("tool_result"' "$pi" >/dev/null || fail "Pi delegation result event is not observed"
  grep -F 'child.stdin.end(JSON.stringify(payload))' "$pi" >/dev/null \
    || fail "Pi observer does not forward structured lifecycle evidence"
  ! grep -Eq 'block:[[:space:]]*true|process\.exit' "$pi" \
    || fail "Pi delegation observer can deny a native tool call"
  pass "Claude and Pi native observers record lifecycle without becoming delegation fences"
}

test_retained_primary_guards
test_every_tool_shape_is_allowed
test_stdin_transport_guards_only_remote_merge_actions
test_cursor_permission_protocol
test_compatibility_grammar_stays_bounded
test_claude_settings_keep_supervision_and_merge_guard_without_delegation_fence
test_remote_merge_matrix_and_local_git_freedom
test_native_observers_are_non_authoritative_and_nonblocking
