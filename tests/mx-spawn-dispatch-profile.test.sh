#!/usr/bin/env bash
# Behavior tests for mx-spawn.sh concrete dispatch profile flags.
#
# These tests drive mx-spawn through meta writing and launch construction with a
# fake tmux pane and a real isolated git worktree. The fake tmux captures the
# literal launch command sent with `tmux send-keys -l`, so assertions pin the
# command broker would run without starting any real harness.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SPAWN="$ROOT/bin/mx-spawn.sh"
TMP_ROOT=$(mx_test_tmproot mx-spawn-dispatch-profile)

make_spawn_fakebin() {
  local dir=$1 fakebin
  fakebin=$(mx_fakebin "$dir")
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
case "$*" in
  *"#{pane_current_path}"*) printf '%s\n' "${MX_FAKE_PANE_PATH:-}"; exit 0 ;;
  *"#{pane_id}"*)
    [ -z "${MX_FAKE_DROP_AFTER_SEND:-}" ] || [ ! -e "$MX_FAKE_DROP_AFTER_SEND" ] || exit 1
    printf '%%1\n'
    exit 0
    ;;
esac
case "${1:-}" in
  display-message) printf 'broker\n'; exit 0 ;;
  list-windows) exit 0 ;;
  new-window)
    for held_lock in "$MX_STATE_OVERRIDE"/.spawn-*.lock; do
      [ ! -d "$held_lock" ] || { printf 'task lock held across backend command\n' >&2; exit 79; }
    done
    printf '@1\n'; exit 0 ;;

  has-session|new-session|kill-window) exit 0 ;;
  send-keys)
    previous=
    for argument in "$@"; do
      if [ "$previous" = "-l" ]; then
        if [ "${MX_TEST_EXECUTE_PROVIDER_FIXTURE:-}" = 1 ]; then
          launch_script=${argument#\'}
          launch_script=${launch_script%\'}
          bash "$launch_script" >/dev/null 2>&1 </dev/null &
        else
          bash "$MX_TEST_REPO_ROOT/tests/inert-terminal-start.sh" "$argument"
        fi
      fi
      previous=$argument
    done
    case "$*" in *Enter*)
      if [ -n "${MX_FAKE_DROP_AFTER_SEND:-}" ] && [ -e "$MX_FAKE_DROP_AFTER_SEND.armed" ]; then
        : >"$MX_FAKE_DROP_AFTER_SEND"
      fi
    esac
    if [ -n "${MX_FAKE_LAUNCH_LOG:-}" ]; then
      prev=
      for a in "$@"; do
        if [ "$prev" = "-l" ]; then
          printf '%s\n' "$a" >> "$MX_FAKE_LAUNCH_LOG.submitted"
          launch_script=${a#\'}
          launch_script=${launch_script%\'}
          if [ -f "$launch_script" ]; then
            cat "$launch_script" >> "$MX_FAKE_LAUNCH_LOG"
            if grep -F 'MX_TASK_ID=' "$launch_script" >/dev/null \
              && [ -n "${MX_FAKE_DROP_AFTER_SEND:-}" ]; then
              : >"$MX_FAKE_DROP_AFTER_SEND.armed"
            fi
          else
            printf '%s\n' "$a" >> "$MX_FAKE_LAUNCH_LOG"
            case "$a" in *MX_TASK_ID=*)
              [ -z "${MX_FAKE_DROP_AFTER_SEND:-}" ] || : >"$MX_FAKE_DROP_AFTER_SEND.armed"
            esac
          fi
        fi
        prev=$a
      done
    fi
    exit 0
    ;;
esac
exit 0
SH
  chmod +x "$fakebin/tmux"
  printf '%s\n' "$fakebin"
}

make_spawn_case() {
  local name=$1 harness=$2 case_dir home proj wt fakebin launchlog id
  shift 2
  case_dir="$TMP_ROOT/$name"
  home="$case_dir/home"
  proj="$case_dir/project"
  wt="$case_dir/wt"
  launchlog="$case_dir/launch.log"
  fakebin=$(make_spawn_fakebin "$case_dir/fake")
  mkdir -p "$home/data" "$home/projects" "$home/state" "$home/config"
  printf '%s\n' "$harness" > "$home/config/actor-harness"
  mx_git_worktree "$proj" "$wt" "wt-$name"
  touch "$home/state/.last-watcher-beat"
  for id in "$@"; do
    mkdir -p "$home/data/$id"
    printf 'brief for %s\n' "$id" > "$home/data/$id/brief.md"
  done
  printf '%s\n' "$case_dir|$home|$proj|$wt|$fakebin|$launchlog"
}

enable_dispatch_profile() {
  local home=$1
  printf '%s\n' '{"rules":[{"when":"current events","use":{"harness":"claude","model":"claude-opus-4-6","effort":"high"}}],"default":{"harness":"codex","model":"gpt-5","effort":"medium"}}' \
    > "$home/config/actor-dispatch.json"
}

make_seeded_daemon_home() {
  local home=$1 id=$2
  mkdir -p "$home/bin" "$home/data"
  printf '# Multplx\n' > "$home/AGENTS.md"
  printf '%s\n' "$id" > "$home/.mx-daemon-home"
  printf 'charter for %s\n' "$id" > "$home/data/charter.md"
}

run_spawn() {
  local home=$1 wt=$2 fakebin=$3 launchlog=$4
  shift 4
  : > "$launchlog"
  MX_TEST_REPO_ROOT="$ROOT" MX_ROOT_OVERRIDE='' MX_HOME="$home" \
    MX_STATE_OVERRIDE="$home/state" MX_DATA_OVERRIDE="$home/data" \
    MX_PROJECTS_OVERRIDE="$home/projects" MX_CONFIG_OVERRIDE="$home/config" \
    MX_SPAWN_NO_GUARD=1 MX_FAKE_PANE_PATH="$wt" TMUX="fake,1,0" \
    MX_FAKE_LAUNCH_LOG="$launchlog" MX_FAKE_DROP_AFTER_SEND="${MX_FAKE_DROP_AFTER_SEND:-}" \
    PATH="$fakebin:$PATH" \
    "$SPAWN" "$@" 2>&1
}

read_case_record() {
  IFS='|' read -r CASE_DIR HOME_DIR PROJ_DIR WT_DIR FAKEBIN_DIR LAUNCH_LOG <<EOF
$1
EOF
}

assert_meta_profile() {
  local meta=$1 harness=$2 model=$3 effort=$4
  assert_grep "harness=$harness" "$meta" "meta missing harness=$harness"
  assert_grep "model=$model" "$meta" "meta missing model=$model"
  assert_grep "effort=$effort" "$meta" "meta missing effort=$effort"
}

assert_report_binding() {
  local launch=$1 home=$2 state=$3 id=$4 state_real home_real
  state_real=$(cd "$state" && pwd -P)
  home_real=$(cd "$home" && pwd -P)
  case "$launch" in
    *"MX_HOME='$home'"*|*"MX_HOME='$home_real'"*) : ;;
    *) fail "launch missing the actor's operational home"$'\n'"$launch" ;;
  esac
  assert_contains "$launch" "MX_TASK_ID='$id'" "launch missing the immutable task binding"
  local model attempt generation revision
  model=$(sed -n 's/^canonical_model=//p' "$state/$id.meta")
  attempt=$(printf '%s' "$model" | jq -r .attempt.id)
  generation=$(printf '%s' "$model" | jq -r .attempt.generation)
  revision=$(printf '%s' "$model" | jq -r .attempt.brief_revision)
  assert_contains "$launch" "MX_ATTEMPT_ID='$attempt'" 'launch lost accepted attempt'
  assert_contains "$launch" "MX_ATTEMPT_GENERATION='$generation'" 'launch lost attempt generation'
  assert_contains "$launch" "MX_BRIEF_REVISION='$revision'" 'launch lost accepted brief revision'

  assert_contains "$launch" "MX_REPORT_STATE_OVERRIDE='$state_real'" \
    "launch missing the exact parent status-state binding"
}

