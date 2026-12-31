#!/usr/bin/env bash
# Deterministic installer, path, harness, lock, backend, and delegation tests.
set -u

# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

INSTALLER=$ROOT/bin/mx-launcher-install.sh
RUST_BINARY=${MX_RUST_BIN:-$ROOT/target/release/mx}
mx_test_tmproot_into TMP_ROOT mx-launcher
TMP_ROOT=$(cd "$TMP_ROOT" && pwd -P)

make_runtime() {
  local target=$1 source_file runtime_binary=${2:-$RUST_BINARY}
  mkdir -p "$target/bin" "$target/.agents/skills" "$target/share/shell/shims" "$target/target/release"
  for source_file in \
    mx-launcher.sh mx-launcher-install.sh \
    mx-launch-harness.sh mx-rust-runtime.sh mx-lock.sh mx-session-lock-lib.sh \
    mx-maintainer-override-lib.sh mx-override-bindings.sh mx-wake-lib.sh \
    mx-native-observe.sh mx-subagent-pretool-check.sh mx-codex-idle.sh mx-turnend-guard.sh; do
    cp "$ROOT/bin/$source_file" "$target/bin/$source_file"
  done
  cp "$runtime_binary" "$target/target/release/mx"
  cp "$ROOT/share/shell/multplx.bash" "$target/share/shell/multplx.bash"
  cp "$ROOT/share/shell/multplx.zsh" "$target/share/shell/multplx.zsh"
  cp "$ROOT/share/shell/shims/claude" "$target/share/shell/shims/claude"
  cp "$ROOT/share/shell/shims/codex" "$target/share/shell/shims/codex"
  cp "$ROOT/share/shell/shims/agent" "$target/share/shell/shims/agent"
  cp "$ROOT/share/shell/shims/cursor-agent" "$target/share/shell/shims/cursor-agent"
  cp "$ROOT/share/shell/shims/pi" "$target/share/shell/shims/pi"
  chmod +x "$target/bin/"*.sh "$target/share/shell/shims/"* "$target/target/release/mx"
  printf '# launcher fixture\n' >"$target/AGENTS.md"
  printf '# skill fixture\n' >"$target/.agents/skills/fixture.md"
  git -C "$target" init -q
  git -C "$target" add -A
  git -C "$target" -c user.name='Multplx Tests' -c user.email='tests@example.invalid' commit -qm initial
}

install_fixture() {
  local case_dir=$1 root=$2
  mkdir -p "$case_dir"
  "$INSTALLER" \
    --root "$root" \
    --bin-dir "$case_dir/bin" \
    --config-dir "$case_dir/config" \
    --data-dir "$case_dir/data" >/dev/null
}

make_fake_harnesses() {
  local fakebin=$1 harness
  mkdir -p "$fakebin"
  for harness in claude codex agent pi; do
    cat >"$fakebin/$harness" <<'SH'
#!/usr/bin/env bash
set -u
record=${MX_FAKE_HARNESS_RECORD:?}
mkdir -p "$record"
pwd -P >"$record/cwd"
printf '%s\n' "${MX_ROOT_OVERRIDE:-}" >"$record/root"
printf '%s\n' "${MX_HOME:-}" >"$record/home"
printf '%s\n' "${MX_CALLER_CWD:-}" >"$record/caller"
printf '%s\n' "${MX_BACKEND-unset}" >"$record/backend"
printf '%s\n' "${TMUX-unset}" >"$record/tmux"
printf '%s\n' "${HERDR_ENV-unset}" >"$record/herdr"
printf '%s\n' "${CMUX_WORKSPACE_ID-unset}" >"$record/cmux"
printf '%s\n' "${GH_TOKEN-unset}" >"$record/gh-token"
printf '%s\n' "${GH_CONFIG_DIR-unset}" >"$record/gh-config-dir"
printf '%s\n' "${SSH_AUTH_SOCK-unset}" >"$record/ssh-auth-sock"
printf '%s\n' "${GIT_CONFIG_COUNT-unset}" >"$record/git-config-count"
printf '%s\n' "${GIT_CONFIG_KEY_0-unset}" >"$record/git-config-key-0"
printf '%s\n' "${GIT_CONFIG_VALUE_0-unset}" >"$record/git-config-value-0"
printf '%s\n' "$#" >"$record/argc"
i=0
for arg in "$@"; do
  printf '%s' "$arg" >"$record/arg.$i"
  i=$((i + 1))
done
SH
    chmod +x "$fakebin/$harness"
  done
}

test_existing_install_paths_and_literal_safety() {
  local case_dir="$TMP_ROOT/existing space ü;'quote;\$(safe)" root="$TMP_ROOT/runtime space ü;'quote;\$(safe)"
  local before marker output status checksum separate_case separate_home
  make_runtime "$root"
  install_fixture "$case_dir" "$root"

  [ "$(cat "$case_dir/config/root")" = "$root" ] || fail "installer did not record literal root"
  [ "$(cat "$case_dir/config/home")" = "$root" ] || fail "existing mode did not preserve root as home"
  for part in config data projects state; do
    [ -d "$root/$part" ] || fail "existing mode did not create $part"
  done
  output=$("$case_dir/bin/multplx" paths 2>&1) \
    || fail "installed launcher paths command failed: $output"
  assert_contains "$output" "root=$root" "paths root mismatch"
  assert_contains "$output" "home=$root" "paths home mismatch"
  assert_contains "$output" "bin=$case_dir/bin/multplx" "paths bootstrap mismatch"

  checksum=$(shasum -a 256 "$case_dir/bin/multplx" | awk '{print $1}')
  install_fixture "$case_dir" "$root"
  [ "$(shasum -a 256 "$case_dir/bin/multplx" | awk '{print $1}')" = "$checksum" ] \
    || fail "compatible reinstall changed bootstrap bytes"

  separate_case="$TMP_ROOT/adopted-separate-case"
  separate_home="$TMP_ROOT/adopted-separate-home"
  printf 'adopted checkout may be dirty\n' >"$root/untracked-development-file"
  "$INSTALLER" --root "$root" --home "$separate_home" \
    --bin-dir "$separate_case/bin" --config-dir "$separate_case/config" \
    --data-dir "$separate_case/data" >/dev/null
  [ "$(cat "$separate_case/config/home")" = "$separate_home" ] \
    || fail "adopted install did not preserve the independently selected home"
  "$separate_case/bin/multplx" paths >/dev/null \
    || fail "adopted checkout with a separate home was mistaken for a managed runtime"

  marker="$case_dir/evaluated"
  printf '\$(touch %s)\n' "$marker" >"$case_dir/config/root"
  if output=$("$case_dir/bin/multplx" paths 2>&1); then status=0; else status=$?; fi
  expect_code 2 "$status" "shell syntax in root record"
  [ ! -e "$marker" ] || fail "path file was evaluated as shell code"
  assert_contains "$output" "path is not absolute" "malformed literal path diagnostic missing"

  printf '%s\nextra\n' "$root" >"$case_dir/config/root"
  if "$case_dir/bin/multplx" paths >/dev/null 2>&1; then status=0; else status=$?; fi
  expect_code 2 "$status" "extra path-file line"

  printf '%s\0\n' "$root" >"$case_dir/config/root"
  if "$case_dir/bin/multplx" paths >/dev/null 2>&1; then status=0; else status=$?; fi
  expect_code 2 "$status" "NUL path-file byte"
  pass "existing install is literal, atomic, idempotent, and path-safe"
}