assert_remote_write_credentials_inherited() {
  local launch=$1
  assert_not_contains "$launch" 'env -u GH_TOKEN' \
    "agent launch still removes ambient GitHub authentication"
  assert_not_contains "$launch" 'GIT_CONFIG_KEY_0=credential.helper' \
    "agent launch still overlays the configured credential helper"
  assert_not_contains "$launch" 'remote.origin.pushurl' \
    "agent launch still overlays the origin push URL"
  assert_not_contains "$launch" 'IdentityAgent=none' \
    "agent launch still disables the configured SSH agent"
}

assert_claude_report_mcp_config() {
  local launch=$1 home=$2 state=$3 id=$4 config state_real
  config="$(sed -n 's/^tasktmp=//p' "$state/$id.meta")/report-mcp.json"
  state_real=$(cd "$state" && pwd -P)
  assert_contains "$launch" "--mcp-config '$config'" \
    "claude launch missing the per-task MCP config"
  assert_present "$config" "claude per-task MCP config was not generated"
  jq -e \
    --arg id "$id" --arg home "$home" --arg state "$state_real" \
    '.mcpServers.multplx_status |
      .type == "stdio" and
      (.command | endswith("/bin/mx-report-mcp")) and
      (.args | length == 0) and
      (.env.MX_ATTEMPT_ID | startswith("attempt-")) and
      .env.MX_ATTEMPT_GENERATION == "1" and
      .env.MX_BRIEF_REVISION == "1" and
      .env.MX_TASK_ID == $id and
      .env.MX_HOME == $home and
      .env.MX_REPORT_STATE_OVERRIDE == $state and
      (.env.MX_RUST_SOURCE_ROOT | startswith("/")) and
      (.env.MX_RUST_BIN | startswith("/")) and
      .env.MX_LAUNCH_BIN_PATH == .env.MX_RUST_BIN and
      .env.MX_MULTICALL_EXPLICIT == "1"' \
    "$config" >/dev/null || fail "claude MCP config has the wrong task-bound server entry"
}

test_no_profile_keeps_claude_profile_defaults() {
  local rec id out status launch
  id=profile-off-z1
  rec=$(make_spawn_case profile-off claude "$id")
  read_case_record "$rec"

  out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
  status=$?
  expect_code 0 "$status" "claude spawn without profile flags should succeed"
  assert_contains "$out" "spawned $id harness=claude" "spawn did not report claude"
  assert_meta_profile "$HOME_DIR/state/$id.meta" claude default default

  launch=$(cat "$LAUNCH_LOG")
  assert_report_binding "$launch" "$HOME_DIR" "$HOME_DIR/state" "$id"
  assert_remote_write_credentials_inherited "$launch"
  assert_claude_report_mcp_config "$launch" "$HOME_DIR" "$HOME_DIR/state" "$id"
  assert_contains "$launch" "CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false" \
    "no-profile claude launch lost its environment"
  assert_contains "$launch" "exec claude --dangerously-skip-permissions" \
    "no-profile claude launch lost its direct harness execution or flags"
  assert_contains "$launch" "MX_MULTICALL_EXPLICIT=1 '$MX_RUST_BIN' operational-input encode launch-brief" \
    "no-profile claude launch did not use the direct canonical launch-kind encoder"
  pass "no --model/--effort records defaults and types the claude launch instructions"
}

test_active_dispatch_profile_requires_explicit_harness_for_ship() {
  local rec id out status
  id=profile-required-delivery-z11
  rec=$(make_spawn_case profile-required-delivery claude "$id")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"

  out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
  status=$?
  expect_code 1 "$status" "delivery spawn without explicit harness should fail when dispatch profiles are active"
  assert_contains "$out" "config/subagent-dispatch.json (legacy actor-dispatch.json) is active - pass an explicit harness resolved from the dispatch rules" \
    "spawn did not explain the dispatch-profile backstop"
  assert_absent "$HOME_DIR/state/$id.meta" "delivery refusal should happen before meta is written"
  pass "active actor-dispatch profile requires an explicit harness for delivery spawns"
}

test_active_dispatch_profile_requires_explicit_harness_for_scout() {
  local rec id out status
  id=profile-required-scout-z12
  rec=$(make_spawn_case profile-required-scout claude "$id")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"

  out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" --scout)
  status=$?
  expect_code 1 "$status" "scout spawn without explicit harness should fail when dispatch profiles are active"
  assert_contains "$out" "config/subagent-dispatch.json (legacy actor-dispatch.json) is active - pass an explicit harness resolved from the dispatch rules" \
    "scout refusal did not explain the dispatch-profile backstop"
  assert_absent "$HOME_DIR/state/$id.meta" "scout refusal should happen before meta is written"
  pass "active actor-dispatch profile requires an explicit harness for scout spawns"
}

test_active_dispatch_profile_allows_explicit_harness() {
  local rec id out status launch
  id=profile-explicit-z13
  rec=$(make_spawn_case profile-explicit claude "$id")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"

  out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$id" "$PROJ_DIR" --harness codex --model gpt-5 --effort high)
  status=$?
  expect_code 0 "$status" "explicit harness should satisfy active dispatch-profile requirement"
  assert_contains "$out" "spawned $id harness=codex" "spawn did not report explicit codex harness"
  assert_meta_profile "$HOME_DIR/state/$id.meta" codex gpt-5 high
  launch=$(cat "$LAUNCH_LOG")
  assert_report_binding "$launch" "$HOME_DIR" "$HOME_DIR/state" "$id"
  assert_contains "$launch" "codex -c 'mcp_servers.multplx_status=" \
    "explicit codex launch did not receive the report_status MCP server"
  assert_contains "$launch" 'MX_RUST_BIN="' \
    "Codex report_status MCP server did not bind its runtime binary"
  assert_contains "$launch" 'MX_LAUNCH_BIN_PATH="' \
    "Codex report_status MCP server did not bind its launcher binary alias"
  assert_contains "$launch" 'MX_MULTICALL_EXPLICIT="1"' \
    "Codex report_status MCP server did not select internal command dispatch"
  assert_contains "$launch" "--model 'gpt-5' -c 'model_reasoning_effort=\"high\"' --dangerously-bypass-approvals-and-sandbox" \
    "explicit harness launch did not thread model and effort"
  pass "active actor-dispatch profile allows an explicit resolved harness"
}