test_collisions_uninstall_and_private_preservation() {
  local root="$TMP_ROOT/collision-root" case_dir="$TMP_ROOT/collision-case" status
  make_runtime "$root"
  mkdir -p "$case_dir/bin" "$case_dir/config" "$root/config" "$root/data" "$root/state" "$root/projects"
  printf 'unrelated\n' >"$case_dir/bin/multplx"
  if install_fixture "$case_dir" "$root" >/dev/null 2>&1; then status=0; else status=$?; fi
  expect_code 2 "$status" "unrelated bootstrap collision"
  [ "$(cat "$case_dir/bin/multplx")" = unrelated ] || fail "collision overwrote unrelated bootstrap"

  rm -f "$case_dir/bin/multplx"
  printf 'symlink target\n' >"$case_dir/bin/not-the-launcher"
  ln -s not-the-launcher "$case_dir/bin/multplx"
  if install_fixture "$case_dir" "$root" >/dev/null 2>&1; then status=0; else status=$?; fi
  expect_code 2 "$status" "linked bootstrap collision"
  [ -L "$case_dir/bin/multplx" ] || fail "collision replaced a linked bootstrap"
  rm -f "$case_dir/bin/multplx"
  install_fixture "$case_dir" "$root"
  printf 'private sentinel\n' >"$root/data/private-sentinel"
  "$INSTALLER" --uninstall \
    --bin-dir "$case_dir/bin" --config-dir "$case_dir/config" --data-dir "$case_dir/data" >/dev/null
  [ ! -e "$case_dir/bin/multplx" ] && [ ! -e "$case_dir/bin/mx" ] || fail "uninstall left bootstrap or mx"
  [ ! -e "$case_dir/config/root" ] && [ ! -e "$case_dir/config/home" ] \
    || fail "uninstall left path records"
  [ "$(cat "$root/data/private-sentinel")" = 'private sentinel' ] \
    || fail "uninstall changed private operational data"
  pass "collisions refuse and uninstall preserves runtime and private data"
}

test_atomic_interruption_recovery() {
  local root="$TMP_ROOT/atomic-root" source="$TMP_ROOT/atomic-managed-source"
  local target case_dir status
  make_runtime "$root"
  for target in root home multplx mx; do
    case_dir="$TMP_ROOT/atomic-$target"
    if MX_LAUNCHER_INSTALL_FAIL_BEFORE=$target install_fixture "$case_dir" "$root" \
      >/dev/null 2>&1; then status=0; else status=$?; fi
    expect_code 1 "$status" "interruption before $target publication"
    install_fixture "$case_dir" "$root"
    "$case_dir/bin/multplx" paths >/dev/null \
      || fail "install did not converge after interruption before $target"
  done

  make_runtime "$source"
  case_dir="$TMP_ROOT/atomic-runtime"
  if MX_LAUNCHER_INSTALL_FAIL_BEFORE=runtime "$INSTALLER" --managed --source "$source" \
    --bin-dir "$case_dir/bin" --config-dir "$case_dir/config" \
    --data-dir "$case_dir/data" >/dev/null 2>&1; then status=0; else status=$?; fi
  expect_code 1 "$status" "interruption before managed runtime publication"
  [ ! -e "$case_dir/data/runtime" ] || fail "interrupted managed clone was published"
  "$INSTALLER" --managed --source "$source" \
    --bin-dir "$case_dir/bin" --config-dir "$case_dir/config" \
    --data-dir "$case_dir/data" >/dev/null
  "$case_dir/bin/multplx" paths >/dev/null \
    || fail "managed install did not converge after runtime interruption"
  pass "atomic publication interruptions leave every install recoverable"
}

test_verified_artifact_upgrade_and_broken_download_recovery() {
  local root="$TMP_ROOT/artifact-root" case_dir="$TMP_ROOT/artifact-case"
  local broken_case="$TMP_ROOT/artifact-broken" artifact checksum bad_checksum status before
  make_runtime "$root"
  artifact="$TMP_ROOT/multplx-release-artifact"
  cp "$RUST_BINARY" "$artifact"
  chmod +x "$artifact"
  checksum=$(shasum -a 256 "$artifact" | awk '{print $1}')
  case "$checksum" in
    0*) bad_checksum="1${checksum#?}" ;;
    *) bad_checksum="0${checksum#?}" ;;
  esac

  if "$INSTALLER" --root "$root" --binary "$artifact" --checksum "$bad_checksum" \
      --bin-dir "$broken_case/bin" --config-dir "$broken_case/config" \
      --data-dir "$broken_case/data" >/dev/null 2>&1; then status=0; else status=$?; fi
  expect_code 2 "$status" "mismatched release checksum"
  [ ! -e "$broken_case" ] || fail "bad artifact mutated install directories before verification"

  "$INSTALLER" --root "$root" --binary "$artifact" --checksum "$checksum" \
    --bin-dir "$case_dir/bin" --config-dir "$case_dir/config" \
    --data-dir "$case_dir/data" >/dev/null
  [ "$(cat "$case_dir/config/binary.sha256")" = "$checksum" ] \
    || fail "verified artifact receipt mismatch"
  before=$(shasum -a 256 "$case_dir/bin/multplx" | awk '{print $1}')
  "$INSTALLER" --upgrade --root "$root" --binary "$artifact" --checksum "$checksum" \
    --bin-dir "$case_dir/bin" --config-dir "$case_dir/config" \
    --data-dir "$case_dir/data" >/dev/null
  [ "$(shasum -a 256 "$case_dir/bin/multplx" | awk '{print $1}')" = "$before" ] \
    || fail "verified upgrade changed artifact bytes"
  "$case_dir/bin/multplx" paths >/dev/null \
    || fail "verified artifact installation is not launchable"
  pass "verified artifacts, upgrades, and broken downloads preserve install ownership"
}

test_plan13_adapters_are_exec_only() {
  local adapter lines
  [ ! -e "$ROOT/bin/mx-launcher-lib.sh" ] \
    || fail "retired launcher policy library still exists"
  for adapter in \
    bin/mx-actor-state.sh bin/mx-arm-pretool-check.sh \
    bin/mx-backlog-handoff.sh bin/mx-backlog.sh bin/mx-brief.sh \
    bin/mx-cd-pretool-check.sh bin/mx-check-register.sh bin/mx-config-push.sh \
    bin/mx-daemon-report.sh bin/mx-deep-review.sh bin/mx-deliver.sh bin/mx-doc-audience-check.sh bin/mx-ensure-agents-md.sh \
    bin/mx-harness.sh bin/mx-headroom.sh \
    bin/mx-launch-harness.sh \
    bin/mx-launcher-install.sh bin/mx-launcher.sh bin/mx-maintainer-override.sh bin/mx-override-run.sh \
    bin/mx-merge-local.sh bin/mx-pr-check.sh bin/mx-pr-merge.sh bin/mx-pr-poll.sh bin/mx-project-mode.sh bin/mx-promote.sh \
    bin/mx-report bin/mx-report-mcp bin/mx-send.sh \
    bin/mx-supervision-instructions.sh bin/mx-system-sync.sh bin/mx-system-view.sh \
    bin/mx-review-diff.sh bin/mx-test-isolation-proof.sh bin/mx-test-run.sh bin/mx-timeline.sh \
    bin/mx-update.sh bin/mx-validation-waive.sh bin/mx-viz.sh bin/mx-vplan.sh bin/mx-wake-drain.sh; do
    # Usage comments do not add executable transport logic.
    lines=$(sed '/^[[:space:]]*#/d; /^[[:space:]]*$/d' "$ROOT/$adapter" | wc -l | tr -d ' ')
    [ "$lines" -le 10 ] || fail "$adapter contains more than minimal transport logic"
    grep -Eq '^(MX_MULTICALL_EXPLICIT=1 )?exec ' "$ROOT/$adapter" \
      || fail "$adapter does not end at an exec boundary"
    if grep -Eq '(^|[[:space:]])(git|awk|sed|jq|node|python3|flock|mkdir|mv|rm)([[:space:]]|$)' "$ROOT/$adapter"; then
      fail "$adapter contains policy, parsing, or state-mutation commands"
    fi
  done
  pass "Plan 13 compatibility paths contain only executable-location transport"
}

test_managed_clone_and_linked_worktree_refusal() {
  local source="$TMP_ROOT/managed-source" case_dir="$TMP_ROOT/managed-case" linked status
  local invalid_source="$TMP_ROOT/managed-invalid-source" invalid_case="$TMP_ROOT/managed-invalid-case"
  mkdir -p "$invalid_source"
  mx_git_init_commit "$invalid_source"
  if "$INSTALLER" --managed --source "$invalid_source" \
    --bin-dir "$invalid_case/bin" --config-dir "$invalid_case/config" \
    --data-dir "$invalid_case/data" >/dev/null 2>&1; then status=0; else status=$?; fi
  expect_code 2 "$status" "invalid managed source"
  [ ! -e "$invalid_case/data/runtime" ] || fail "invalid managed runtime was published before validation"

  make_runtime "$source"
  mkdir -p "$case_dir"
  "$INSTALLER" --managed --source "$source" \
    --bin-dir "$case_dir/bin" --config-dir "$case_dir/config" --data-dir "$case_dir/data" >/dev/null
  [ -d "$case_dir/data/runtime/.git" ] || fail "managed mode did not create a plain clone"
  [ "$(git -C "$case_dir/data/runtime" config --local --get multplx.managed)" = true ] \
    || fail "managed runtime ownership marker is missing"
  [ "$(cat "$case_dir/config/root")" = "$case_dir/data/runtime" ] || fail "managed root record mismatch"
  [ "$(cat "$case_dir/config/home")" = "$case_dir/data/home" ] || fail "managed home record mismatch"
  [ "$(git -C "$case_dir/data/runtime" status --porcelain)" = '' ] || fail "managed runtime is dirty"

  printf 'dirty\n' >>"$case_dir/data/runtime/AGENTS.md"
  if "$case_dir/bin/multplx" paths >/dev/null 2>&1; then status=0; else status=$?; fi
  expect_code 2 "$status" "dirty managed runtime"

  linked="$TMP_ROOT/linked-worktree"
  git -C "$source" worktree add -q --detach "$linked"
  if "$INSTALLER" --root "$linked" \
    --bin-dir "$TMP_ROOT/linked-bin" --config-dir "$TMP_ROOT/linked-config" \
    --data-dir "$TMP_ROOT/linked-data" >/dev/null 2>&1; then status=0; else status=$?; fi
  expect_code 2 "$status" "linked worktree root"
  pass "managed mode separates clean runtime/home and linked task roots refuse"
}

# The old updater performs its refresh before it rebuilds. The first code
# aware of the new layout is the resulting launcher-install --upgrade.
test_upgrade_retargets_git_homes_and_nested_agents() {
  local folder="$TMP_ROOT/git-homes" root="$TMP_ROOT/flat-git" project="$TMP_ROOT/git-project"
  local owner="$folder/owner" data="$folder/alternate-data" child token home rev
  local isolated=(env -i PATH="$PATH" HOME="$folder/user" TMPDIR="$folder" \
                  GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null MX_MULTICALL_EXPLICIT=1)
  local args=(--root "$root" --home "$owner" --bin-dir "$folder/bin" \
              --config-dir "$folder/config" --data-dir "$owner/data")
  make_runtime "$root"
  mkdir -p "$folder/user" "$owner"/{data,state,config,projects} "$data"
  "${isolated[@]}" "$RUST_BINARY" launcher-install "${args[@]}" >/dev/null \
    || fail "could not install a flat source tree for Git leases"
  "${isolated[@]}" git init -q -b main "$project"
  "${isolated[@]}" git -C "$project" -c user.name=Test -c user.email=test@example.invalid \
    commit --allow-empty -qm initial || fail "could not create test project"
  rev=$(git -C "$project" rev-parse HEAD)
  isolated+=(MX_ROOT_OVERRIDE="$root" MX_AGENT_CHARTER="Test assignment")
  local parent=("${isolated[@]}" MX_HOME="$owner" MX_DATA_OVERRIDE="$data" "$RUST_BINARY")
  "${parent[@]}" worktree acquire "$project" --request git-own --task git-own --attempt attempt-git \
    --base "$rev" --persistent >"$folder/lease.json" || fail "could not acquire a Git home"
  child=$(jq -er '.binding.path' "$folder/lease.json") || fail "missing Git home path"
  token=$(jq -er '.binding.allocation_id' "$folder/lease.json") || fail "missing Git lease"
  "${parent[@]}" home-seed git-own "$child" --no-projects --git-allocation "$project" "$token" \
    >/dev/null || fail "could not seed a Git home"
  "${isolated[@]}" MX_HOME="$child" "$RUST_BINARY" home-seed subown "$folder/nested" --no-projects \
    >/dev/null || fail "could not seed a nested home"
  [ -f "$data/.home-allocation-git-own.json" ] && [ -f "$child/data/.home-allocation-subown.json" ] \
    || fail "data override did not exercise separate parent and child stores"
  mkdir -p "$root/cli"
  cp -R "$ROOT/cli/Runtime" "$root/cli/Runtime"
  mv "$root/.agents" "$folder/previous-skills"
  printf '# Contributor guide\n' >"$root/AGENTS.md"
  "${parent[@]}" launcher-install --upgrade "${args[@]}" >/dev/null || fail "Git home upgrade failed"
  for home in "$child" "$folder/nested"; do
    cmp -s "$home/AGENTS.md" "$root/cli/Runtime/AGENTS.md" && \
      [ -f "$home/.agents/skills/recap/SKILL.md" ] || fail "lost runtime links in $home"
  done
  pass "source upgrades follow persistent Git leases and nested agents with a custom data directory"
}

test_upgrade_retargets_existing_private_homes() {
  local case_dir="$TMP_ROOT/moved-runtime" root="$TMP_ROOT/old-runtime" owner="$TMP_ROOT/owner" home
  make_runtime "$root"
  mkdir -p "$case_dir" "$owner"/{data,state,config,projects}
  local args=(--root "$root" --home "$owner" --bin-dir "$case_dir/bin" \
              --config-dir "$case_dir/config" --data-dir "$owner/data")
  "$INSTALLER" "${args[@]}" >/dev/null || fail "could not install the flat layout"
  python3 - "$root" "$owner" "$case_dir" <<'PY' || fail "could not register private homes"
from pathlib import Path
import json
import sys

root, owner, folder = map(Path, sys.argv[1:])
def register(parent, name, state='active', valid=True):
    home = folder / name
    for sub in ('state', 'config', 'data', 'projects'):
        (home / sub).mkdir(parents=True)
    (home / '.mx-daemon-home').write_text(name + '\n')
    for entry in ('bin', 'AGENTS.md', '.agents'):
        (home / entry).symlink_to(root / entry)
    identity = home.stat()
    record = dict(version=1, binding=dict(id=name, owner_home=str(parent), path=str(home),
                  lease_id="fixture", generation=1), state=state, runtime_root=str(root),
                  directory_identity=[identity.st_dev, identity.st_ino if valid else 0])
    (parent / 'data' / f'.home-allocation-{name}.json').write_text(json.dumps(record))
    with (parent / 'data/daemons.md').open('a') as registry:
        registry.write(f'- {name} - {name} (home: {home}; scope: test; projects: none; added 2026-01-01)\n')
    return home

child = register(owner, 'child')
register(child, 'nested')
register(owner, 'retired', state='retired')
register(owner, 'replaced', valid=False)
custom = register(owner, 'custom')
(custom / 'AGENTS.md').unlink()
(custom / 'AGENTS.md').write_text('my private instructions\n')
PY
  mkdir -p "$root/cli"
  cp -R "$ROOT/cli/Runtime" "$root/cli/Runtime"
  mv "$root/.agents" "$case_dir/previous-skills"
  printf '# Developing\n' >"$root/AGENTS.md"
  "$INSTALLER" --upgrade "${args[@]}" >/dev/null || fail "first upgrade failed"
  for home in child nested; do
    [ "$(readlink "$case_dir/$home/AGENTS.md")" = "$root/cli/Runtime/AGENTS.md" ] \
      && [ "$(readlink "$case_dir/$home/.agents")" = "$root/cli/Runtime/.agents" ] \
      && [ -d "$case_dir/$home/.agents/skills" ] || fail "upgrade left $home on the old layout"
  done
  for home in retired replaced; do
    [ "$(readlink "$case_dir/$home/AGENTS.md")" = "$root/AGENTS.md" ] \
      && [ "$(readlink "$case_dir/$home/.agents")" = "$root/.agents" ] \
      || fail "upgrade changed $home without an active lease"
  done
  [ "$(cat "$case_dir/custom/AGENTS.md")" = "my private instructions" ] || fail "local contract overwritten"
  pass "one source upgrade redirects only owned private instruction and skill links"
}