test_active_dispatch_profile_allows_positional_harness() {
  local rec id out status
  id=profile-positional-z14
  rec=$(make_spawn_case profile-positional claude "$id")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"

  out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$id" "$PROJ_DIR" codex --model gpt-5 --effort high)
  status=$?
  expect_code 0 "$status" "positional harness should satisfy active dispatch-profile requirement"
  assert_contains "$out" "spawned $id harness=codex" "spawn did not report positional codex harness"
  assert_meta_profile "$HOME_DIR/state/$id.meta" codex gpt-5 high
  pass "active actor-dispatch profile allows the legacy positional harness form"
}

test_active_dispatch_profile_refuses_raw_launch_command() {
  local rec id out status
  id=profile-raw-z15
  rec=$(make_spawn_case profile-raw claude "$id")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"

  out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$id" "$PROJ_DIR" "custom-agent --flag")
  status=$?
  expect_code 1 "$status" "raw launch command should be refused before backend creation"
  assert_contains "$out" "no launch template for harness 'custom-agent --flag'" \
    "raw launch command refusal did not name the unverified harness"
  assert_absent "$HOME_DIR/state/$id.meta" "raw launch command published metadata"
  [ ! -s "$LAUNCH_LOG" ] || fail "raw launch command reached the backend"
  pass "active actor-dispatch profile refuses raw launch commands"
}

test_claude_threads_model_and_effort() {
  local rec id out status launch
  id=profile-claude-z2
  rec=$(make_spawn_case profile-claude claude "$id")
  read_case_record "$rec"

  out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" --model sonnet --effort high)
  status=$?
  expect_code 0 "$status" "claude spawn with profile flags should succeed"
  assert_meta_profile "$HOME_DIR/state/$id.meta" claude sonnet high
  launch=$(cat "$LAUNCH_LOG")
  assert_report_binding "$launch" "$HOME_DIR" "$HOME_DIR/state" "$id"
  assert_claude_report_mcp_config "$launch" "$HOME_DIR" "$HOME_DIR/state" "$id"
  assert_contains "$launch" "--model 'sonnet' --effort 'high'" \
    "claude launch did not thread model and effort flags"
  pass "claude receives --model and --effort profile flags"
}

test_codex_threads_model_and_effort() {
  local rec id out status launch
  id=profile-codex-z3
  rec=$(make_spawn_case profile-codex codex "$id")
  read_case_record "$rec"

  out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" --model gpt-5 --effort high)
  status=$?
  expect_code 0 "$status" "codex spawn with profile flags should succeed"
  assert_meta_profile "$HOME_DIR/state/$id.meta" codex gpt-5 high
  launch=$(cat "$LAUNCH_LOG")
  assert_report_binding "$launch" "$HOME_DIR" "$HOME_DIR/state" "$id"
  assert_contains "$launch" "codex -c 'mcp_servers.multplx_status=" \
    "codex launch did not receive the report_status MCP server"
  assert_contains "$launch" "--model 'gpt-5' -c 'model_reasoning_effort=\"high\"' --dangerously-bypass-approvals-and-sandbox" \
    "codex launch did not thread model and reasoning effort config"
  pass "codex receives --model and model_reasoning_effort profile flags"
}

test_codex_omits_invalid_max_effort() {
  local rec id out status launch
  id=profile-codex-max-z4
  rec=$(make_spawn_case profile-codex-max codex "$id")
  read_case_record "$rec"

  out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" --model gpt-5 --effort max)
  status=$?
  expect_code 0 "$status" "codex spawn with unsupported max effort should omit the effort flag"
  assert_meta_profile "$HOME_DIR/state/$id.meta" codex gpt-5 max
  launch=$(cat "$LAUNCH_LOG")
  assert_report_binding "$launch" "$HOME_DIR" "$HOME_DIR/state" "$id"
  assert_contains "$launch" "codex -c 'mcp_servers.multplx_status=" \
    "codex max-effort launch lost the report_status MCP server"
  assert_contains "$launch" "--model 'gpt-5' --dangerously-bypass-approvals-and-sandbox" \
    "codex launch did not preserve the model flag when max effort was omitted"
  assert_not_contains "$launch" "model_reasoning_effort" "codex launch must omit unsupported max reasoning effort"
  pass "codex omits unsupported max effort instead of passing a bad config value"
}

test_launch_fields_remain_literal_shell_data() {
  local rec id out status launch sentinel argv_log model
  id=profile-quoted-z18
  rec=$(make_spawn_case "profile-quote's" codex "$id")
  read_case_record "$rec"
  sentinel="$CASE_DIR/injected"
  argv_log="$CASE_DIR/codex.argv"
  model="gpt';touch\${IFS}\"\${MX_QUOTE_SENTINEL}\";\$(printf\${IFS}BAD);\`printf\${IFS}BAD\`;#λ"

  out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$id" "$PROJ_DIR" --model "$model" --effort "x'high")
  status=$?
  expect_code 0 "$status" "apostrophe-bearing launch fields should remain representable"
  launch=$(cat "$LAUNCH_LOG")
  cat >"$FAKEBIN_DIR/codex" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$@" >"${MX_CAPTURE_ARGV:?}"
SH
  chmod +x "$FAKEBIN_DIR/codex"
  MX_QUOTE_SENTINEL="$sentinel" MX_CAPTURE_ARGV="$argv_log" PATH="$FAKEBIN_DIR:$PATH" /bin/bash -c "$launch"
  assert_absent "$sentinel" "shell syntax embedded in a model value executed during launch"
  grep -Fqx -- "$model" "$argv_log" \
    || fail "model bytes changed across the interactive shell boundary"
  grep -Fq -- "x'high" "$argv_log" \
    || fail "effort bytes changed across the interactive shell boundary"
  pass "apostrophes and shell metacharacters remain literal launch data"
}

test_model_labels_refuse_before_allocation_or_backend() {
  local rec id out status before sentinel model
  id=profile-model-label-z20
  rec=$(make_spawn_case profile-model-label codex "$id")
  read_case_record "$rec"
  before=$(git -C "$PROJ_DIR" worktree list --porcelain)
  out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$id" "$PROJ_DIR" --model 'GPT-6 Luna')
  status=$?
  expect_code 1 "$status" 'display-label model must fail before launch'
  assert_contains "$out" 'gpt-6-luna' 'model diagnostic omitted canonical ID guidance'
  assert_absent "$HOME_DIR/state/$id.meta" 'display label published task metadata'
  [ ! -s "$LAUNCH_LOG" ] || fail 'display label reached backend launch'
  [ "$(git -C "$PROJ_DIR" worktree list --porcelain)" = "$before" ] \
    || fail 'display label allocated a worktree'
  sentinel="$CASE_DIR/injected"
  model="gpt'; touch '$sentinel'; \$(printf BAD); \`printf BAD\`; # λ"
  out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$id" "$PROJ_DIR" --model "$model")
  status=$?
  expect_code 1 "$status" 'whitespace-bearing hostile model must fail before launch'
  assert_contains "$out" 'model selection' 'hostile whitespace model bypassed model preflight'
  assert_absent "$sentinel" 'hostile model input executed before preflight'
  assert_absent "$HOME_DIR/state/$id.meta" 'hostile model published task metadata'
  [ ! -s "$LAUNCH_LOG" ] || fail 'hostile whitespace model reached backend launch'
  [ "$(git -C "$PROJ_DIR" worktree list --porcelain)" = "$before" ] \
    || fail 'hostile whitespace model allocated a worktree'
  pass 'display labels and whitespace-bearing shell payloads refuse before allocation or backend'
}

test_spawn_refuses_endpoint_loss_after_submission() {
  local rec id out status drop
  id=profile-endpoint-loss-z19
  rec=$(make_spawn_case profile-endpoint-loss codex "$id")
  read_case_record "$rec"
  drop="$CASE_DIR/drop-endpoint"

  export MX_FAKE_DROP_AFTER_SEND="$drop"
  out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
  status=$?
  unset MX_FAKE_DROP_AFTER_SEND
  expect_code 1 "$status" "spawn should fail when its exact endpoint disappears after Enter"
  assert_contains "$out" "did not survive command submission" \
    "endpoint loss did not produce an actionable launch failure"
  assert_present "$HOME_DIR/state/$id.meta" 'endpoint loss discarded accepted task identity'
  sed -n 's/^canonical_model=//p' "$HOME_DIR/state/$id.meta" | jq -e '.schedule.state == "waiting-external" and (.schedule.waiting_condition | contains("launch failed"))' >/dev/null || fail 'failed launch appeared running'
  assert_present "$HOME_DIR/state/brief-revisions/$id-1.md" 'failed launch lost accepted brief'
  pass "spawn preserves task identity, accepted brief and explicit launch-failure state"
}