test_source_contract_isolated_from_contributor_guidance() {
  local root="$TMP_ROOT/source-runtime" case_dir="$TMP_ROOT/source-case" harness record
  make_runtime "$root"
  mkdir -p "$root/cli"
  cp -R "$ROOT/cli/Runtime" "$root/cli/Runtime"
  mv "$root/.agents" "$TMP_ROOT/legacy-skills" || fail "could not isolate developer checkout"
  printf '# contributor guidance only\n' >"$root/AGENTS.md"
  install_fixture "$case_dir" "$root" || fail "source runtime did not install"
  make_fake_harnesses "$case_dir/fakebin"
  for harness in codex claude cursor pi; do
    record="$case_dir/$harness"
    PATH="$case_dir/fakebin:/usr/bin:/bin" MX_FAKE_HARNESS_RECORD="$record" \
      "$case_dir/bin/multplx" "$harness" >/dev/null || fail "source $harness launch failed"
    [ "$(cat "$record/cwd")" = "$root/cli/Runtime" ] || fail "$harness saw contributor guidance"
    [ "$(cat "$record/root")" = "$root" ] && [ "$(cat "$record/home")" = "$root" ] \
      || fail "$harness changed the source or state owner"
    cmp -s "$(cat "$record/cwd")/AGENTS.md" "$ROOT/cli/Runtime/AGENTS.md" || fail "wrong CLI instructions"
    [ -x "$(cat "$record/cwd")/bin/mx-lock.sh" ] || fail 'source hook cannot locate the CLI scripts'
    if [ "$harness" = codex ]; then
      grep -Fxq 'project_root_markers=[]' "$record"/arg.* || fail 'Codex still discovers the contributor guide'
    elif [ "$(cat "$record/argc")" -gt 0 ] && grep -Fxq 'project_root_markers=[]' "$record"/arg.*; then
      fail "Codex discovery setting reached $harness"
    fi
  done
  mv "$root/cli/Runtime/AGENTS.md" "$root/cli/Runtime/missing"
  if PATH="$case_dir/fakebin:/usr/bin:/bin" MX_FAKE_HARNESS_RECORD="$case_dir/broken" \
      "$case_dir/bin/multplx" claude >/dev/null 2>&1; then
    fail "launcher fell back to contributor guidance"
  fi
  pass "source harnesses load only runtime assets and retain the same state owner"
}

test_harness_cwd_arguments_environment_and_backend() {
  local root="$TMP_ROOT/harness-root" case_dir="$TMP_ROOT/harness-case" fakebin record caller status
  make_runtime "$root"
  install_fixture "$case_dir" "$root"
  fakebin="$case_dir/fakebin"
  make_fake_harnesses "$fakebin"
  caller="$case_dir/unrelated repo"
  mkdir -p "$caller"
  record="$case_dir/record"
  (
    cd "$caller" || exit 1
    PATH="$fakebin:/usr/bin:/bin" MX_FAKE_HARNESS_RECORD="$record" \
      GH_TOKEN='credential-sentinel' GH_CONFIG_DIR="$case_dir/gh-config" \
      SSH_AUTH_SOCK="$case_dir/ssh-agent.sock" GIT_CONFIG_COUNT=1 \
      GIT_CONFIG_KEY_0=credential.helper GIT_CONFIG_VALUE_0=sentinel-helper \
      TMUX='tmux bytes ;$' HERDR_ENV=1 CMUX_WORKSPACE_ID='cmux bytes' \
      "$case_dir/bin/multplx" --backend cmux codex \
        'space arg' '*?[glob]' $'line one\nline two'
    [ "$(pwd -P)" = "$caller" ] || exit 9
  ) || fail "direct harness launch changed caller cwd or failed"
  [ "$(cat "$record/cwd")" = "$root" ] || fail "harness did not start at code root"
  [ "$(cat "$record/root")" = "$root" ] || fail "harness root environment mismatch"
  [ "$(cat "$record/home")" = "$root" ] || fail "harness home environment mismatch"
  [ "$(cat "$record/caller")" = "$caller" ] || fail "launcher did not preserve caller context"
  [ "$(cat "$root/config/primary-harness")" = codex ] || fail "launcher did not remember the selected harness"
  [ "$(cat "$record/backend")" = cmux ] || fail "explicit backend did not win"
  [ "$(cat "$record/tmux")" = 'tmux bytes ;$' ] || fail "TMUX bytes changed"
  [ "$(cat "$record/herdr")" = 1 ] || fail "HERDR_ENV changed"
  [ "$(cat "$record/cmux")" = 'cmux bytes' ] || fail "cmux identifier changed"
  [ "$(cat "$record/gh-token")" = 'credential-sentinel' ] || fail "primary harness launch removed GH_TOKEN"
  [ "$(cat "$record/gh-config-dir")" = "$case_dir/gh-config" ] || fail "primary harness launch changed GH_CONFIG_DIR"
  [ "$(cat "$record/ssh-auth-sock")" = "$case_dir/ssh-agent.sock" ] || fail "primary harness launch removed SSH_AUTH_SOCK"
  [ "$(cat "$record/git-config-count")" = 1 ] || fail "primary harness launch changed Git credential configuration"
  [ "$(cat "$record/git-config-key-0")" = credential.helper ] \
    || fail "primary harness launch changed the Git credential helper key"
  [ "$(cat "$record/git-config-value-0")" = sentinel-helper ] \
    || fail "primary harness launch changed the Git credential helper value"
  [ "$(cat "$record/argc")" = 15 ] || fail "shared hook bundle or user argument count changed"
  local hook_index=0 hook_event
  for hook_event in SessionStart SubagentStart SubagentStop PreToolUse Stop SessionEnd; do
    [ "$(cat "$record/arg.$hook_index")" = -c ] || fail "shared hook configuration flag missing"
    hook_index=$((hook_index + 1))
    assert_grep "hooks.$hook_event=" "$record/arg.$hook_index" "shared hook event missing"
    assert_grep 'MX_CODEX_HOOK_BUNDLE=' "$record/arg.$hook_index" "shared hook fingerprint missing"
    hook_index=$((hook_index + 1))
  done
  [ "$(cat "$record/arg.12")" = 'space arg' ] || fail "space argument changed"
  [ "$(cat "$record/arg.13")" = '*?[glob]' ] || fail "glob argument changed"
  [ "$(cat "$record/arg.14")" = $'line one\nline two' ] || fail "newline argument changed"

  rm -rf "$record"
  (cd "$caller" && PATH="$fakebin:/usr/bin:/bin" MX_FAKE_HARNESS_RECORD="$record" \
    "$case_dir/bin/multplx" chat >/dev/null) \
    || fail "remembered chat launch failed"
  [ "$(cat "$record/caller")" = "$caller" ] || fail "remembered chat lost caller context"
  [ "$(cat "$record/argc")" = 12 ] || fail "remembered chat lost the shared hook bundle or added user arguments"

  rm -rf "$record"
  PATH="$fakebin:/usr/bin:/bin" MX_FAKE_HARNESS_RECORD="$record" \
    "$case_dir/bin/multplx" cursor 'cursor arg' >/dev/null
  [ "$(cat "$record/argc")" = 3 ] || fail "Cursor launch did not prepend exactly --sandbox enabled"
  [ "$(cat "$record/arg.0")" = --sandbox ] && [ "$(cat "$record/arg.1")" = enabled ] \
    || fail "Cursor launch did not keep sandboxing enabled"
  [ "$(cat "$record/arg.2")" = 'cursor arg' ] || fail "Cursor argument changed"
  if PATH="$fakebin:/usr/bin:/bin" MX_FAKE_HARNESS_RECORD="$record" \
      "$case_dir/bin/multplx" cursor --yolo >/dev/null 2>&1; then
    fail "Cursor launcher accepted blanket yolo authority"
  fi

  rm -rf "$record"
  env -u TMUX -u TMUX_PANE -u MX_SUPERVISOR_TARGET -u MX_SUPERVISOR_BACKEND -u HERDR_MANAGED PATH="$fakebin:/usr/bin:/bin" \
    MX_FAKE_HARNESS_RECORD="$record" HERDR_ENV=1 HERDR_SESSION=mx-lab-fixture \
    HERDR_PANE_ID=w7:p3 "$case_dir/bin/multplx" pi >/dev/null
  python3 - "$root/state/workspace-connection.json" <<'PYCONNECTION'
import json, sys
with open(sys.argv[1]) as stream:
    connection = json.load(stream)
assert connection['backend'] is None, connection
assert connection['target'] is None, connection
PYCONNECTION

  rm -rf "$record"
  PATH="$fakebin:/usr/bin:/bin" MX_FAKE_HARNESS_RECORD="$record" MX_BACKEND=tmux \
    "$case_dir/bin/multplx" --backend auto pi >/dev/null
  [ "$(cat "$record/backend")" = unset ] || fail "--backend auto did not restore detection"

  rm -rf "$record"
  if PATH=/usr/bin:/bin MX_FAKE_HARNESS_RECORD="$record" \
    "$case_dir/bin/multplx" claude >/dev/null 2>&1; then status=0; else status=$?; fi
  [ "$status" -eq 127 ] || fail "missing harness returned $status, expected 127"
  pass "harness launch preserves cwd, argv, environment, and backend independence"
}