test_pi_threads_model_and_max_effort() {
  local rec id out status launch state_real extension
  id=profile-pi-z8
  rec=$(make_spawn_case profile-pi pi "$id")
  read_case_record "$rec"
  local marker=.agents/skills/worker-fixture/SKILL.md assigned
  mkdir -p "$PROJ_DIR/${marker%/*}"
  printf '%s\n' --- 'name: worker-fixture' 'description: committed worker skill' --- 'Private fixture instructions' > "$PROJ_DIR/$marker"
  git -C "$PROJ_DIR" add "$marker" || fail 'could not stage worker skill'
  git -C "$PROJ_DIR" -c user.name=Fixture -c user.email=fixture@example.invalid commit -qm 'Add project skill' || fail 'could not commit worker skill'
  printf '%s\n' --- 'name: worker-fixture' 'description: dirty source skill' --- 'Uncommitted instructions' > "$PROJ_DIR/$marker"

  out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" \
    --model openai-codex/gpt-5.6-sol --effort max)
  status=$?
  expect_code 0 "$status" "pi spawn with max effort should succeed"
  assert_meta_profile "$HOME_DIR/state/$id.meta" pi openai-codex/gpt-5.6-sol max
  launch=$(cat "$LAUNCH_LOG")
  assert_report_binding "$launch" "$HOME_DIR" "$HOME_DIR/state" "$id"
  assert_contains "$launch" "pi --model 'openai-codex/gpt-5.6-sol' --thinking 'max' -e" \
    "pi launch did not thread the requested model and max thinking level"
  state_real=$(cd "$HOME_DIR/state" && pwd -P)
  extension="$state_real/$id.pi-ext.ts"
  assert_contains "$launch" "-e '$extension'" "pi launch lost its per-task turn-end extension"
  assert_present "$extension" "pi spawn did not write the required turn-end extension before launch"
  assert_contains "$(cat "$extension")" "pi.on(\"turn_end\"" "pi extension did not observe completed turns"
  assert_contains "$(cat "$extension")" "$state_real/$id.turn-ended" \
    "pi extension did not bind the task's turn-end signal"
  [ "$(mx_test_stat_mode "$extension")" = 600 ] || fail "pi extension is not owner-only"
  assert_not_contains "$launch" "MX_MULTPLX_PI_LAUNCH_BRIEF=" \
    "pi launch still exports the removed Calm input-reroute binding"
  assert_contains "$launch" "MX_MULTICALL_EXPLICIT=1 '$MX_RUST_BIN' operational-input encode launch-brief" \
    "pi launch lost the direct canonical typed launch-brief encoder"
  assigned=$(sed -n 's/^worktree=//p' "$HOME_DIR/state/$id.meta")
  [ -n "$assigned" ] || fail 'missing worker checkout'
  assert_contains "$launch" "$assigned/$marker" 'worker skill came from the wrong checkout'
  assert_contains "$launch" 'committed worker skill' 'worker skill description was missing'
  assert_not_contains "$launch" 'dirty source skill' 'worker used uncommitted source instructions'
  assert_not_contains "$launch" 'Private fixture instructions' 'worker launch included a skill body'
  pass "pi receives profile flags, scoped skill metadata and a private extension bound to the task's turn-end signal"
}

test_cursor_private_plugin_and_effort_model() {
  local rec id out status launch plugin
  id=profile-cursor-z17
  rec=$(make_spawn_case profile-cursor cursor "$id")
  read_case_record "$rec"

  out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" \
    --model composer-2 --effort high)
  status=$?
  expect_code 0 "$status" "cursor spawn with profile flags should succeed"
  assert_meta_profile "$HOME_DIR/state/$id.meta" cursor composer-2 high
  launch=$(cat "$LAUNCH_LOG")
  plugin="$(sed -n 's/^tasktmp=//p' "$HOME_DIR/state/$id.meta")/cursor-turnend-plugin"
  assert_contains "$launch" "agent --sandbox enabled --trust --plugin-dir '$plugin' --model 'composer-2[effort=high]'" \
    "cursor launch did not preserve sandbox, scoped trust, and effort model token"
  assert_present "$plugin/.cursor-plugin/plugin.json" "cursor private plugin manifest missing"
  assert_present "$plugin/hooks/hooks.json" "cursor private plugin hook map missing"
  assert_present "$plugin/hooks/stop.sh" "cursor private stop hook missing"
  assert_grep "$id.turn-ended'" "$plugin/hooks/stop.sh" \
    "cursor private stop hook is not bound to the task turn-end marker"
  [ "$(mx_test_stat_mode "$plugin/hooks/stop.sh")" = 700 ] \
    || fail "cursor private stop hook is not executable owner-only"
  pass "cursor spawn enforces sandbox, scoped trust, private stop plugin, and effort model token"
}