test_workspace_default_and_explicit_shell_grammar() {
  local root="$TMP_ROOT/workspace-root" case_dir="$TMP_ROOT/workspace-case" caller output
  make_runtime "$root"
  install_fixture "$case_dir" "$root"
  caller="$case_dir/unrelated"
  mkdir -p "$caller"
  output=$(cd "$caller" && COLUMNS=240 LINES=20 "$case_dir/bin/multplx") \
    || fail "bare workspace launch failed"
  assert_contains "$output" 'Multplx workspace' "bare launch did not open workspace"
  assert_contains "$output" "Context: $caller" "workspace omitted caller context"
  assert_contains "$output" 'No known projects' "empty workspace state missing"
  output=$("$case_dir/bin/multplx" --help)
  assert_contains "$output" 'multplx PATH|ALIAS' "workspace selector grammar missing"
  assert_contains "$output" 'multplx chat' "chat grammar missing"
  pass "bare launch is a caller-aware workspace and shell mode remains explicit"
}

test_live_lock_refusal_and_stale_permission() {
  local root="$TMP_ROOT/lock-root" case_dir="$TMP_ROOT/lock-case" fakebin record holder status
  make_runtime "$root"
  install_fixture "$case_dir" "$root"
  fakebin="$case_dir/fakebin"
  make_fake_harnesses "$fakebin"
  record="$case_dir/record"

  mkdir -p "$case_dir/lock-owner"
  cat >"$case_dir/lock-owner/codex" <<'OWNER'
#!/usr/bin/env bash
sleep 30 &
owned_child=$!
trap 'kill "$owned_child" 2>/dev/null || true; wait "$owned_child" 2>/dev/null || true; exit 0' TERM
wait "$owned_child"
OWNER
  chmod +x "$case_dir/lock-owner/codex"
  "$case_dir/lock-owner/codex" &
  holder=$!
  printf '%s\n' "$holder" >"$root/state/.lock"
  if PATH="$fakebin:/usr/bin:/bin" MX_FAKE_HARNESS_RECORD="$record" \
    "$case_dir/bin/multplx" codex >/dev/null 2>&1; then status=0; else status=$?; fi
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  expect_code 3 "$status" "known live competing broker"
  [ ! -e "$record/cwd" ] || fail "live-lock refusal executed harness"

  printf '99999999\n' >"$root/state/.lock"
  PATH="$fakebin:/usr/bin:/bin" MX_FAKE_HARNESS_RECORD="$record" \
    "$case_dir/bin/multplx" codex >/dev/null
  [ -f "$record/cwd" ] || fail "stale lock did not permit session-start authority to decide"
  pass "known live locks refuse while stale locks defer to session start"
}

test_operator_delegation_and_nested_refusal() {
  local root="$TMP_ROOT/delegate-root" case_dir="$TMP_ROOT/delegate-case" output status
  make_runtime "$root"
  install_fixture "$case_dir" "$root"
  cat >"$root/bin/mx-update.sh" <<'SH'
#!/usr/bin/env bash
printf 'update:%s:%s\n' "$MX_ROOT_OVERRIDE" "$MX_HOME"
SH
  chmod +x "$root/bin/mx-update.sh"
  {
    printf '## In flight\n\n## Queued\n\n'
    printf '%s\n' '- [ ] ghost-decision - Choose (repo: broker) (kind: maintainer) (hold: choose) (hold-kind: maintainer)'
    printf '%s\n\n' '  Origin: ghost' '  Decision key: choice' '  State: awaiting maintainer decision.'
    printf '## Done\n'
  } >"$root/data/backlog.md"
  if output=$("$case_dir/bin/multplx" doctor --json --check open-holds); then
    status=0
  else
    status=$?
  fi
  expect_code 2 "$status" "native doctor finding from registered home"
  printf '%s\n' "$output" | jq -e '
    .schema == "mx-doctor.v1" and
    .summary == {ok: 0, warn: 0, fail: 1} and
    (.findings | length) == 1 and
    .findings[0].name == "open-holds" and
    (.findings[0].message | contains("ghost"))
  ' >/dev/null || fail "doctor did not preserve native argv or registered home"
  output=$("$case_dir/bin/multplx" update)
  assert_not_contains "$output" "update:$root:$root" \
    "update unexpectedly delegated back into the retired shell body"
  if MULTPLX_ACTIVE=1 "$case_dir/bin/multplx" shell >/dev/null 2>&1; then status=0; else status=$?; fi
  expect_code 2 "$status" "nested activation"
  pass "operator commands delegate and nested activation refuses cleanly"
}

test_registration_conflict_mode_and_uninstall_preflight() {
  local root_a="$TMP_ROOT/rebind-root-a" root_b="$TMP_ROOT/rebind-root-b"
  local case_dir="$TMP_ROOT/rebind-case" concurrent="$TMP_ROOT/concurrent-case"
  local original status pid_a pid_b status_a status_b configured
  make_runtime "$root_a"
  make_runtime "$root_b"
  mkdir -p "$case_dir/bin"
  chmod 700 "$case_dir/bin"
  install_fixture "$case_dir" "$root_a"
  [ "$(mx_test_stat_mode "$case_dir/bin")" = 700 ] \
    || fail "installer weakened an existing private bin directory"
  if install_fixture "$case_dir" "$root_b" >/dev/null 2>&1; then status=0; else status=$?; fi
  expect_code 2 "$status" "conflicting root registration"
  [ "$(cat "$case_dir/config/root")" = "$root_a" ] \
    || fail "conflicting reinstall rebound the configured root"

  install_fixture "$concurrent" "$root_a" >/dev/null 2>&1 &
  pid_a=$!
  install_fixture "$concurrent" "$root_b" >/dev/null 2>&1 &
  pid_b=$!
  if wait "$pid_a"; then status_a=0; else status_a=$?; fi
  if wait "$pid_b"; then status_b=0; else status_b=$?; fi
  case "$status_a:$status_b" in
    0:2|2:0) ;;
    *) fail "concurrent installers did not produce one complete winner and one refusal" ;;
  esac
  configured=$(cat "$concurrent/config/root")
  case "$configured:$status_a:$status_b" in
    "$root_a:0:2"|"$root_b:2:0") ;;
    *) fail "concurrent installer records do not match the successful owner" ;;
  esac

  original=$(shasum -a 256 "$case_dir/bin/multplx" | awk '{print $1}')
  mv "$case_dir/config/root" "$case_dir/config/root.real"
  ln -s root.real "$case_dir/config/root"
  if "$INSTALLER" --uninstall --bin-dir "$case_dir/bin" \
      --config-dir "$case_dir/config" --data-dir "$case_dir/data" >/dev/null 2>&1; then
    status=0
  else
    status=$?
  fi
  expect_code 2 "$status" "linked uninstall record"
  [ "$(shasum -a 256 "$case_dir/bin/multplx" | awk '{print $1}')" = "$original" ] \
    || fail "uninstall refusal removed or changed the installed binary"
  [ -L "$case_dir/config/root" ] && [ -f "$case_dir/config/home" ] \
    || fail "uninstall refusal partially removed configuration records"
  pass "installer preserves private modes and refuses rebind or partial uninstall"
}