test_batch_forwards_shared_profile_flags() {
  local rec id1 id2 out status
  id1=profile-batch-a-z9
  id2=profile-batch-b-z10
  rec=$(make_spawn_case profile-batch claude "$id1" "$id2")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"

  out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$id1=$PROJ_DIR" "$id2=$PROJ_DIR" --harness codex --model gpt-5 --effort high)
  status=$?
  expect_code 0 "$status" "batch spawn with shared profile flags should succeed"
  assert_contains "$out" "spawned $id1 harness=codex" "first batch task did not use shared harness"
  assert_contains "$out" "spawned $id2 harness=codex" "second batch task did not use shared harness"
  assert_meta_profile "$HOME_DIR/state/$id1.meta" codex gpt-5 high
  assert_meta_profile "$HOME_DIR/state/$id2.meta" codex gpt-5 high
  pass "batch dispatch forwards shared --harness, --model, and --effort to every pair"
}

test_active_dispatch_profile_does_not_block_daemon_launch() {
  local rec id sm out status launch
  id=profile-daemon-z16
  rec=$(make_spawn_case profile-daemon codex "$id")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"
  sm="$CASE_DIR/daemon-home"
  make_seeded_daemon_home "$sm" "$id"
  mkdir -p "$HOME_DIR/.agents/skills/daemon-fixture"
  printf '%s\n' --- 'name: daemon-fixture' 'description: inherited daemon skill' --- 'Private instructions' > "$HOME_DIR/.agents/skills/daemon-fixture/SKILL.md"

  out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$sm" --daemon)
  status=$?
  expect_code 0 "$status" "daemon spawn should be exempt from the dispatch-profile explicit harness requirement"
  assert_contains "$out" "spawned $id harness=codex kind=daemon" "daemon launch did not use daemon harness resolution"
  assert_grep "kind=daemon" "$HOME_DIR/state/$id.meta" "daemon meta missing kind=daemon"
  assert_meta_profile "$HOME_DIR/state/$id.meta" codex default default
  launch=$(cat "$LAUNCH_LOG")
  assert_report_binding "$launch" "$sm" "$HOME_DIR/state" "$id"
  assert_remote_write_credentials_inherited "$launch"
  assert_contains "$launch" "codex -c 'mcp_servers.multplx_status=" \
    "daemon codex launch did not receive the parent-bound report_status MCP server"
  assert_contains "$launch" 'inherited daemon skill' 'standing agent did not inherit the owner catalog'
  pass "active actor-dispatch profile does not block daemon launches"
}