test_distinct_upgrade_fault_crash_recovery_and_uninstall_rollback() {
  local root="$TMP_ROOT/generation-root" case_dir="$TMP_ROOT/generation-case"
  local runtime_binary="$TMP_ROOT/generation-runtime-binary"
  local artifact="$TMP_ROOT/generation-artifact" artifact_three="$TMP_ROOT/generation-artifact-three"
  local upgrade_a_log="$TMP_ROOT/generation-upgrade-a.log" upgrade_b_log="$TMP_ROOT/generation-upgrade-b.log"
  local checksum checksum_three final_hash old_hash pid_a pid_b status status_a status_b
  printf '#!/bin/sh\nprintf "initial generation\\n"\n' >"$runtime_binary"
  chmod +x "$runtime_binary"
  make_runtime "$root" "$runtime_binary"
  install_fixture "$case_dir" "$root"
  old_hash=$(shasum -a 256 "$case_dir/bin/multplx" | awk '{print $1}')
  # This case checks generation publication and rollback, not runtime execution.
  # Keep the verified executable payloads small so coverage instrumentation does
  # not spend the install-lock budget copying a debug binary.
  printf '#!/bin/sh\nprintf "generation two\\n"\n' >"$artifact"
  chmod +x "$artifact"
  checksum=$(shasum -a 256 "$artifact" | awk '{print $1}')
  [ "$checksum" != "$old_hash" ] || fail "distinct artifact fixture is not distinct"
  chmod 700 "$case_dir/bin/multplx"
  chmod 640 "$case_dir/config/root"

  if MX_LAUNCHER_INSTALL_FAIL_AFTER=root "$INSTALLER" --upgrade --root "$root" \
      --binary "$artifact" --checksum "$checksum" --bin-dir "$case_dir/bin" \
      --config-dir "$case_dir/config" --data-dir "$case_dir/data" >/dev/null 2>&1; then
    status=0
  else
    status=$?
  fi
  expect_code 1 "$status" "failure after partial generation publication"
  [ "$(shasum -a 256 "$case_dir/bin/multplx" | awk '{print $1}')" = "$old_hash" ] \
    || fail "synchronous publication fault did not restore the old binary"
  [ "$(shasum -a 256 "$case_dir/bin/mx" | awk '{print $1}')" = "$old_hash" ] || fail "rollback did not restore mx alias"
  [ "$(cat "$case_dir/config/binary.sha256")" = "$old_hash" ] \
    || fail "synchronous publication fault did not restore the old digest"
  [ "$(mx_test_stat_mode "$case_dir/bin/multplx")" = 700 ] \
    && [ "$(mx_test_stat_mode "$case_dir/config/root")" = 640 ] \
    || fail "synchronous publication fault did not restore the old generation modes"
  [ ! -e "$case_dir/config/.launcher-install.transaction" ] \
    || fail "synchronous rollback left a transaction journal"

  if MX_LAUNCHER_INSTALL_CRASH_AFTER=multplx "$INSTALLER" --upgrade --root "$root" \
      --binary "$artifact" --checksum "$checksum" --bin-dir "$case_dir/bin" \
      --config-dir "$case_dir/config" --data-dir "$case_dir/data" >/dev/null 2>&1; then
    status=0
  else
    status=$?
  fi
  expect_code 97 "$status" "crash after binary publication"
  [ -d "$case_dir/config/.launcher-install.transaction" ] \
    || fail "crash did not preserve the recovery journal"
  if MX_LAUNCHER_INSTALL_FAIL_BEFORE=root "$INSTALLER" --upgrade --root "$root" \
      --binary "$artifact" --checksum "$checksum" --bin-dir "$case_dir/bin" \
      --config-dir "$case_dir/config" --data-dir "$case_dir/data" >/dev/null 2>&1; then
    status=0
  else
    status=$?
  fi
  expect_code 1 "$status" "recovery followed by pre-publication fault"
  [ "$(shasum -a 256 "$case_dir/bin/multplx" | awk '{print $1}')" = "$old_hash" ] \
    || fail "crash recovery did not restore the old binary generation"
  [ "$(shasum -a 256 "$case_dir/bin/mx" | awk '{print $1}')" = "$old_hash" ] || fail "crash recovery did not restore mx alias"
  [ "$(cat "$case_dir/config/binary.sha256")" = "$old_hash" ] \
    || fail "crash recovery did not restore the old digest generation"

  "$INSTALLER" --upgrade --root "$root" --binary "$artifact" --checksum "$checksum" \
    --bin-dir "$case_dir/bin" --config-dir "$case_dir/config" \
    --data-dir "$case_dir/data" >/dev/null
  [ "$(shasum -a 256 "$case_dir/bin/multplx" | awk '{print $1}')" = "$checksum" ] \
    || fail "distinct verified upgrade did not publish its exact bytes"
  [ "$(cat "$case_dir/config/binary.sha256")" = "$checksum" ] \
    || fail "distinct verified upgrade did not publish its exact digest"

  printf '#!/bin/sh\nprintf "generation three\\n"\n' >"$artifact_three"
  chmod +x "$artifact_three"
  checksum_three=$(shasum -a 256 "$artifact_three" | awk '{print $1}')
  "$INSTALLER" --upgrade --root "$root" --binary "$artifact" --checksum "$checksum" \
    --bin-dir "$case_dir/bin" --config-dir "$case_dir/config" \
    --data-dir "$case_dir/data" >"$upgrade_a_log" 2>&1 &
  pid_a=$!
  "$INSTALLER" --upgrade --root "$root" --binary "$artifact_three" \
    --checksum "$checksum_three" --bin-dir "$case_dir/bin" \
    --config-dir "$case_dir/config" --data-dir "$case_dir/data" >"$upgrade_b_log" 2>&1 &
  pid_b=$!
  if wait "$pid_a"; then status_a=0; else status_a=$?; fi
  if wait "$pid_b"; then status_b=0; else status_b=$?; fi
  [ "$status_a:$status_b" = 0:0 ] \
    || fail "serialized distinct-artifact upgrades did not both complete (statuses $status_a:$status_b; A: $(cat "$upgrade_a_log"); B: $(cat "$upgrade_b_log"))"
  final_hash=$(shasum -a 256 "$case_dir/bin/multplx" | awk '{print $1}')
  [ "$(cat "$case_dir/config/binary.sha256")" = "$final_hash" ] \
    || fail "concurrent distinct-artifact upgrades published a torn generation"
  case "$final_hash" in
    "$checksum"|"$checksum_three") ;;
    *) fail "concurrent distinct-artifact upgrades published unknown bytes" ;;
  esac

  if MX_LAUNCHER_INSTALL_FAIL_AFTER=root "$INSTALLER" --uninstall \
      --bin-dir "$case_dir/bin" --config-dir "$case_dir/config" \
      --data-dir "$case_dir/data" >/dev/null 2>&1; then
    status=0
  else
    status=$?
  fi
  expect_code 1 "$status" "uninstall publication fault"
  [ "$(shasum -a 256 "$case_dir/bin/multplx" | awk '{print $1}')" = "$final_hash" ] \
    || fail "failed uninstall did not restore the installed binary"
  [ "$(shasum -a 256 "$case_dir/bin/mx" | awk '{print $1}')" = "$final_hash" ] || fail "uninstall rollback did not restore mx alias"
  [ "$(cat "$case_dir/config/binary.sha256")" = "$final_hash" ] \
    || fail "failed uninstall did not restore the installed digest"
  pass "distinct upgrade and uninstall generations roll back and recover after crashes"
}

test_existing_install_paths_and_literal_safety
test_collisions_uninstall_and_private_preservation
test_atomic_interruption_recovery
test_verified_artifact_upgrade_and_broken_download_recovery
test_plan13_adapters_are_exec_only
test_managed_clone_and_linked_worktree_refusal
test_upgrade_retargets_existing_private_homes
test_upgrade_retargets_git_homes_and_nested_agents
test_source_contract_isolated_from_contributor_guidance
test_harness_cwd_arguments_environment_and_backend
test_workspace_default_and_explicit_shell_grammar
test_live_lock_refusal_and_stale_permission
test_operator_delegation_and_nested_refusal
test_registration_conflict_mode_and_uninstall_preflight
test_distinct_upgrade_fault_crash_recovery_and_uninstall_rollback

test_legacy_shim_migration() {
  local case_dir="$TMP_ROOT/legacy" root="$TMP_ROOT/legacy-runtime" output
  make_runtime "$root"
  mkdir -p "$case_dir/bin" "$case_dir/config" "$root/config" "$root/data" "$root/state" "$root/projects"
  printf '%s\n' "$root" > "$case_dir/config/root"
  printf '%s\n' "$root" > "$case_dir/config/home"
  cat > "$case_dir/template" <<'LEGACY'
#!/usr/bin/env bash
set -u
CONFIG_DIR=__CONFIG__
fail() { printf 'multplx: %s\n' "$*" >&2; exit 2; }
read_path() {
  local LC_ALL=C file=$1 value bytes
  [ ! -L "$file" ] && [ -f "$file" ] || fail "invalid path file: $file"
  bytes=$(LC_ALL=C wc -c <"$file" 2>/dev/null) || fail "cannot read path file: $file"
  bytes=${bytes//[[:space:]]/}
  LC_ALL=C IFS= read -r value <"$file" || fail "invalid path file: $file"
  [ "$bytes" -eq "$(( ${#value} + 1 ))" ] || fail "invalid path file: $file"
  case "$value" in /*) ;; *) fail "path is not absolute in $file" ;; esac
  printf '%s\n' "$value"
}
root=$(read_path "$CONFIG_DIR/root") || exit 2
[ -x "$root/bin/mx-launcher.sh" ] || fail "configured launcher is missing: $root/bin/mx-launcher.sh"
export MX_LAUNCH_CONFIG_DIR="$CONFIG_DIR"
export MX_LAUNCH_BIN_PATH="$0"
exec "$root/bin/mx-launcher.sh" "$@"
LEGACY
  sed "s|__CONFIG__|'$case_dir/config'|" "$case_dir/template" > "$case_dir/bin/multplx"
  chmod +x "$case_dir/bin/multplx"
  cp "$case_dir/bin/multplx" "$case_dir/original"
  # A recursive shim accumulates arguments; the bounded runner also caps this fixture.
  output=$("$case_dir/bin/multplx" paths) || fail "legacy shim did not reach Rust launcher"
  assert_contains "$output" "root=$root" "legacy root changed"
  if MX_LAUNCHER_INSTALL_FAIL_AFTER=multplx "$INSTALLER" --upgrade --root "$root" --home "$root" --bin-dir "$case_dir/bin" --config-dir "$case_dir/config" --data-dir "$case_dir/data" >/dev/null 2>&1; then
    fail "legacy rollback fault unexpectedly succeeded"
  fi
  cmp "$case_dir/original" "$case_dir/bin/multplx" || fail "legacy rollback changed shim"
  [ ! -e "$case_dir/config/binary.sha256" ] || fail "legacy rollback invented receipt"
  printf '# foreign change\n' >> "$case_dir/bin/multplx"
  if "$INSTALLER" --upgrade --root "$root" --home "$root" --bin-dir "$case_dir/bin" --config-dir "$case_dir/config" --data-dir "$case_dir/data" >/dev/null 2>&1; then
    fail "legacy migration accepted modified foreign shim"
  fi
  cp "$case_dir/original" "$case_dir/bin/multplx"
  "$INSTALLER" --upgrade --root "$root" --home "$root" --bin-dir "$case_dir/bin" --config-dir "$case_dir/config" --data-dir "$case_dir/data" >/dev/null || fail "recognized legacy upgrade refused"
  cmp "$root/target/release/mx" "$case_dir/bin/multplx" || fail "legacy upgrade did not install exact binary"
  [ "$(cat "$case_dir/config/root")" = "$root" ] || fail "legacy root changed"
  [ "$(cat "$case_dir/config/home")" = "$root" ] || fail "legacy home changed"
  pass "legacy shim reaches runtime, migrates without receipt, and preserves foreign-file refusal and rollback"
}

test_legacy_shim_migration

test_explicit_root_does_not_require_repository_cwd() {
  local case_dir="$TMP_ROOT/native-outside" root="$TMP_ROOT/native-runtime"
  make_runtime "$root"
  mkdir -p "$case_dir/cwd"
  (
    cd "$case_dir/cwd" || exit 1
    env -u MX_RUST_SOURCE_ROOT -u MX_LAUNCHER_DEFAULT_ROOT GIT_CEILING_DIRECTORIES="$case_dir" \
      "$RUST_BINARY" launcher-install --root "$root" --home "$root" \
      --bin-dir "$case_dir/bin" --config-dir "$case_dir/config" --data-dir "$case_dir/data"
  ) > "$case_dir/out" 2> "$case_dir/err" || fail "explicit root still requires repository cwd: $(cat "$case_dir/err")"
  assert_grep "$root" "$case_dir/config/root" 'explicit root changed'
  pass 'native installer honors explicit root and home from a non-repository directory'
}
test_explicit_root_does_not_require_repository_cwd

python3 -B "$ROOT/tests/helpers/test_pty_exchange.py" || fail 'launcher PTY exchange contract failed'

# Configured global command and actual TUI key path share one home and exact service URL.
test_viz_global_home_and_tui_url() {
  local root="$TMP_ROOT/viz-runtime" case_dir="$TMP_ROOT/viz-global" home="$TMP_ROOT/viz-home"
  make_runtime "$root"
  mkdir -p "$home/config" "$home/data" "$home/state" "$home/projects" "$root/share/viz"
  cp -R "$ROOT/share/viz/." "$root/share/viz/"
  mkdir -p "$case_dir/bin"
  printf 'foreign mx\n' > "$case_dir/bin/mx"
  if "$INSTALLER" --root "$root" --home "$home" --bin-dir "$case_dir/bin" --config-dir "$case_dir/config" --data-dir "$case_dir/data" >/dev/null 2>&1; then fail 'installer replaced foreign mx'; fi
  [ "$(cat "$case_dir/bin/mx")" = 'foreign mx' ] || fail 'foreign mx bytes changed'
  rm "$case_dir/bin/mx"
  "$INSTALLER" --root "$root" --home "$home" --bin-dir "$case_dir/bin" \
    --config-dir "$case_dir/config" --data-dir "$case_dir/data" >/dev/null || fail 'Viz fixture install failed'
  [ -x "$case_dir/bin/mx" ] || fail 'installer omitted advertised mx entrypoint'
  python3 -B - "$ROOT/tests/helpers" "$case_dir" "$root" "$home" <<'PY'
import fcntl, json, os, pathlib, pty, socket, struct, subprocess, sys, termios
sys.path.insert(0, sys.argv[1])
from pty_exchange import exchange
case, root, home = map(pathlib.Path,sys.argv[2:])
caller=case/'unrelated';caller.mkdir()
other=case/'other-home'
for part in ['state','data','config','projects']: (other/part).mkdir(parents=True,exist_ok=True)
reader=case/'snapshot.sh';reader.write_text('#!/bin/sh\nprintf \'{"schema":"mx-system-snapshot.v1","mx_home":"%s"}\\n\' "$MX_HOME"\n');reader.chmod(0o700)
env={k:v for k,v in os.environ.items() if not k.startswith('MX_')}
opener=case/'open.sh'; opened=case/'opened-url'
opener.write_text('#!/bin/sh\nprintf \'%s\\n\' "$1" > "'+str(opened)+'"\n');opener.chmod(0o700)
env.update(MX_VIZ_SNAPSHOT_BIN=str(reader),MX_VIZ_OPEN_BIN=str(opener),TERM='xterm-256color')
def available_probe_start():
    # Reserve the complete documented twenty-port probe band while selecting
    # fixture input; an arbitrary OS ephemeral port can exceed its start limit.
    for start in range(40000,65517,20):
        sockets=[]
        try:
            for offset in range(20):
                sock=socket.socket();sockets.append(sock)
                sock.bind(('127.0.0.1',start+offset))
            return start
        except OSError:
            continue
        finally:
            for sock in sockets: sock.close()
    raise AssertionError('no valid contiguous Viz fixture probe band available')
port=available_probe_start()
env['MX_VIZ_PORT']=str(port)
mx=case/'bin/mx'; multplx=case/'bin/multplx'
def run(binary,args,extra={}):
    return subprocess.check_output([str(binary),*args],cwd=caller,env=dict(env,**extra),text=True).strip()
def api(url):
    import urllib.request
    return json.load(urllib.request.urlopen(url+'api/state'))
try:
    for binary in [mx,multplx]:
        help_text=run(binary,['viz','--help'])
        assert '--no-open' in help_text and 'configured orchestrator home' in help_text and 'workspace v open' in help_text, help_text
        for contract in ['MX_VIZ_PORT (default 4890) plus 19 upward ports','MX_VIZ_IDLE_SECS (default 1800)','state/.viz/server.run']:
            assert contract in help_text, help_text
    raw_help=run(mx,['services','mx-viz.sh','--help'],{'MX_MULTICALL_EXPLICIT':'1'})
    assert 'never opens a browser' in raw_help and '--no-open' not in raw_help, raw_help
    wrong=run(mx,['viz','--no-open'],{'MX_HOME':str(other),'MX_ROOT_OVERRIDE':str(root)})
    correct=run(mx,['viz','--no-open'])
    assert not opened.exists(), 'no-open launched a browser'
    assert wrong != correct,(wrong,correct)
    assert api(wrong)['snapshot']['mx_home']==str(other),api(wrong)
    assert api(correct)['snapshot']['mx_home']==str(home),api(correct)
    assert run(multplx,['viz'])==correct
    assert opened.read_text().strip()==correct
    opened.unlink()
    assert str(home) in run(multplx,['paths'])
    pid,fd=pty.fork()
    if pid==0:
        fcntl.ioctl(0,termios.TIOCSWINSZ,struct.pack("HHHH",40,140,0,0))
        os.chdir(caller);os.execve(str(multplx),[str(multplx)],env)
    capture = exchange(pid, fd, (b'v Viz', b'v viz'), b'v', expected_exit=0, timeout=12)
    assert correct.encode() in capture,repr(capture[-2000:])
    assert wrong.encode() not in capture,repr(capture[-2000:])
    assert opened.read_text().strip()==correct, 'TUI did not open exact returned URL'
    # Partial registrations are actionable errors, never a guessed cwd/default-port route.
    (case/'config/home').rename(case/'config/home.saved')
    failed=subprocess.run([str(mx),'viz'],cwd=caller,env=env,capture_output=True,text=True)
    assert failed.returncode != 0 and 'home' in failed.stderr,failed
    assert run(mx,['viz','--no-open'],{'MX_HOME':str(other),'MX_ROOT_OVERRIDE':str(root)})==wrong, 'explicit alternate home was blocked by incomplete global registration'
    (case/'config/home.saved').rename(case/'config/home')
finally:
    for selected in [home,other]:
        subprocess.run([str(mx),'viz','stop'],cwd=caller,env=dict(env,MX_HOME=str(selected),MX_ROOT_OVERRIDE=str(root)),capture_output=True)
PY
  [ "$?" -eq 0 ] || fail 'configured Viz command/TUI exact-home URL check failed'
  cp "$case_dir/bin/mx" "$case_dir/mx.saved"
  printf 'foreign replacement mx\n' > "$case_dir/bin/mx"
  if "$INSTALLER" --upgrade --root "$root" --home "$home" --bin-dir "$case_dir/bin" --config-dir "$case_dir/config" --data-dir "$case_dir/data" >/dev/null 2>&1; then fail 'upgrade replaced foreign mx'; fi
  if "$INSTALLER" --uninstall --bin-dir "$case_dir/bin" --config-dir "$case_dir/config" --data-dir "$case_dir/data" >/dev/null 2>&1; then fail 'uninstall removed foreign mx'; fi
  [ "$(cat "$case_dir/bin/mx")" = 'foreign replacement mx' ] && [ -x "$case_dir/bin/multplx" ] || fail 'foreign mx refusal changed installation'
  cp "$case_dir/mx.saved" "$case_dir/bin/mx"
  pass 'mx viz, multplx viz and actual TUI v resolve configured home from unrelated cwd and avoid occupied wrong-home URL'
}
test_viz_global_home_and_tui_url

test_upgrade_stale_state_preview_decline_explicit_consent_and_failure() {
  local case_dir="$TMP_ROOT/stale-cleanup" root="$TMP_ROOT/stale-cleanup-runtime" status
  make_runtime "$root"
  install_fixture "$case_dir" "$root"
  printf 'retained poll identity\n' > "$root/state/retired.pr-poll"
  printf 'retained registration\n' > "$root/state/retired.pr-poll-registration"
  printf '#!/bin/sh\nprintf forbidden > "%s"\n' "$case_dir/executed" > "$root/state/retired.check.sh"
  printf 'already scanned\n' > "$root/state/.pr-check-migration-scan-v1"
  if "$INSTALLER" --upgrade --root "$root" --bin-dir "$case_dir/bin" \
      --config-dir "$case_dir/config" --data-dir "$case_dir/data" \
      > "$case_dir/no-consent.log" 2>&1; then status=0; else status=$?; fi
  expect_code 2 "$status" 'noninteractive stale cleanup requires explicit consent'
  assert_contains "$(cat "$case_dir/no-consent.log")" '3 stale PR artifacts' 'upgrade previews concrete cleanup'
  [ -f "$root/state/retired.check.sh" ] && [ ! -e "$root/state/.upgrade-cleanup" ] \
    || fail 'missing consent mutated private stale artifacts'
  python3 -B - "$ROOT/tests/helpers" "$INSTALLER" "$root" "$case_dir" <<'PY'
import os, pty, sys
sys.path.insert(0, sys.argv[1])
from pty_exchange import exchange
installer, root, case = sys.argv[2:]
pid, fd = pty.fork()
if pid == 0:
    os.execv(installer, [installer, '--upgrade', '--root', root, '--bin-dir', case+'/bin', '--config-dir', case+'/config', '--data-dir', case+'/data'])
capture = exchange(pid, fd, (b'[y/N]',), b'n\n', expected_exit=2, timeout=20)
assert capture.count(b'[y/N]') == 1, capture
assert b'cancelled' in capture, capture
PY
  [ "$?" -eq 0 ] || fail 'interactive cleanup decline failed'
  [ -f "$root/state/retired.check.sh" ] && [ ! -e "$root/state/.upgrade-cleanup" ] \
    || fail 'declining cleanup mutated stale state'
  if MX_LAUNCHER_INSTALL_FAIL_AFTER=multplx "$INSTALLER" --upgrade --cleanup-stale-state --root "$root" \
      --bin-dir "$case_dir/bin" --config-dir "$case_dir/config" --data-dir "$case_dir/data" \
      > "$case_dir/failure.log" 2>&1; then status=0; else status=$?; fi
  expect_code 1 "$status" 'runtime upgrade failure leaves cleanup unapplied'
  [ -f "$root/state/retired.check.sh" ] && [ ! -e "$root/state/.upgrade-cleanup" ] \
    || fail 'failed runtime generation consumed cleanup state'
  "$INSTALLER" --upgrade --cleanup-stale-state --root "$root" --bin-dir "$case_dir/bin" \
    --config-dir "$case_dir/config" --data-dir "$case_dir/data" > "$case_dir/cleanup.log" 2>&1 \
    || fail "explicit stale cleanup failed: $(cat "$case_dir/cleanup.log")"
  [ ! -e "$root/state/retired.check.sh" ] && [ ! -e "$root/state/retired.pr-poll" ] \
    && [ ! -e "$root/state/retired.pr-poll-registration" ] || fail 'dangling poll namespace not quarantined'
  [ ! -e "$case_dir/executed" ] || fail 'upgrade executed a historical check script'
  [ "$(find "$root/state/.pr-check-quarantine" -type f | wc -l | tr -d ' ')" -eq 3 ] \
    || fail 'quarantine did not retain every original artifact'
  [ "$(find "$root/state/.upgrade-cleanup" -name backup.json | wc -l | tr -d ' ')" -eq 1 ] \
    || fail 'cleanup backup absent or duplicated'
  "$INSTALLER" --upgrade --root "$root" --bin-dir "$case_dir/bin" --config-dir "$case_dir/config" \
    --data-dir "$case_dir/data" > "$case_dir/repeated.log" 2>&1 || fail 'clean repeat upgrade requires no confirmation'
  [ "$(find "$root/state/.upgrade-cleanup" -name backup.json | wc -l | tr -d ' ')" -eq 1 ] \
    || fail 'repeat upgrade duplicated maintenance'
  pass 'upgrade preview, default-no decline, explicit consent, failure preservation and idempotent nonexecuting quarantine'
}
test_upgrade_stale_state_preview_decline_explicit_consent_and_failure