test_interrupted_intent_refuses_duplicate_external_launch() {
  local rec id out status attempt
  id=reserved-before-endpoint
  rec=$(make_spawn_case durable-intent codex "$id")
  read_case_record "$rec"
  out=$(MX_SPAWN_FAULT=after-intent run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
  status=$?
  expect_code 1 "$status" 'fault after durable intent did not interrupt'
  assert_present "$HOME_DIR/state/.spawn-$id.intent" 'interruption lost durable intent'
  assert_absent "$HOME_DIR/state/.spawn-$id.lock" 'external launch retained a task lock'
  [ ! -s "$LAUNCH_LOG" ] || fail 'intent interruption started an external harness'
  attempt=$(jq -r .attempt.id "$HOME_DIR/state/.spawn-$id.intent")
  out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" --replace-attempt "$attempt")
  status=$?
  expect_code 1 "$status" 'unresolved intent allowed duplicate external execution'
  assert_contains "$out" 'interrupted launch intent' 'retry did not identify retained unfinished launch'
  [ ! -s "$LAUNCH_LOG" ] || fail 'unresolved retry started another harness'
  pass 'durable prelaunch intent survives interruption and blocks uncertain duplicate execution'
}

test_common_assignment_and_replacement() {
  local rec id out status first second
  id=common-research-implementation
  rec=$(make_spawn_case common-role codex "$id")
  read_case_record "$rec"
  out=$(DEEP_REVIEW_GATE=1 run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" --role researcher --output implementation --yolo on)
  status=$?
  expect_code 0 "$status" "sub-agent delegation retained a kind permission gate: $out"
  first=$(sed -n 's/^canonical_model=//p' "$HOME_DIR/state/$id.meta" | jq -r '.attempt.id')
  sed -n 's/^canonical_model=//p' "$HOME_DIR/state/$id.meta" | jq -e '.role == "researcher" and .artifact == "implementation" and .persistent == false and .schedule.state == "running" and .runtime.session_id == null and .project.starting_revision != ""' >/dev/null || fail 'common model lost independent assignment/output facts'
  assert_grep 'yolo=off' "$HOME_DIR/state/$id.meta" 'legacy yolo regained authority'
  out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" --replace-attempt "$first")
  status=$?
  expect_code 0 "$status" "explicit reconciled replacement failed: $out"
  second=$(sed -n 's/^canonical_model=//p' "$HOME_DIR/state/$id.meta" | jq -r '.attempt.id')
  [ "$first" != "$second" ] || fail 'replacement reused attempt identity'
  sed -n 's/^canonical_model=//p' "$HOME_DIR/state/$id.meta" | jq -e --arg first "$first" '.attempt.generation == 2 and .prior_attempts[0].id == $first' >/dev/null || fail 'replacement lost previous generation'
  pass 'roles and outputs share delegation, and explicit replacement preserves prior attempt identity'
}

test_canonical_harness_alias_conflict() {
  local rec id out status
  id=config-conflict
  rec=$(make_spawn_case canonical-alias codex "$id")
  read_case_record "$rec"
  printf 'claude\n' > "$HOME_DIR/config/subagent-harness"
  out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
  status=$?
  expect_code 1 "$status" 'conflicting canonical/legacy defaults were selected arbitrarily'
  assert_contains "$out" 'conflicting config/subagent-harness' 'alias conflict was not actionable'
  assert_absent "$HOME_DIR/state/$id.meta" 'conflicting aliases created a task'
  pass 'conflicting canonical and legacy harness defaults refuse before launch'
}

test_stale_harness_paths_skip_shims_and_preserve_overrides() {
  local spec harness program variable mode rec id out status launch shim expected tool
  for spec in codex:codex:MX_REAL_CODEX claude:claude:MX_REAL_CLAUDE cursor:cursor-agent:MX_REAL_CURSOR_AGENT pi:pi:MX_REAL_PI; do
    IFS=: read -r harness program variable <<EOF
$spec
EOF
    for mode in stale override; do
      id="recover-$harness-$mode"
      rec=$(make_spawn_case "$id" "$harness" "$id")
      read_case_record "$rec"
      shim="$CASE_DIR/shims"
      mkdir -p "$shim" "$CASE_DIR/providers" "$CASE_DIR/tools"
      for tool in jq rg; do
        ln -s "$(command -v "$tool")" "$CASE_DIR/tools/$tool"
      done
      printf '#!/bin/sh\nexit 97\n' > "$shim/$program"
      printf '#!/usr/bin/env python3\nimport time\ntime.sleep(2)\n' > "$CASE_DIR/providers/provider-entry"
      chmod +x "$shim/$program" "$CASE_DIR/providers/provider-entry"
      ln -s provider-entry "$CASE_DIR/providers/$program"
      expected="$(cd "$CASE_DIR/providers" && pwd -P)/provider-entry"
      if [ "$mode" = override ]; then
        expected="$CASE_DIR/custom-provider"
        cp "$CASE_DIR/providers/provider-entry" "$expected"
        chmod +x "$expected"
        printf -v "$variable" '%s' "$expected"
      else
        printf -v "$variable" '%s' "$CASE_DIR/removed-version/$program"
      fi
      export "$variable"
      out=$(MX_TEST_EXECUTE_PROVIDER_FIXTURE=1 MX_SHIM_DIR="$shim" PATH="$shim:$CASE_DIR/providers:$CASE_DIR/tools:/usr/bin:/bin:/usr/sbin:/sbin" run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" --harness "$harness")
      status=$?
      unset "$variable"
      expect_code 0 "$status" "$harness $mode recovery failed: $out"
      launch=$(cat "$LAUNCH_LOG")
      assert_contains "$launch" "'$expected' " "$harness did not use the resolved executable"
    done
  done
  pass 'typed spawn recovers all supported harness paths, skips shims, and preserves executable overrides'
}

test_no_profile_keeps_claude_profile_defaults
test_active_dispatch_profile_requires_explicit_harness_for_ship
test_active_dispatch_profile_requires_explicit_harness_for_scout
test_active_dispatch_profile_allows_explicit_harness
test_active_dispatch_profile_allows_positional_harness
test_active_dispatch_profile_refuses_raw_launch_command
test_claude_threads_model_and_effort
test_codex_threads_model_and_effort
test_codex_omits_invalid_max_effort
test_stale_harness_paths_skip_shims_and_preserve_overrides
test_launch_fields_remain_literal_shell_data
test_model_labels_refuse_before_allocation_or_backend
test_spawn_refuses_endpoint_loss_after_submission
test_pi_threads_model_and_max_effort
test_cursor_private_plugin_and_effort_model
test_batch_forwards_shared_profile_flags
test_active_dispatch_profile_does_not_block_daemon_launch
test_common_assignment_and_replacement
test_canonical_harness_alias_conflict
test_interrupted_intent_refuses_duplicate_external_launch

echo "# all mx-spawn-dispatch-profile tests passed"
