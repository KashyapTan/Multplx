#!/usr/bin/env bash
# Package-only install, upgrade, recovery, persistent-home and uninstall checks.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
upgrade_real_tmux=$(command -v tmux) || fail 'tmux is required for isolated upgrade stop acceptance'
mx_test_tmproot_into TMP_ROOT mx-release-package
TMP_ROOT=$(cd "$TMP_ROOT" && pwd -P)

run_tty_confirmation() {
  python3 - "$@" <<'PY'
import os, pty, select, subprocess, sys, time
answer = sys.argv[1]
command = sys.argv[2:]
master, slave = pty.openpty()
process = subprocess.Popen(command, stdin=slave, stdout=slave, stderr=slave, close_fds=True)
os.close(slave)
output = bytearray()
sent = False
phase_timeout = 20
phase = 'show the recovery confirmation prompt'
deadline = time.monotonic() + phase_timeout
while process.poll() is None:
    remaining = deadline - time.monotonic()
    if remaining <= 0:
        break
    ready, _, _ = select.select([master], [], [], min(remaining, 0.1))
    if not ready:
        continue
    try:
        chunk = os.read(master, 4096)
    except OSError:
        break
    if not chunk:
        break
    output.extend(chunk)
    if not sent and b'[y/N]' in output:
        if os.environ.get('MX_TEST_CONFIRM_HOOK'):
            subprocess.run([os.environ['MX_TEST_CONFIRM_HOOK']], check=True)
        os.write(master, b'\x04' if answer == 'EOF' else (answer + '\n').encode())
        sent = True
        # Revalidating ownership after consent has a separate time budget.
        # Keep reading the PTY while the installer completes that phase.
        phase = 'exit after the confirmation response'
        deadline = time.monotonic() + phase_timeout
try:
    process.wait(timeout=max(0, deadline - time.monotonic()))
except subprocess.TimeoutExpired:
    while select.select([master], [], [], 0)[0]:
        try:
            chunk = os.read(master, 4096)
        except OSError:
            break
        if not chunk:
            break
        output.extend(chunk)
    sys.stderr.write(f'installer did not {phase} within {phase_timeout} seconds\n')
    sys.stderr.buffer.write(output)
    process.terminate()
    try:
        process.wait(timeout=1)
    except subprocess.TimeoutExpired:
        process.kill()
        process.wait(timeout=1)
    os.close(master)
    sys.exit(124)
# The child can exit between poll() and the final PTY read. Drain the bytes
# already queued after wait so a fast cancellation keeps its final diagnostic.
while select.select([master], [], [], 0)[0]:
    try:
        chunk = os.read(master, 4096)
    except OSError:
        break
    if not chunk:
        break
    output.extend(chunk)
os.close(master)
sys.stdout.buffer.write(output)
if not sent:
    sys.stderr.write('installer did not show the recovery confirmation prompt\n')
    sys.exit(125)
sys.exit(process.returncode)
PY
}

package="$TMP_ROOT/multplx-package"
release_binary=${MX_RUST_BIN:-$ROOT/target/release/mx}
"$ROOT/bin/mx-release-package.sh" "$package" "$release_binary" >/dev/null
[ -f "$package/runtime/AGENTS.md" ] || fail 'package omitted the runtime contract'
[ -f "$package/runtime/CLAUDE.md" ] && [ ! -L "$package/runtime/CLAUDE.md" ] \
  || fail 'package omitted the materialized Claude contract'
cmp -s "$package/runtime/AGENTS.md" "$package/runtime/CLAUDE.md" \
  || fail 'Claude and canonical package contracts differ'
[ ! -e "$package/runtime/AGENTS_E.md" ] || fail 'package exposed the dormant development filename'
source_contract=$ROOT/cli/Runtime/AGENTS.md
while IFS= read -r -d '' source; do
  relative=${source#cli/Runtime/}
  cmp -s "$ROOT/$source" "$package/runtime/$relative" || fail "packaged asset differs: $relative"
  case "$relative" in
    .agents/skills/*)
      cmp -s "$ROOT/$source" "$package/runtime/.claude/skills/${relative#.agents/skills/}" \
        || fail "Claude skill differs: $relative" ;;
  esac
done < <(git -C "$ROOT" ls-files -z -- cli/Runtime/.agents/skills cli/Runtime/.claude/settings.json cli/Runtime/.codex cli/Runtime/.cursor cli/Runtime/.pi)
cmp -s "$source_contract" "$package/runtime/AGENTS.md" \
  || fail 'package did not publish the source contract as canonical AGENTS.md'
assert_grep '](../AGENTS.md)' "$package/runtime/docs/configuration.md" 'CLI guide lost the installed operating contract'
assert_grep '](../.agents/skills/harness-adapters/SKILL.md)' "$package/runtime/docs/configuration.md" 'installed skill link differs'
assert_grep '](../../AGENTS.md)' "$package/runtime/docs/supervision-protocols/unknown.md" 'fallback supervision points outside the installation'
assert_grep '/blob/main/AGENTS.md)' "$package/runtime/docs/README.md" 'installed contributor link points at the operating contract'
assert_no_grep 'porting.md\|CLAUDE.md\|dormant release contract\|do not activate' \
  "$package/runtime/AGENTS.md" \
  'packaged runtime contract contains development-only instructions or links'
package_help=$("$package/bin/mx" --help)
assert_contains "$package_help" 'seeded persistent sub-agent home' \
  'packaged help retained an active daemon-role label for backlog handoff'
assert_contains "$package_help" 'legacy publication-mode and yolo compatibility settings' \
  'packaged help presented legacy project settings as current policy'
assert_contains "$package_help" 'live persistent sub-agent homes' \
  'packaged help retained an active daemon-role label for config propagation'
[ ! -e "$package/.git" ] && [ ! -e "$package/runtime/.git" ] \
  || fail 'package contains source Git state'
[ -x "$package/runtime/target/release/mx" ] \
  && cmp -s "$package/bin/mx" "$package/runtime/target/release/mx" \
  || fail 'package runtime fallback is not the exact release binary'
[ ! -e "$package/runtime/docs/calm-mode-feasibility.md" ] \
  && ! find "$package/runtime/docs" -maxdepth 1 -name 'mx-test-*.json' -print -quit | grep -q . \
  || fail 'package included development evidence instead of runtime documentation'
if LC_ALL=C grep -R -I -q '/Users/' "$package/runtime"; then
  fail 'package included a private macOS user-home path'
fi
for required in \
  runtime/.codex/hooks.json runtime/.cursor/hooks.json \
  runtime/.pi/extensions/mx-primary-turnend-guard.ts \
  runtime/.pi/extensions/mx-native-chat.ts \
  runtime/docs/supervision-protocols/codex.md \
  runtime/workflows/new-feature.workflow.md; do
  [ -f "$package/$required" ] || fail "package omitted $required"
done
pass 'release package contains version-matched public runtime assets without a source checkout'

# Recompute an explicit fixture manifest so semantic correspondence checks are
# exercised independently of ordinary checksum corruption rejection.
fixture_manifest() {
  local fixture=$1
  (cd "$fixture"
    find . -type f ! -name SHA256SUMS -print0 | LC_ALL=C sort -z \
      | while IFS= read -r -d '' file; do
          local digest mode
          if command -v shasum >/dev/null 2>&1; then
            digest=$(shasum -a 256 "$file" | awk '{print $1}')
          else
            digest=$(sha256sum "$file" | awk '{print $1}')
          fi
          if [ -x "$file" ]; then mode=0755; else mode=0644; fi
          printf '%s\t%s\t%s\n' "$digest" "$mode" "${file#./}"
        done >SHA256SUMS)
}
legacy_package="$TMP_ROOT/legacy-package"
cp -R "$package" "$legacy_package"
rm "$legacy_package/runtime/CLAUDE.md"
fixture_manifest "$legacy_package"
"$package/bin/mx" launcher-install --package "$legacy_package" \
  --bin-dir "$TMP_ROOT/legacy-install/bin" --config-dir "$TMP_ROOT/legacy-install/config" \
  --data-dir "$TMP_ROOT/legacy-install/data" >/dev/null \
  || fail 'installer rejected a legacy package without CLAUDE.md'
cmp -s "$TMP_ROOT/legacy-install/data/runtime/AGENTS.md" "$TMP_ROOT/legacy-install/data/runtime/CLAUDE.md" \
  || fail 'legacy package installation did not derive Claude instructions'
"$package/bin/mx" launcher-install --upgrade --package "$package" \
  --bin-dir "$TMP_ROOT/legacy-install/bin" --config-dir "$TMP_ROOT/legacy-install/config" \
  --data-dir "$TMP_ROOT/legacy-install/data" >/dev/null \
  || fail 'legacy derived Claude instructions prevented package upgrade'
pass 'legacy verified packages derive Claude instructions and upgrade normally'

mismatched_package="$TMP_ROOT/mismatched-package"
cp -R "$package" "$mismatched_package"
printf 'stale contributor instructions\n' >"$mismatched_package/runtime/CLAUDE.md"
fixture_manifest "$mismatched_package"
if "$package/bin/mx" launcher-install --package "$mismatched_package" \
  --bin-dir "$TMP_ROOT/mismatched-install/bin" --config-dir "$TMP_ROOT/mismatched-install/config" \
  --data-dir "$TMP_ROOT/mismatched-install/data" >"$TMP_ROOT/mismatched.out" 2>"$TMP_ROOT/mismatched.err"; then
  fail 'installer accepted verified but mismatched Claude instructions'
fi
assert_grep 'CLAUDE.md must match AGENTS.md' "$TMP_ROOT/mismatched.err" \
  'installer did not explain the contract mismatch'
pass 'verified package contracts must agree across harness entry points'

canonical_source="$TMP_ROOT/canonical-source"
mkdir -p "$canonical_source/bin"
cp "$ROOT/bin/mx-release-package.sh" "$canonical_source/bin/mx-release-package.sh"
cp "$ROOT/Cargo.toml" "$canonical_source/Cargo.toml"
printf '# developer guide\n' >"$canonical_source/AGENTS.md"
mkdir -p "$canonical_source/.codex"
printf 'developer only\n' >"$canonical_source/.codex/hooks.json"
git -C "$canonical_source" init -q
git -C "$canonical_source" add AGENTS.md .codex Cargo.toml bin/mx-release-package.sh
canonical_package="$TMP_ROOT/canonical-package"
if "$canonical_source/bin/mx-release-package.sh" "$canonical_package" "$release_binary" >"$TMP_ROOT/absent.log" 2>&1; then
  fail 'packaging accepted developer guidance as the CLI contract'
fi
assert_grep 'cli/Runtime/AGENTS.md' "$TMP_ROOT/absent.log" 'missing CLI contract was not diagnosed'
mkdir -p "$canonical_source/cli/Runtime"
printf '# canonical release contract\n' >"$canonical_source/cli/Runtime/AGENTS.md"
git -C "$canonical_source" add cli/Runtime/AGENTS.md
"$canonical_source/bin/mx-release-package.sh" "$canonical_package" "$release_binary" >/dev/null
assert_grep 'canonical release contract' "$canonical_package/runtime/AGENTS.md" \
  'release package did not accept the canonical cutover filename'
[ ! -e "$canonical_package/runtime/AGENTS_E.md" ] \
  || fail 'canonical package exposed a dormant development filename'
assert_absent "$canonical_package/runtime/.codex/hooks.json" 'developer hook leaked into package'
pass 'packaging requires the CLI contract and excludes contributor guidance and hooks'

tampered="$TMP_ROOT/tampered"
cp -R "$package" "$tampered"
printf '\ntampered\n' >>"$tampered/runtime/AGENTS.md"
mkdir -p "$TMP_ROOT/tampered-install"
if "$tampered/bin/mx" launcher-install --package "$tampered" \
    --bin-dir "$TMP_ROOT/tampered-install/bin" \
    --config-dir "$TMP_ROOT/tampered-install/config" \
    --data-dir "$TMP_ROOT/tampered-install/data" >/dev/null 2>&1; then
  fail 'installer accepted a package with changed assets'
fi
[ ! -e "$TMP_ROOT/tampered-install/bin/multplx" ] \
  || fail 'tampered package published a binary'
pass 'package validation refuses changed assets before publication'

install="$TMP_ROOT/install"
mkdir -p "$TMP_ROOT/unrelated"
(
  cd "$TMP_ROOT/unrelated"
  env -u MX_RUST_SOURCE_ROOT -u MX_LAUNCHER_DEFAULT_ROOT \
    "$package/bin/mx" launcher-install --package "$package" \
      --bin-dir "$install/bin" --config-dir "$install/config" \
      --data-dir "$install/data" >/dev/null
)
[ "$(cat "$install/config/root")" = "$install/data/runtime" ] \
  || fail 'package root record does not select installed assets'
[ "$(cat "$install/config/home")" = "$install/data/home" ] \
  || fail 'package home record does not select persistent state'
[ ! -e "$install/data/runtime/.git" ] || fail 'install fabricated a runtime repository'
output=$(cd "$TMP_ROOT/unrelated" && "$install/bin/multplx" paths)
assert_contains "$output" "root=$install/data/runtime" 'installed package did not launch away from source'
assert_contains "$output" "home=$install/data/home" 'installed package lost its persistent home'
pass 'package installs and launches from an unrelated directory without Rust or a source checkout'

# Exercise the installed asset tree and actual readers without inherited MX_*.
python3 - "$package" "$TMP_ROOT" <<'PY_INSTALLED'
import json, os, pathlib, socket, subprocess, sys, urllib.request
package, temporary = map(pathlib.Path, sys.argv[1:])
case = temporary / 'fresh-installed-runtime'
caller = temporary / 'unrelated'
env = {key: value for key, value in os.environ.items() if not key.startswith('MX_')}
env.update(HOME=str(case), XDG_CONFIG_HOME=str(case / 'xdg-config'),
           XDG_DATA_HOME=str(case / 'xdg-data'))
def run(binary, args, extra=None, success=True):
    result = subprocess.run([str(binary), *args], cwd=caller, env=dict(env, **(extra or {})),
                            capture_output=True, text=True, timeout=20)
    assert result.returncode == 0 if success else result.returncode != 0, result
    return result.stdout.strip()
run(package / 'bin/mx', ['launcher-install', '--package', str(package),
    '--bin-dir', str(case / 'bin'), '--config-dir', str(case / 'config'),
    '--data-dir', str(case / 'data')])
mx = case / 'bin/mx'
home = case / 'data/home'
backlog = home / 'data/backlog.md'
assert (case / 'data/runtime/target/release/mx').is_file()
assert (case / 'data/runtime/.multplx-config').read_text().strip() == str(case / 'config')
assert not backlog.exists(), 'fixture is not a fresh installed home'
# Direct installed `mx` commands bind project registration to the configured
# home even when the child receives no MX_* variables.
project = temporary / 'registered checkout'
project.mkdir()
subprocess.run(['git', 'init', '-q', str(project)], check=True)
subprocess.run(['git', '-C', str(project), '-c', 'user.name=Fixture',
    '-c', 'user.email=fixture@example.invalid', 'commit', '--allow-empty', '-qm', 'fixture'],
    check=True)
run(mx, ['project', 'register', str(project), '--alias', 'bound-project'])
catalog = run(mx, ['project', 'list'])
assert 'bound-project' in catalog, catalog
assert (home / 'data/projects.json').is_file()
assert not (case / 'data/runtime/data/projects.json').exists()
# Operator commands run with the operational home selected, as in a launched session.
operator = {'MX_HOME': str(home)}
run(mx, ['backlog', 'add', 'bad/id', 'Bad'], operator, success=False)
assert not backlog.exists(), 'invalid add initialized the backlog'
for task, title in [('notetaker-sqlite', 'NoteTaker: replace PostgreSQL with SQLite and publish PR'),
                    ('notes-review', 'Review notes'), ('notes-tests', 'Test notes'),
                    ('notes-release', 'Release notes')]:
    run(mx, ['backlog', 'add', task, title], operator)
run(mx, ['backlog', 'block', 'notes-release', '--by', 'notetaker-sqlite'], operator)
run(mx, ['backlog', 'validate'], operator)
assert 'blocked_by: notetaker-sqlite' in run(mx, ['backlog', 'show', 'notes-release'], operator)
(home / 'state/notetaker-sqlite.journal').write_text(json.dumps({
    'ts': '2026-10-03T12:00:00Z', 'task': 'notetaker-sqlite', 'source': 'fixture',
    'event': 'task.spawned', 'detail': {}}) + '\n')
with socket.socket() as sock:
    sock.bind(('127.0.0.1', 0))
    env['MX_VIZ_PORT'] = str(sock.getsockname()[1])
env['MX_VIZ_IDLE_SECS'] = '30'
def api(url, path):
    with urllib.request.urlopen(url + path, timeout=15) as response:
        assert response.status == 200
        return json.load(response)
try:
    for binary in [mx, case / 'bin/multplx']:
        url = run(binary, ['viz', '--no-open'])
        snapshot = api(url, 'api/state')['snapshot']
        assert snapshot['mx_home'] == str(home), snapshot
        assert snapshot['schema'] == 'mx-system-snapshot.v1', snapshot
        doctor = api(url, 'api/doctor')
        assert doctor['schema'] == 'mx-doctor.v1', doctor
        timeline = api(url, 'api/timeline/notetaker-sqlite')
        assert timeline['records'][0]['task'] == 'notetaker-sqlite', timeline
        meta = api(url, 'api/meta')
        assert meta['refresh']['error'] is None, meta
finally:
    run(mx, ['viz', 'stop'])

# Packaged adapters retain their exact binary and configured home when
# subprocess launch environments omit every MX_* variable.
runtime_mx = case / 'data/runtime/target/release/mx'
run(runtime_mx, ['backlog', 'add', 'filtered-home-task', 'Filtered environment'])
assert 'filtered-home-task' in backlog.read_text(), backlog.read_text()
reported = run(case / 'data/runtime/bin/mx-report', ['--list-states'])
assert 'done' in reported, reported

custom = temporary / 'custom install with spaces'
custom_home = temporary / 'custom operator home'
custom_home.mkdir()
run(package / 'bin/mx', ['launcher-install', '--package', str(package),
    '--bin-dir', str(custom / 'bin'), '--config-dir', str(custom / 'config'),
    '--data-dir', str(custom / 'data'), '--home', str(custom_home)])
run(custom / 'data/runtime/target/release/mx',
    ['backlog', 'add', 'custom-home-task', 'Custom home'])
assert 'custom-home-task' in (custom_home / 'data/backlog.md').read_text()
PY_INSTALLED
[ "$?" -eq 0 ] || fail 'fresh installed backlog and real Viz readers failed'
pass 'fresh package backlog initializes atomically and Viz uses actual installed reader wrappers'
pass 'filtered-environment adapters and direct mx use the validated custom install binding'

launcher_help=$(env -u MX_MULTICALL_EXPLICIT "$install/bin/multplx" --help) \
  || fail 'installed multplx --help failed without explicit multicall mode'
assert_contains "$launcher_help" 'multplx PATH|ALIAS' \
  'installed multplx --help did not reach the public launcher'
env -u MX_MULTICALL_EXPLICIT "$install/bin/multplx" task --help >/dev/null \
  || fail 'installed multplx task --help failed without explicit multicall mode'
env -u MX_MULTICALL_EXPLICIT "$install/bin/multplx" project --help >/dev/null \
  || fail 'installed multplx project --help failed without explicit multicall mode'
pass 'installed global help, task and project commands retain launcher dispatch'

for wrapper in \
  mx-workflow.sh mx-deep-review.sh mx-timeline.sh mx-headroom.sh \
  mx-backlog.sh mx-system-view.sh mx-system-snapshot.sh; do
  if wrapper_help=$(env -u MX_MULTICALL_EXPLICIT \
      MX_RUST_SOURCE_ROOT="$install/data/runtime" \
      MX_ROOT_OVERRIDE="$install/data/runtime" MX_HOME="$install/data/home" \
      MX_RUST_BIN="$install/bin/multplx" \
      "$install/data/runtime/bin/$wrapper" --help 2>&1); then
    :
  else
    fail "installed $wrapper --help failed with MX_MULTICALL_EXPLICIT unset: $wrapper_help"
  fi
done
pass 'installed documented command wrappers dispatch explicitly through the multplx binary'

project="$TMP_ROOT/borrowed-project"
mx_git_init_commit "$project"
printf 'borrowed sentinel\n' >"$project/untracked-sentinel"
home_output=$(MX_MULTICALL_EXPLICIT=1 MX_ROOT_OVERRIDE="$install/data/runtime" \
  MX_HOME="$install/data/home" MX_DAEMON_CHARTER='Package home' \
  "$install/bin/multplx" home-seed packaged-worker - "$project") \
  || fail "packaged private home seed failed: $home_output"
private_home=$(printf '%s\n' "$home_output" | sed -n 's/^home=//p' | tail -n 1)
[ -d "$private_home" ] && [ ! -e "$private_home/.git" ] \
  || fail 'packaged persistent home was not a private non-Git directory'
[ -f "$private_home/AGENTS.md" ] && [ -d "$private_home/.agents/skills" ] \
  || fail 'packaged persistent home lost installed assets'
[ -L "$private_home/AGENTS.md" ] && [ -L "$private_home/CLAUDE.md" ] \
  || fail 'private home copied instructions instead of following installed runtime'
cmp -s "$private_home/CLAUDE.md" "$install/data/runtime/AGENTS.md" \
  || fail 'private Claude instructions differ from installed runtime'
[ -d "$private_home/.claude/skills" ] \
  || fail 'private home has no Claude-discoverable skill path'
[ "$(cat "$project/untracked-sentinel")" = 'borrowed sentinel' ] \
  || fail 'persistent-home provisioning changed the borrowed repository'
[ -z "$(git -C "$project" status --porcelain --untracked-files=no)" ] \
  || fail 'persistent-home provisioning changed tracked borrowed-repository state'
pass 'packaged persistent homes stay private and retain borrowed repository ownership'

fakebin="$TMP_ROOT/no-source-tools"
mkdir -p "$fakebin"
for forbidden in cargo rustc treehouse; do
  cat >"$fakebin/$forbidden" <<SH
#!/bin/sh
printf '%s\n' '$forbidden' >>'$TMP_ROOT/forbidden-tools-invoked'
exit 99
SH
  chmod +x "$fakebin/$forbidden"
done
cat >"$fakebin/gh" <<'SH'
#!/bin/sh
exit 0
SH
chmod +x "$fakebin/gh"
cat >"$fakebin/codex" <<'SH'
#!/bin/sh
smoke=
for argument do
  case "$argument" in --dispatch-smoke|--package-hook-smoke) smoke=$argument ;; esac
done
if [ "$smoke" = --dispatch-smoke ]; then
  [ -x "${MX_RUST_BIN:-}" ] || exit 91
  command -v multplx >/dev/null || exit 92
  multplx task --help >/dev/null || exit 93
  multplx project --help >/dev/null || exit 94
  MX_MULTICALL_EXPLICIT=1 "$MX_LAUNCH_BIN_PATH" operational-input --help >/dev/null || exit 93
  printf 'public-dispatch-ok\n'
  exit 0
fi
if [ "$smoke" = --package-hook-smoke ]; then
  [ -x "${MX_RUST_BIN:-}" ] || exit 81
  command -v mx >/dev/null || exit 84
  mx --help >/dev/null || exit 85
  "$MX_RUST_BIN" primitive primary-scope "$MX_ROOT_OVERRIDE" "$MX_HOME/state" || exit 86
  if MX_TASK_ID=worker MX_CURRENT_ADMISSION_ID=worker \
      "$MX_RUST_BIN" primitive primary-scope "$MX_ROOT_OVERRIDE" "$MX_HOME/state"; then
    exit 88
  fi
  if DEEP_REVIEW_GATE=1 MX_GATE_REFUSE_BYPASS=0 \
      "$MX_RUST_BIN" primitive primary-scope "$MX_ROOT_OVERRIDE" "$MX_HOME/state"; then
    exit 89
  fi
  nudge=$("$MX_ROOT_OVERRIDE/bin/mx-sessionstart-nudge.sh") || exit 82
  printf '%s\n' "$nudge" | grep 'MULTPLX_OP: v1 session-start:' >/dev/null || exit 87
  printf '%s\n' '{"tool_name":"Read","tool_input":{}}' \
    | "$MX_ROOT_OVERRIDE/bin/mx-subagent-pretool-check.sh" >/dev/null || exit 83
  printf 'packaged-hooks-ok\n'
  exit 0
fi
printf 'packaged-codex 1.0\n'
SH
chmod +x "$fakebin/codex"
runtime_path="/usr/bin:/bin"
case "$(uname -s)" in
  Darwin) runtime_path="/usr/bin:/bin:/usr/sbin:/sbin" ;;
esac
stale_bin="$TMP_ROOT/stale-global-bin"
mkdir -p "$stale_bin"
cat >"$stale_bin/multplx" <<SH
#!/bin/sh
printf 'stale-global-multplx\n' >>'$TMP_ROOT/stale-multplx-invoked'
exit 97
SH
chmod +x "$stale_bin/multplx"
package_mx() {
  PATH="$fakebin:$runtime_path" MX_MULTICALL_EXPLICIT=1 \
    MX_ROOT_OVERRIDE="$install/data/runtime" MX_HOME="$install/data/home" \
    MX_STATE_OVERRIDE="$install/data/home/state" \
    MX_DATA_OVERRIDE="$install/data/home/data" \
    MX_CONFIG_OVERRIDE="$install/data/home/config" \
    "$install/bin/multplx" "$@"
}

PATH="$fakebin:$runtime_path" "$install/bin/multplx" doctor --json --check tools \
  >"$TMP_ROOT/package-doctor.json" \
  || fail 'packaged startup dependency check failed with declared tools present'
jq -e '.summary == {ok:1,warn:0,fail:0} and
  .findings[0].message == "required tools are present; worktrees use built-in Git allocation"' \
  "$TMP_ROOT/package-doctor.json" >/dev/null \
  || fail 'packaged dependency check did not select the built-in Git manager'
PATH="$fakebin:$runtime_path" "$install/bin/multplx" workspace --plain \
  >"$TMP_ROOT/package-workspace.txt" \
  || fail 'package-only workspace startup failed'
assert_grep 'Multplx workspace' "$TMP_ROOT/package-workspace.txt" \
  'package-only workspace did not render'
PATH="$fakebin:$runtime_path" MX_REAL_CODEX="$fakebin/codex" \
  MX_LAUNCH_BIN_PATH="$install/bin/multplx" \
  MX_RUST_BIN="$install/bin/multplx" \
  MX_ROOT_OVERRIDE="$install/data/runtime" MX_HOME="$install/data/home" \
  env -u MX_LAUNCH_VALIDATED \
  "$install/data/runtime/bin/mx-launch-harness.sh" codex --version \
  >"$TMP_ROOT/package-harness-version.txt" \
  || fail 'packaged harness adapter rejected its non-Git runtime'
assert_grep 'packaged-codex 1.0' "$TMP_ROOT/package-harness-version.txt" \
  'packaged harness adapter did not execute the detected harness'
(
  cd "$project"
  PATH="$stale_bin:$fakebin:$runtime_path" MX_MULTICALL_EXPLICIT=1 \
    MX_ROOT_OVERRIDE="$install/data/runtime" MX_HOME="$install/data/home" \
    "$install/bin/multplx" launcher codex --dispatch-smoke
) >"$TMP_ROOT/package-harness-dispatch.txt" 2>"$TMP_ROOT/package-harness-dispatch.err" \
  || { cat "$TMP_ROOT/package-harness-dispatch.err" >&2; fail 'installed provider did not resolve public commands through the captured package runtime'; }
assert_grep 'public-dispatch-ok' "$TMP_ROOT/package-harness-dispatch.txt" \
  'installed provider dispatch smoke did not complete'
 [ ! -e "$TMP_ROOT/stale-multplx-invoked" ] \
  || fail 'installed provider resolved multplx from stale inherited PATH'
pass 'installed provider resolves public task and project commands through the captured runtime'
cat >"$fakebin/sh" <<'SH'
#!/bin/sh
command -v multplx >/dev/null || exit 94
multplx task --help >/dev/null || exit 95
multplx project --help >/dev/null || exit 96
MX_MULTICALL_EXPLICIT=1 "$MX_LAUNCH_BIN_PATH" operational-input --help >/dev/null || exit 96
printf 'activated-dispatch-ok\n'
SH
chmod +x "$fakebin/sh"
PATH="$stale_bin:$fakebin:$runtime_path" MX_LAUNCH_SHELL="$fakebin/sh" \
  MX_RUST_BIN="$install/bin/multplx" \
  MX_MULTICALL_EXPLICIT=1 \
  "$install/bin/multplx" launcher shell >"$TMP_ROOT/activated-shell-dispatch.txt" \
  || fail 'installed activated shell did not receive public dispatch while retaining explicit internal dispatch'
assert_grep 'activated-dispatch-ok' "$TMP_ROOT/activated-shell-dispatch.txt" \
  'installed activated shell dispatch smoke did not complete'
 [ ! -e "$TMP_ROOT/stale-multplx-invoked" ] \
  || fail 'activated shell resolved multplx from stale inherited PATH'
pass 'installed activated shell resolves public commands through the captured runtime'
if PATH="$fakebin:$runtime_path" MX_REAL_CODEX="$fakebin/codex" \
    env -u MX_RUST_BIN -u MX_LAUNCH_BIN_PATH \
    "$install/bin/multplx" codex --package-hook-smoke \
    >"$TMP_ROOT/package-hooks.txt" 2>"$TMP_ROOT/package-hooks.err"; then
  package_hook_status=0
else
  package_hook_status=$?
fi
[ "$package_hook_status" -eq 0 ] \
  || fail "packaged launcher runtime hook smoke exited $package_hook_status: $(cat "$TMP_ROOT/package-hooks.err" "$TMP_ROOT/package-hooks.txt")"
assert_grep 'packaged-hooks-ok' "$TMP_ROOT/package-hooks.txt" \
  'packaged SessionStart or PreToolUse adapter could not resolve the installed runtime'
pass 'package-launched SessionStart and PreToolUse adapters resolve the installed Rust runtime'

mkdir -p "$TMP_ROOT/package-mcp-state"
printf '%s\n' \
  '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"package-test","version":"1"}}}' \
  | env -i PATH="$runtime_path" MX_TASK_ID=package-mcp \
      MX_HOME="$install/data/home" MX_REPORT_STATE_OVERRIDE="$TMP_ROOT/package-mcp-state" \
      MX_RUST_BIN="$install/bin/multplx" MX_MULTICALL_EXPLICIT=1 \
      "$install/data/runtime/bin/mx-report-mcp" >"$TMP_ROOT/package-mcp.txt" \
  || fail 'packaged report MCP could not start from its explicit server environment'
jq -e 'select(.id == 1) | .result.protocolVersion == "2025-06-18"' \
  "$TMP_ROOT/package-mcp.txt" >/dev/null \
  || fail 'packaged report MCP omitted its initialize response'
pass 'packaged report MCP binds the installed runtime without inherited launcher state'

repo_two="$TMP_ROOT/nested/team-two/service"
repo_three="$TMP_ROOT/another depth/team-three/tool"
mx_git_init_commit "$repo_two"
mx_git_init_commit "$repo_three"
for item in "one:$project" "two:$repo_two" "three:$repo_three"; do
  label=${item%%:*}
  repo_path=${item#*:}
  package_mx task --project "$repo_path" --request-id "package-$label" \
    --batch-id package-multi --task-id "package-$label" "Package task $label" \
    >"$TMP_ROOT/task-$label.json" || fail "package task intake failed for $label"
  jq -e --arg task "package-$label" '
    .newly_accepted == true and .implementation_started == false and
    .request.task_id == $task and .request.batch_id == "package-multi"
  ' "$TMP_ROOT/task-$label.json" >/dev/null \
    || fail "package task receipt differs for $label"
  base=$(git -C "$repo_path" rev-parse HEAD)
  package_mx worktree acquire "$repo_path" --request "package-allocation-$label" \
    --task "package-$label" --attempt "package-$label-attempt" --base "$base" \
    >"$TMP_ROOT/allocation-$label.json" || fail "package allocation failed for $label"
  allocation_path=$(jq -r '.binding.path' "$TMP_ROOT/allocation-$label.json")
  [ "$allocation_path" != "$repo_path" ] && [ "$(git -C "$allocation_path" rev-parse HEAD)" = "$base" ] \
    || fail "package allocation reused or changed borrowed checkout $label"
done
jq -s -e 'map(.request.project_id) | unique | length == 3' \
  "$TMP_ROOT/task-one.json" "$TMP_ROOT/task-two.json" "$TMP_ROOT/task-three.json" >/dev/null \
  || fail 'package multi-repository intake conflated project identities'
[ "$(cat "$project/untracked-sentinel")" = 'borrowed sentinel' ] \
  || fail 'package multi-repository work changed the borrowed checkout'
[ ! -e "$TMP_ROOT/forbidden-tools-invoked" ] \
  || fail "package-only startup invoked $(tr '\n' ' ' <"$TMP_ROOT/forbidden-tools-invoked")"
pass 'package-only startup and three-repository work use declared tools and built-in worktrees'

printf '{}\n' >"$install/data/home/state/workspace-launch.json"
if "$package/bin/mx" launcher-install --upgrade --package "$package" \
    --home "$TMP_ROOT/proposed-other-home" \
    --bin-dir "$install/bin" --config-dir "$install/config" \
    --data-dir "$install/data" >"$TMP_ROOT/reserved-upgrade.out" \
    2>"$TMP_ROOT/reserved-upgrade.err"; then
  fail 'package upgrade changed assets while a launch reservation existed'
fi
assert_grep 'workspace launch cannot be verified' "$TMP_ROOT/reserved-upgrade.err" \
  'package upgrade did not explain the uncertain launch boundary'
[ "$(cat "$install/data/home/state/workspace-launch.json")" = '{}' ] \
  || fail 'malformed launch reservation changed during refused upgrade'

# The current shell PID with an old start marker models a verified PID reuse.
# A non-interactive upgrade must refuse without removing the reservation.
printf '{"schema":"mx-workspace-launch.v1","owner":{"pid":%s,"started":"retired-lifetime"}}\n' \
  "$$" >"$install/data/home/state/workspace-launch.json"
cp "$install/data/home/state/workspace-launch.json" "$TMP_ROOT/stale-launch.before"
if "$package/bin/mx" launcher-install --upgrade --package "$package" \
    --bin-dir "$install/bin" --config-dir "$install/config" --data-dir "$install/data" \
    </dev/null >"$TMP_ROOT/stale-upgrade.out" 2>"$TMP_ROOT/stale-upgrade.err"; then
  fail 'non-interactive package upgrade accepted stale launch without confirmation'
fi
assert_grep 'recover-stale-launch' "$TMP_ROOT/stale-upgrade.err" \
  'non-interactive stale launch refusal omitted its recovery command'
cmp -s "$TMP_ROOT/stale-launch.before" "$install/data/home/state/workspace-launch.json" \
  || fail 'non-interactive refusal changed the stale launch reservation'
if output=$(run_tty_confirmation n "$package/bin/mx" launcher-install --upgrade --package "$package" \
    --bin-dir "$install/bin" --config-dir "$install/config" --data-dir "$install/data" 2>&1); then
  fail 'negative interactive confirmation accepted stale launch recovery'
fi
assert_contains "$output" '[y/N]' 'interactive stale launch recovery omitted its default-No prompt'
assert_contains "$output" 'upgrade cancelled' 'negative confirmation did not explain cancellation'
cmp -s "$TMP_ROOT/stale-launch.before" "$install/data/home/state/workspace-launch.json" \
  || fail 'negative confirmation changed the stale launch reservation'
if output=$(run_tty_confirmation EOF "$package/bin/mx" launcher-install --upgrade --package "$package" \
    --bin-dir "$install/bin" --config-dir "$install/config" --data-dir "$install/data" 2>&1); then
  fail 'interactive EOF accepted stale launch recovery'
fi
assert_contains "$output" 'upgrade cancelled' 'EOF did not take the default-No recovery path'
cmp -s "$TMP_ROOT/stale-launch.before" "$install/data/home/state/workspace-launch.json" \
  || fail 'EOF changed the stale launch reservation'

printf 'kind=actor\nbackend=tmux\n' >"$install/data/home/state/recovery-blocker.meta"
if output=$("$package/bin/mx" launcher-install --upgrade --recover-stale-launch --package "$package" \
    --bin-dir "$install/bin" --config-dir "$install/config" --data-dir "$install/data" 2>&1); then
  fail 'package upgrade ignored a recorded task user after stale launch approval'
fi
assert_contains "$output" 'recorded task user' \
  'stale launch recovery failed to preserve the recorded task-user gate'
cmp -s "$TMP_ROOT/stale-launch.before" "$install/data/home/state/workspace-launch.json" \
  || fail 'blocked upgrade removed the approved stale launch reservation'
rm "$install/data/home/state/recovery-blocker.meta"
if output=$(run_tty_confirmation y "$package/bin/mx" launcher-install --upgrade --package "$package" \
    --bin-dir "$install/bin" --config-dir "$install/config" --data-dir "$install/data" 2>&1); then
  :
else
  status=$?
  fail "explicit stale launch recovery did not complete (status $status): $output"
fi
assert_contains "$output" 'workspace launch' 'positive confirmation prompt was not shown'
[ ! -e "$install/data/home/state/workspace-launch.json" ] \
  || fail 'explicit stale launch recovery retained the reservation'

# Uninstall retains its strict refusal even for a verified stale reservation.
printf '{"schema":"mx-workspace-launch.v1","owner":{"pid":%s,"started":"retired-lifetime"}}\n' \
  "$$" >"$install/data/home/state/workspace-launch.json"
if "$package/bin/mx" launcher-install --uninstall \
    --bin-dir "$install/bin" --config-dir "$install/config" --data-dir "$install/data" \
    >"$TMP_ROOT/stale-uninstall.out" 2>"$TMP_ROOT/stale-uninstall.err"; then
  fail 'uninstall accepted stale launch recovery without its upgrade confirmation path'
fi
assert_grep 'verified stale workspace launch' "$TMP_ROOT/stale-uninstall.err" \
  'uninstall stale launch refusal omitted its unchanged recovery boundary'
[ -e "$install/data/home/state/workspace-launch.json" ] \
  || fail 'uninstall removed a stale workspace launch reservation'
rm "$install/data/home/state/workspace-launch.json"
pass 'package upgrades confirm exact stale launch recovery and preserve other runtime gates'

printf 'kind=actor\nbackend=tmux\n' >"$install/data/home/state/recorded-user.meta"
if "$package/bin/mx" launcher-install --upgrade --package "$package" \
    --bin-dir "$install/bin" --config-dir "$install/config" \
    --data-dir "$install/data" >"$TMP_ROOT/in-use-upgrade.out" \
    2>"$TMP_ROOT/in-use-upgrade.err"; then
  fail 'package upgrade changed assets while a recorded task user existed'
fi
assert_grep 'recorded task user' "$TMP_ROOT/in-use-upgrade.err" \
  'package upgrade did not explain the active-use boundary'
if "$package/bin/mx" launcher-install --uninstall \
    --bin-dir "$install/bin" --config-dir "$install/config" \
    --data-dir "$install/data" >"$TMP_ROOT/in-use-uninstall.out" \
    2>"$TMP_ROOT/in-use-uninstall.err"; then
  fail 'package uninstall removed assets while a recorded task user existed'
fi
assert_grep 'recorded task user' "$TMP_ROOT/in-use-uninstall.err" \
  'package uninstall did not explain the active-use boundary'
rm "$install/data/home/state/recorded-user.meta"
pass 'package upgrade and uninstall refuse recorded or uncertain runtime users'

# Create a real canonical worker through the installed spawn and typed report
# paths. Its schedule remains unfinished while the exact cmux endpoint is stopped.
worker_project="$TMP_ROOT/upgrade-worker-project"
mx_git_init_commit "$worker_project"
cmux="$TMP_ROOT/upgrade-cmux"
cat >"$cmux" <<'SH'
#!/bin/sh
set -eu
case "$1" in
  version) echo 'cmux 0.64.17 (97) [abcdef1]' ;;
  ping) echo PONG ;;
  workspace)
    if [ -f "$MX_CMUX_FIXTURE/require-lifecycle-lock" ]; then
      lock=$(cat "$MX_CMUX_FIXTURE/require-lifecycle-lock")
      if [ -e "$MX_CMUX_FIXTURE/transaction-path" ] && [ -d "$(cat "$MX_CMUX_FIXTURE/transaction-path")" ] && [ -L "$lock" ]; then
        : >"$MX_CMUX_FIXTURE/verified-lifecycle-lock"
        if [ -f "$MX_CMUX_FIXTURE/live-at-barrier" ]; then
          printf '{"workspaces":[{"id":"11111111-1111-4111-8111-111111111111","title":"%s"}]}' "$(cat "$MX_CMUX_FIXTURE/expected-title")"
          exit 0
        fi
      fi
    fi
    if [ -f "$MX_CMUX_FIXTURE/live-at-barrier" ]; then
      echo '{"workspaces":[]}'
      exit 0
    fi
    [ ! -f "$MX_CMUX_FIXTURE/fail-inventory" ] || exit 99
    if [ -f "$MX_CMUX_FIXTURE/live-at-probe" ]; then
      count=0
      [ ! -f "$MX_CMUX_FIXTURE/probe-count" ] || count=$(cat "$MX_CMUX_FIXTURE/probe-count")
      count=$((count + 1))
      printf '%s' "$count" >"$MX_CMUX_FIXTURE/probe-count"
      if [ "$count" -ge "$(cat "$MX_CMUX_FIXTURE/live-at-probe")" ]; then
        printf '{"workspaces":[{"id":"11111111-1111-4111-8111-111111111111","title":"%s"}]}' "$(cat "$MX_CMUX_FIXTURE/expected-title")"
      else echo '{"workspaces":[]}'; fi
      exit 0
    fi
    if [ -f "$MX_CMUX_FIXTURE/title" ]; then
      printf '{"workspaces":[{"id":"11111111-1111-4111-8111-111111111111","title":"%s"}]}' "$(cat "$MX_CMUX_FIXTURE/title")"
    else echo '{"workspaces":[]}'; fi ;;
  new-workspace)
    shift
    while [ "$#" -gt 0 ]; do
      case "$1" in --name) shift; printf '%s' "$1" >"$MX_CMUX_FIXTURE/title";; esac
      shift
    done ;;
  list-panes) echo '{"panes":[{"selected_surface_id":"22222222-2222-4222-8222-222222222222","surface_ids":["22222222-2222-4222-8222-222222222222"]}]}' ;;
  send)
    for argument do literal=$argument; done
    printf '%s' "$literal" > "$MX_CMUX_FIXTURE/launch-input" ;;
  send-key)
    bash "$MX_CMUX_FIXTURE/inert-terminal-start.sh" "$(cat "$MX_CMUX_FIXTURE/launch-input")" ;;

  close-workspace) rm -f "$MX_CMUX_FIXTURE/title" ;;
  *) exit 99 ;;
esac
SH
chmod +x "$cmux"
mkdir -p "$TMP_ROOT/upgrade-cmux-bin"
ln -s "$cmux" "$TMP_ROOT/upgrade-cmux-bin/cmux"
mkdir -p "$TMP_ROOT/upgrade-cmux-state"
cp "$ROOT/tests/inert-terminal-start.sh" "$TMP_ROOT/upgrade-cmux-state/inert-terminal-start.sh"
export MX_CMUX_BIN="$cmux" MX_CMUX_FIXTURE="$TMP_ROOT/upgrade-cmux-state"
export PATH="$TMP_ROOT/upgrade-cmux-bin:$PATH"
upgrade_codex="$TMP_ROOT/upgrade-codex"
printf '#!/bin/sh\nexit 0\n' >"$upgrade_codex"
chmod +x "$upgrade_codex"
export MX_REAL_CODEX="$upgrade_codex"
export MX_HOME="$install/data/home" MX_ROOT_OVERRIDE="$install/data/runtime"
export MX_HEADROOM_SKIP_QUEUE=1 MX_HEADROOM_API_CAPACITY=8 MX_HEADROOM_IN_USE=0
mkdir -p "$install/data/home/data/upgrade-worker"
printf 'Inspect this upgrade fixture and leave its work unfinished.\n' \
  >"$install/data/home/data/upgrade-worker/brief.md"
"$install/bin/multplx" spawn upgrade-worker "$worker_project" --backend cmux --harness codex \
  >"$TMP_ROOT/upgrade-worker-spawn.out" || fail 'installed typed spawn did not create upgrade fixture'
worker_meta="$install/data/home/state/upgrade-worker.meta"
worker_report="$install/data/home/state/upgrade-worker.status"
worker_attempt=$(sed -n 's/^canonical_model=//p' "$worker_meta" | jq -r '.attempt.id')
worker_generation=$(sed -n 's/^canonical_model=//p' "$worker_meta" | jq -r '.attempt.generation')
worker_revision=$(sed -n 's/^canonical_model=//p' "$worker_meta" | jq -r '.attempt.brief_revision')
# Read the shipped guidance without a crates/ source tree, and submit its actual
# example through the installed owner using the isolated accepted task above.
python3 - "$install" "$TMP_ROOT" <<'PY_EVIDENCE'
import copy, json, os, pathlib, re, subprocess, sys
install, temporary = map(pathlib.Path, sys.argv[1:])
runtime = install / 'data/runtime'
assert not (runtime / 'crates').exists()
guide = runtime / 'docs/delivery.md'
model_guide = (runtime / 'docs/subagent-model.md').read_text()
skill = (runtime / '.agents/skills/task-delivery/SKILL.md').read_text()
assert 'delivery.md#delivery-evidence-request' in model_guide
assert 'delivery.md#delivery-evidence-request' in skill
assert '../crates/' not in model_guide.split('## Delivery evidence and human review', 1)[1].split('\n## ', 1)[0]
text = guide.read_text().split('### Delivery evidence request', 1)[1]
sample = json.loads(re.search(r'```json\n(.*?)\n```', text, re.S)[1])
mx = install / 'bin/mx'
task = 'upgrade-worker'
state = install / 'data/home/state'
request_path = temporary / 'installed-evidence.json'
env = dict(os.environ, MX_STATE_OVERRIDE=str(state))
def run(*args, success=True):
    result = subprocess.run([str(mx), 'task-model', *args], env=env,
                            capture_output=True, text=True, timeout=20)
    assert (result.returncode == 0) == success, result
    return result.stdout if success else result.stderr
def inspect():
    return json.loads(run('inspect', task, '--compact'))
def submit(value, success=True):
    request_path.write_text(json.dumps(value))
    return run('evidence', task, '--request-file', str(request_path), success=success)
binding = inspect()
checkout = binding['allocation']['path']
commit = subprocess.check_output(['git', '-C', checkout, 'rev-parse', 'HEAD'], text=True).strip()
sample.update(evidence_id='installed-guide-1', attempt_id=binding['handle']['attempt']['id'],
              attempt_generation=binding['handle']['attempt']['generation'],
              brief_revision=binding['accepted_brief_revision'], commit=commit,
              expected_current_commit=binding['expected_current_commit'],
              observed_at='2026-10-20T20:00:00Z')
sample['checks'][0].update(name='Fixture HEAD', summary='git rev-parse HEAD matched fixture commit')
assert json.loads(submit(sample))['commit'] == commit
meta = state / (task + '.meta')
accepted = meta.read_bytes()
# Closed schema, required enum fields, and no-mutation rejection.
for mutate in [lambda x: x.update(unknown=True),
               lambda x: x['checks'][0].update(unknown=True),
               lambda x: x['checks'][0].pop('outcome'),
               lambda x: x.pop('mark_current'),
               lambda x: x.pop('commit'),
               lambda x: x['checks'][0].update(outcome='success')]:
    invalid = copy.deepcopy(sample)
    invalid['evidence_id'] = 'invalid-guide'
    mutate(invalid)
    submit(invalid, success=False)
    assert meta.read_bytes() == accepted
stale = copy.deepcopy(sample)
stale.update(evidence_id='installed-guide-2', expected_current_commit=None)
error = submit(stale, success=False)
assert 'expected_current_commit=null' in error and commit in error, error
assert 'mx task-model inspect upgrade-worker --compact' in error, error
assert meta.read_bytes() == accepted
# Canonical refresh works; nullable and non-null review/artifact variants and
# every documented check/review outcome remain accepted by the runtime owner.
for index, outcome in enumerate(['passed', 'failed', 'not-run', 'unknown']):
    fresh = copy.deepcopy(sample)
    fresh.update(evidence_id=f'installed-guide-refresh-{index}',
                 expected_current_commit=inspect()['expected_current_commit'])
    fresh['checks'][0]['outcome'] = outcome
    fresh['checks'][0]['artifact'] = str(guide)
    fresh['review'] = dict(outcome=['passed', 'findings', 'not-run', 'not-run'][index],
                           summary='Deterministic installed guidance fixture', artifact=None)
    submit(fresh)
optional = copy.deepcopy(sample)
optional.update(evidence_id='installed-guide-omitted-optionals',
                expected_current_commit=inspect()['expected_current_commit'])
for field in ['review', 'pr_url']:
    optional.pop(field)
optional['checks'][0].pop('artifact')
submit(optional)
assert json.loads(run('inspect', task))['delivery']['history'][0]['evidence_id'] == 'installed-guide-1'
PY_EVIDENCE
pass 'installed closed evidence guidance validates with canonical CAS recovery and immutable history'
cp "$MX_CMUX_FIXTURE/title" "$MX_CMUX_FIXTURE/expected-title"
MX_MULTICALL_EXPLICIT=1 MX_TASK_ID=upgrade-worker MX_ATTEMPT_ID="$worker_attempt" \
  MX_ATTEMPT_GENERATION="$worker_generation" MX_BRIEF_REVISION="$worker_revision" \
  "$install/bin/multplx" supervision mx-report --id upgrade-worker --state working \
    --message 'unfinished work retained for upgrade test' --message-id upgrade-progress \
    >/dev/null || fail 'typed task report did not record current progress'
sed -n 's/^canonical_model=//p' "$worker_meta" \
  | jq -e '(.schedule.state | ascii_downcase) != "completed"' >/dev/null \
  || fail 'worker fixture incorrectly claims task completion'
cp "$worker_meta" "$TMP_ROOT/worker-meta.before"
cp "$worker_report" "$TMP_ROOT/worker-report.before"
cp "$install/data/home/state/.spawn-actions/upgrade-worker.json" "$TMP_ROOT/worker-receipt.before"
worker_worktree=$(jq -r '.binding.allocation.path' "$install/data/home/state/.spawn-actions/upgrade-worker.json")
worker_allocation=$(jq -r '.binding.allocation.allocation_id' "$install/data/home/state/.spawn-actions/upgrade-worker.json")
worker_lease=$(jq -r '.binding.allocation.lease_id' "$install/data/home/state/.spawn-actions/upgrade-worker.json")
worker_lease_record=$(find "$TMP_ROOT" -type f -path '*/records/*.json' \
  -exec grep -l -F "$worker_allocation" {} + | head -n 1)
[ -n "$worker_lease_record" ] || fail 'could not locate the canonical allocation lease record'
cp "$worker_lease_record" "$TMP_ROOT/worker-lease.before"
worker_commit=$(git -C "$worker_project" rev-parse HEAD)
worker_worktrees=$(git -C "$worker_project" worktree list --porcelain)

# Same valid metadata must refuse while live and when inventory is unknown.
if "$package/bin/mx" launcher-install --upgrade --package "$package" \
    --bin-dir "$install/bin" --config-dir "$install/config" --data-dir "$install/data" \
    >"$TMP_ROOT/live-worker-upgrade.out" 2>"$TMP_ROOT/live-worker-upgrade.err"; then
  fail 'package upgrade accepted a live endpoint for valid current metadata'
fi
[ -f "$MX_CMUX_FIXTURE/title" ] || fail 'live endpoint fixture was not present'
assert_grep 'recorded task user' "$TMP_ROOT/live-worker-upgrade.err" \
  'live endpoint refusal did not identify retained runtime use'
: >"$MX_CMUX_FIXTURE/fail-inventory"
if "$package/bin/mx" launcher-install --upgrade --package "$package" \
    --bin-dir "$install/bin" --config-dir "$install/config" --data-dir "$install/data" \
    >"$TMP_ROOT/unknown-worker-upgrade.out" 2>"$TMP_ROOT/unknown-worker-upgrade.err"; then
  fail 'package upgrade accepted unknown endpoint inventory for valid current metadata'
fi
assert_grep 'cannot verify recorded task endpoint' "$TMP_ROOT/unknown-worker-upgrade.err" \
  'unknown inventory refusal did not report an inconclusive endpoint probe'
rm "$MX_CMUX_FIXTURE/fail-inventory"
# Become live only at the transaction-barrier probe, after the ordinary
# installer preflights and child-lock discovery observed authoritative absence.
printf '%s' "$install/data/home/state/.teardown.upgrade-worker.lock" >"$MX_CMUX_FIXTURE/require-lifecycle-lock"
printf '%s' "$install/config/.launcher-install.transaction" >"$MX_CMUX_FIXTURE/transaction-path"
: >"$MX_CMUX_FIXTURE/live-at-barrier"
rm -f "$MX_CMUX_FIXTURE/probe-count"
before_asset_generation=$(cat "$install/config/package-SHA256SUMS")
if "$package/bin/mx" launcher-install --upgrade --package "$package" \
    --bin-dir "$install/bin" --config-dir "$install/config" --data-dir "$install/data" \
    >"$TMP_ROOT/race-worker-upgrade.out" 2>"$TMP_ROOT/race-worker-upgrade.err"; then
  fail 'package upgrade did not recheck endpoint presence under its launch barrier'
fi
assert_grep 'recorded task user' "$TMP_ROOT/race-worker-upgrade.err" \
  "transaction-time live endpoint refusal did not identify retained runtime use: $(cat "$TMP_ROOT/race-worker-upgrade.err")"
[ "$(cat "$install/config/package-SHA256SUMS")" = "$before_asset_generation" ] \
  || fail 'transaction-time live endpoint changed installed assets'
[ -f "$MX_CMUX_FIXTURE/verified-lifecycle-lock" ] || fail 'transaction probe did not hold the actual spawn lifecycle lock'
rm "$MX_CMUX_FIXTURE/live-at-barrier" "$MX_CMUX_FIXTURE/require-lifecycle-lock" "$MX_CMUX_FIXTURE/transaction-path" "$MX_CMUX_FIXTURE/verified-lifecycle-lock"
"$cmux" close-workspace

# Canonical variants retain all task bindings while exercising ownership refusals.
cp "$worker_meta" "$TMP_ROOT/worker-meta.canonical"
for refusal in persistent coordinator foreign-owner; do
  if [ "$refusal" = persistent ]; then
    sed -n 's/^canonical_model=//p' "$worker_meta" | jq -c '.persistent=true | .private_home=true' >"$TMP_ROOT/model.json"
  elif [ "$refusal" = foreign-owner ]; then
    sed -n 's/^canonical_model=//p' "$worker_meta" | jq -c '.owner_home="/foreign/owner"' >"$TMP_ROOT/model.json"
  else
    sed -n 's/^canonical_model=//p' "$worker_meta" | jq -c '.artifact="coordination" | .owning_coordinator="coordinator-fixture"' >"$TMP_ROOT/model.json"
  fi
  awk 'BEGIN{done=0} /^canonical_model=/ && !done {next} /^kind=/ {next} {print} END{}' "$TMP_ROOT/worker-meta.canonical" >"$worker_meta"
  printf 'kind=%s\ncanonical_model=%s\n' "$([ "$refusal" = persistent ] && echo daemon || echo delivery)" "$(cat "$TMP_ROOT/model.json")" >>"$worker_meta"
  if "$package/bin/mx" launcher-install --upgrade --package "$package" \
      --bin-dir "$install/bin" --config-dir "$install/config" --data-dir "$install/data" \
      >"$TMP_ROOT/$refusal-canonical.out" 2>"$TMP_ROOT/$refusal-canonical.err"; then
    fail "package upgrade accepted canonical $refusal worker metadata"
  fi
done
cp "$TMP_ROOT/worker-meta.canonical" "$worker_meta"

printf 'state sentinel\n' >"$install/data/home/data/private-state"

# Uncertain metadata must fail closed before any installed bytes change.
for refusal in malformed oversized linked; do
  case "$refusal" in
    malformed) printf 'not canonical metadata\n' >"$install/data/home/state/uncertain.meta" ;;
    oversized) head -c 4194305 /dev/zero >"$install/data/home/state/uncertain.meta" ;;
    linked)
      printf 'kind=actor\n' >"$TMP_ROOT/linked.meta"
      ln -s "$TMP_ROOT/linked.meta" "$install/data/home/state/uncertain.meta"
      ;;
  esac
  before=$(cat "$install/config/package-SHA256SUMS")
  if "$package/bin/mx" launcher-install --upgrade --package "$package" \
      --bin-dir "$install/bin" --config-dir "$install/config" \
      --data-dir "$install/data" >"$TMP_ROOT/$refusal.out" 2>"$TMP_ROOT/$refusal.err"; then
    fail "package upgrade accepted $refusal worker metadata"
  fi
  [ "$(cat "$install/config/package-SHA256SUMS")" = "$before" ] \
    || fail "package upgrade changed the installed generation after $refusal metadata"
  rm "$install/data/home/state/uncertain.meta"
done
pass 'package upgrade refuses malformed, oversized, and linked worker metadata without changing the generation'

for refusal in persistent coordinator; do
  if [ "$refusal" = persistent ]; then
    printf 'kind=actor\npersistent=true\n' >"$install/data/home/state/uncertain.meta"
  else
    printf 'kind=coordinator\n' >"$install/data/home/state/uncertain.meta"
  fi
  if "$package/bin/mx" launcher-install --upgrade --package "$package" \
      --bin-dir "$install/bin" --config-dir "$install/config" \
      --data-dir "$install/data" >"$TMP_ROOT/$refusal.out" 2>"$TMP_ROOT/$refusal.err"; then
    fail "package upgrade accepted $refusal runtime user"
  fi
  rm "$install/data/home/state/uncertain.meta"
done
pass 'package upgrade refuses persistent, coordinator, and foreign-owner runtime users'

printf 'state sentinel\n' >"$install/data/home/data/private-state"
upgrade_package="$TMP_ROOT/upgrade-package"
cp -R "$package" "$upgrade_package"
printf '\npackage upgrade sentinel\n' >>"$upgrade_package/runtime/docs/README.md"
if command -v shasum >/dev/null 2>&1; then
  upgrade_digest=$(shasum -a 256 "$upgrade_package/runtime/docs/README.md" | awk '{print $1}')
else
  upgrade_digest=$(sha256sum "$upgrade_package/runtime/docs/README.md" | awk '{print $1}')
fi
awk -F '\t' -v OFS='\t' -v digest="$upgrade_digest" '
  $3 == "runtime/docs/README.md" { $1 = digest }
  { print }
' "$upgrade_package/SHA256SUMS" >"$upgrade_package/SHA256SUMS.next"
mv "$upgrade_package/SHA256SUMS.next" "$upgrade_package/SHA256SUMS"
if MX_LAUNCHER_INSTALL_CRASH_AFTER=asset-0000 \
    "$upgrade_package/bin/mx" launcher-install --upgrade --package "$upgrade_package" \
      --bin-dir "$install/bin" --config-dir "$install/config" \
      --data-dir "$install/data" >/dev/null 2>&1; then
  fail 'injected package upgrade crash returned success'
else
  status=$?
fi
expect_code 97 "$status" 'interrupted package upgrade'
if MX_MULTICALL_EXPLICIT=1 "$install/bin/multplx" spawn pending-upgrade-child "$worker_project" \
    --backend cmux --harness codex >"$TMP_ROOT/pending-spawn.out" 2>"$TMP_ROOT/pending-spawn.err"; then
  fail 'direct multicall spawn ignored pending package generation'
fi
assert_grep 'installation transaction is pending' "$TMP_ROOT/pending-spawn.err" 'direct spawn omitted generation refusal'
[ ! -e "$install/data/home/state/pending-upgrade-child.meta" ] || fail 'pending-generation spawn published child metadata'

if "$install/bin/multplx" paths >"$TMP_ROOT/pending-launch.out" \
    2>"$TMP_ROOT/pending-launch.err"; then
  fail 'launcher entered a runtime with a pending package generation'
fi
assert_grep 'installation transaction is pending' "$TMP_ROOT/pending-launch.err" \
  "launcher did not explain pending package recovery: $(cat "$TMP_ROOT/pending-launch.err")"
if PATH="$fakebin:$runtime_path" MX_REAL_CODEX="$fakebin/codex" \
    MX_LAUNCH_BIN_PATH="$install/bin/multplx" \
    MX_ROOT_OVERRIDE="$install/data/runtime" MX_HOME="$install/data/home" \
    env -u MX_LAUNCH_VALIDATED \
    "$install/data/runtime/bin/mx-launch-harness.sh" codex --version \
    >"$TMP_ROOT/pending-adapter.out" 2>"$TMP_ROOT/pending-adapter.err"; then
  fail 'direct packaged harness adapter entered a pending generation'
fi
assert_grep 'installation transaction is pending' "$TMP_ROOT/pending-adapter.err" \
  'backend launch did not recheck the transaction after startup exclusion'
"$upgrade_package/bin/mx" launcher-install --upgrade --package "$upgrade_package" \
  --bin-dir "$install/bin" --config-dir "$install/config" \
  --data-dir "$install/data" >/dev/null \
  || fail 'package upgrade did not recover its interrupted generation'
cmp -s "$TMP_ROOT/worker-meta.before" "$worker_meta" \
  || fail 'upgrade changed canonical task metadata'
cmp -s "$TMP_ROOT/worker-report.before" "$worker_report" \
  || fail 'upgrade changed the task report'
cmp -s "$TMP_ROOT/worker-receipt.before" "$install/data/home/state/.spawn-actions/upgrade-worker.json" \
  || fail 'upgrade changed the spawn receipt or allocation lease binding'
cmp -s "$TMP_ROOT/worker-lease.before" "$worker_lease_record" \
  || fail 'upgrade changed the allocation lease record bytes'
[ "$(git -C "$worker_project" rev-parse HEAD)" = "$worker_commit" ] \
  || fail 'upgrade changed the worker project commit'
[ "$(git -C "$worker_project" worktree list --porcelain)" = "$worker_worktrees" ] \
  || fail 'upgrade changed the allocated worktree'
[ -d "$worker_worktree" ] && [ -n "$worker_lease" ] \
  || fail 'upgrade lost the retained worktree or allocation lease'
[ "$(cat "$install/config/package-SHA256SUMS")" != "$(cat "$package/SHA256SUMS")" ] \
  || fail 'positive upgrade did not publish a changed installer generation'
[ "$(cat "$install/data/home/data/private-state")" = 'state sentinel' ] \
  || fail 'package upgrade changed operational state'
assert_grep 'package upgrade sentinel' "$install/data/runtime/docs/README.md" \
  'package upgrade did not publish the matching asset generation'
pass 'stopped unfinished worker survives a changed package generation byte-for-byte; interrupted upgrade recovers'

if "$package/bin/mx" launcher-install --uninstall \
    --bin-dir "$install/bin" --config-dir "$install/config" --data-dir "$install/data" \
    >"$TMP_ROOT/stopped-worker-uninstall.out" 2>"$TMP_ROOT/stopped-worker-uninstall.err"; then
  fail 'uninstall accepted a stopped unfinished worker'
fi
assert_grep 'recorded task user' "$TMP_ROOT/stopped-worker-uninstall.err" \
  'uninstall did not remain strict for a stopped unfinished worker'
git -C "$worker_project" worktree remove --force "$worker_worktree"
git -C "$worker_project" worktree prune
rm -f "$worker_meta" "$worker_report" "$install/data/home/state/.spawn-actions/upgrade-worker.json"

# A standing implementer uses a real seeded lease and canonical spawn record.
# Its incomplete work and private child routes survive upgrade without retirement.
standing=standing-upgrade
. "$ROOT/tests/daemon-helpers.sh"
standing_tmux_bin=$(make_fake_tmux "$TMP_ROOT/standing-tmux")
export MX_FAKE_TMUX_LOG="$TMP_ROOT/standing-tmux/tmux.log" MX_FAKE_TMUX_CAPTURE="$TMP_ROOT/standing-tmux/pane.txt"
export MX_TEST_INERT_PID_LOG="$TMP_ROOT/standing-tmux/inert-pids"
export PATH="$standing_tmux_bin:$PATH"
python3 - "$standing_tmux_bin/tmux" <<'PY'
from pathlib import Path
import sys
p = Path(sys.argv[1])
s = p.read_text().replace('  list-windows)\n', '''  list-windows)
    [ ! -f "$MX_CMUX_FIXTURE/fail-inventory" ] || exit 99
    if [ -f "$MX_CMUX_FIXTURE/standing-live" ]; then
      printf '%s\\n' 'mx-standing-upgrade'
      exit 0
    fi
''')
p.write_text(s)
PY
mkdir -p "$install/data/home/data/$standing"
printf 'Retain this standing upgrade fixture and its unfinished work.\n' >"$install/data/home/data/$standing/brief.md"
MX_MULTICALL_EXPLICIT=1 MX_DAEMON_CHARTER='Standing upgrade fixture' MX_DAEMON_SCOPE='Retain the isolated upgrade fixture' "$install/bin/multplx" home-seed "$standing" - "$worker_project" \
  >"$TMP_ROOT/standing-seed.out" || fail 'standing home seed failed'
"$install/bin/multplx" spawn "$standing" --persistent --role implementer --output implementation \
  --project "$worker_project" --base "$worker_commit" --backend tmux --harness codex \
  >"$TMP_ROOT/standing-spawn.out" || fail 'canonical standing implementer spawn failed'
standing_meta="$install/data/home/state/$standing.meta"
standing_home=$(sed -n 's/^canonical_model=//p' "$standing_meta" | jq -r '.persistent_home')
standing_worktree=$(sed -n 's/^canonical_model=//p' "$standing_meta" | jq -r '.allocation.path')
printf 'dirty standing work\n' >"$standing_worktree/retained-untracked"
cp "$standing_meta" "$TMP_ROOT/standing-meta.before"
cp "$install/data/home/data/.home-allocation-$standing.json" "$TMP_ROOT/standing-lease.before"
printf 'private pending work\n' >"$standing_home/data/retained-private"

upgrade_standing() {
  env -u MX_HOME -u MX_ROOT_OVERRIDE -u MX_STATE_OVERRIDE -u MX_CONFIG_OVERRIDE \
    -u MX_DATA_OVERRIDE -u MX_PROJECTS_OVERRIDE "$package/bin/mx" launcher-install --upgrade --package "$package" \
    --bin-dir "$install/bin" --config-dir "$install/config" --data-dir "$install/data" "$@"
}
# Consent flags cannot override an active standing endpoint.
: >"$MX_CMUX_FIXTURE/standing-live"
if upgrade_standing --allow-stopped-agents >"$TMP_ROOT/standing-live.out" 2>"$TMP_ROOT/standing-live.err"; then
  fail 'standing consent overrode a live endpoint'
fi
grep -q 'live.*endpoint' "$TMP_ROOT/standing-live.err" \
  || fail "standing live refusal was not actionable: $(cat "$TMP_ROOT/standing-live.err")"
rm "$MX_CMUX_FIXTURE/standing-live"
# The fixture harness intentionally stays alive for two seconds. Finish that
# exact startup before testing other stopped-home blockers.
while IFS= read -r inert_pid; do
  for tick in $(seq 1 50); do
    if ! kill -0 "$inert_pid" 2>/dev/null; then break; fi
    sleep 0.1
  done
  if kill -0 "$inert_pid" 2>/dev/null; then fail 'standing inert fixture did not stop'; fi
done <"$MX_TEST_INERT_PID_LOG"
# An in-flight spawn for a new child ID has a lifecycle owner before metadata.
mkdir "$standing_home/state/.teardown.new-child.lock"
printf '%s\n' "$$" >"$standing_home/state/.teardown.new-child.lock/pid"
if upgrade_standing --allow-stopped-agents >"$TMP_ROOT/standing-inflight.out" 2>"$TMP_ROOT/standing-inflight.err"; then
  fail 'standing consent ignored in-flight new child spawn'
fi
grep -q 'lifecycle lock.*new-child' "$TMP_ROOT/standing-inflight.err" \
  || fail "in-flight child refusal omitted exact lock: $(cat "$TMP_ROOT/standing-inflight.err")"
rm "$standing_home/state/.teardown.new-child.lock/pid"
rmdir "$standing_home/state/.teardown.new-child.lock"
if upgrade_standing </dev/null >"$TMP_ROOT/standing-noninteractive.out" 2>"$TMP_ROOT/standing-noninteractive.err"; then
  fail 'noninteractive standing upgrade omitted explicit consent'
fi
assert_grep 'allow-stopped-agents' "$TMP_ROOT/standing-noninteractive.err" 'standing refusal omitted consent guidance'
for answer in n EOF; do
  if output=$(run_tty_confirmation "$answer" "$package/bin/mx" launcher-install --upgrade --package "$package" \
      --bin-dir "$install/bin" --config-dir "$install/config" --data-dir "$install/data" 2>&1); then
    fail "standing upgrade accepted default-No answer $answer"
  fi
  assert_contains "$output" 'upgrade cancelled' 'standing negative response did not cancel'
  cmp -s "$TMP_ROOT/standing-meta.before" "$standing_meta" || fail 'refusal changed standing history'
done
# Follow only canonical child routes; even an unreadable child record blocks.
printf 'uncertain child\n' >"$standing_home/state/uncertain-child.meta"
if upgrade_standing --allow-stopped-agents >"$TMP_ROOT/standing-child.out" 2>"$TMP_ROOT/standing-child.err"; then
  fail 'standing consent ignored uncertain recorded child'
fi
assert_grep 'uncertain-child.meta' "$TMP_ROOT/standing-child.err" 'child refusal omitted exact artifact'
rm "$standing_home/state/uncertain-child.meta"
# An orphan launch receipt can retain an independent endpoint without metadata.
mkdir -p "$standing_home/state/.spawn-actions"
printf '{}\n' >"$standing_home/state/.spawn-actions/orphan.json"
if upgrade_standing --allow-stopped-agents >"$TMP_ROOT/standing-orphan.out" 2>"$TMP_ROOT/standing-orphan.err"; then
  fail 'standing consent ignored uncertain orphan launch receipt'
fi
grep -q 'orphan.json.*reconcile this exact launch' "$TMP_ROOT/standing-orphan.err" \
  || fail "orphan launch refusal omitted its receipt: $(cat "$TMP_ROOT/standing-orphan.err")"
rm "$standing_home/state/.spawn-actions/orphan.json"
# Unknown inventory and changed lease remain fail-closed after consent.
: >"$MX_CMUX_FIXTURE/fail-inventory"
if upgrade_standing --allow-stopped-agents >"$TMP_ROOT/standing-unknown.out" 2>"$TMP_ROOT/standing-unknown.err"; then
  fail 'standing consent overrode uncertain inventory'
fi
rm "$MX_CMUX_FIXTURE/fail-inventory"
jq '.binding.generation += 1' "$TMP_ROOT/standing-lease.before" >"$install/data/home/data/.home-allocation-$standing.json"
if upgrade_standing --allow-stopped-agents >"$TMP_ROOT/standing-lease.out" 2>"$TMP_ROOT/standing-lease.err"; then
  fail 'standing consent accepted changed owned home lease'
fi
cp "$TMP_ROOT/standing-lease.before" "$install/data/home/data/.home-allocation-$standing.json"
# An abandoned generation-2 Reserved receipt uses an unrelated request name.
# Keep its exact owner retry boundary across negative consent and repeat upgrades.
python3 - "$install/data/home" "$standing" <<'PY_FIXTURE'
from pathlib import Path
import copy,json,sys
home=Path(sys.argv[1]); task=sys.argv[2]; state=home/'state'
current=json.loads(next(l.split('=',1)[1] for l in (state/(task+'.meta')).read_text().splitlines() if l.startswith('canonical_model=')))
reserved=copy.deepcopy(current)
reserved['retained_executions'].append({'attempt':copy.deepcopy(current['attempt']),'runtime':copy.deepcopy(current['runtime']),'allocation':copy.deepcopy(current['allocation'])})
reserved['prior_attempts'].append(copy.deepcopy(current['attempt']))
reserved['attempt']={'id':'attempt-upgrade-reserved-fixture','generation':current['attempt']['generation']+1,'brief_revision':current['accepted_brief_revision']}
reserved['runtime']['endpoint']=None;reserved['runtime']['session_id']=None;reserved['allocation']=None
reserved['delivery']['current_commit']=None;reserved['schedule']['state']='runnable';reserved['schedule']['waiting_condition']=None
request='custom-upgrade-successor'
(state/('.spawn-'+task+'.intent')).write_text(json.dumps(reserved))
(state/('.spawn-'+task+'.operation')).write_text(json.dumps({'expected_attempt':current['attempt']['id'],'backend':'tmux','request_id':None}))
(state/'.spawn-actions'/(request+'.json')).write_text(json.dumps({'version':1,'request_id':request,'task_id':task,'binding':reserved,'backend':'tmux','worktree':None,'endpoint':None,'stage':'reserved','detail':None}))
admission=json.loads((state/'.admissions'/(task+'.json')).read_text())
admission.update(request_id=request,attempt_id=reserved['attempt']['id'],state='reserved',endpoint=None,allocation_id=None,owner={'pid':999999999,'marker':'fixture-absent-creator'})
(state/'.admissions'/(request+'.json')).write_text(json.dumps(admission))
PY_FIXTURE
reservation_receipt="$install/data/home/state/.spawn-actions/custom-upgrade-successor.json"
cp "$reservation_receipt" "$TMP_ROOT/reservation.before"
for answer in n EOF; do
  if output=$(run_tty_confirmation "$answer" env -u MX_HOME -u MX_ROOT_OVERRIDE -u MX_STATE_OVERRIDE -u MX_CONFIG_OVERRIDE "$package/bin/mx" launcher-install --upgrade --package "$package" \
      --bin-dir "$install/bin" --config-dir "$install/config" --data-dir "$install/data" 2>&1); then fail 'inert reservation accepted negative consent'; fi
  assert_contains "$output" 'unsubmitted successor standing-upgrade' 'reserved receipt blocked before preview'
  assert_contains "$output" '[y/N]' 'reserved successor did not reach confirmation'
  cmp -s "$TMP_ROOT/reservation.before" "$reservation_receipt" || fail 'negative consent altered reserved receipt'
done
for mutate in submitted endpoint creator foreign operation; do
  cp "$reservation_receipt" "$TMP_ROOT/reservation.restore"
  cp "$install/data/home/state/.admissions/custom-upgrade-successor.json" "$TMP_ROOT/admission.restore"
  cp "$install/data/home/state/.spawn-$standing.operation" "$TMP_ROOT/operation.restore"
  python3 - "$install/data/home/state" "$mutate" "$$" <<'PY_NEGATIVE'
from pathlib import Path
import json,sys,subprocess
state=Path(sys.argv[1]); mode=sys.argv[2]
path=state/'.spawn-actions/custom-upgrade-successor.json'
a=json.loads(path.read_text())
if mode=='submitted':a['stage']='submitted'
if mode=='endpoint':a['endpoint']='broker:uncertain'
if mode=='foreign':a['binding']['owner_home']='/foreign'
path.write_text(json.dumps(a))
if mode=='creator':
 p=state/'.admissions/custom-upgrade-successor.json';a=json.loads(p.read_text());pid=int(sys.argv[3])
 if sys.platform=='linux':
  proc=Path('/proc')/str(pid);start=proc.joinpath('stat').read_text().rsplit(')',1)[1].split()[19];marker='linux-starttime='+start+' cmdline-hex='+proc.joinpath('cmdline').read_bytes().hex()
 else:marker=subprocess.check_output(['ps','-p',str(pid),'-o','lstart=','-o','command=']).decode().lstrip().rstrip('\n')
 a['owner']={'pid':pid,'marker':marker};p.write_text(json.dumps(a))
if mode=='operation':
 p=state/'.spawn-standing-upgrade.operation';a=json.loads(p.read_text());a['expected_attempt']='foreign-attempt';p.write_text(json.dumps(a))
PY_NEGATIVE
  if upgrade_standing --allow-stopped-agents >/dev/null 2>"$TMP_ROOT/reservation-negative.err"; then fail "reservation accepted $mutate"; fi
  cp "$TMP_ROOT/reservation.restore" "$reservation_receipt"
  cp "$TMP_ROOT/admission.restore" "$install/data/home/state/.admissions/custom-upgrade-successor.json"
  cp "$TMP_ROOT/operation.restore" "$install/data/home/state/.spawn-$standing.operation"
done
upgrade_standing --allow-stopped-agents >/dev/null || fail 'exact inert reserved successor refused upgrade'
upgrade_standing --allow-stopped-agents >/dev/null || fail 'repeat upgrade refused retained successor'
cmp -s "$TMP_ROOT/reservation.before" "$reservation_receipt" || fail 'upgrade altered reserved receipt'
cmp -s "$TMP_ROOT/standing-meta.before" "$standing_meta" || fail 'reservation upgrade altered predecessor'
rm "$reservation_receipt" "$install/data/home/state/.spawn-$standing.intent" "$install/data/home/state/.spawn-$standing.operation" "$install/data/home/state/.admissions/custom-upgrade-successor.json"
pass 'custom-ID Reserved successor reaches default-No consent, is preserved across upgrades, and uncertain bindings refuse'

# Aggregate a stale launcher and stopped standing worker into one prompt.
printf '{"schema":"mx-workspace-launch.v1","owner":{"pid":%s,"started":"retired-lifetime"}}\n' \
  "$$" >"$install/data/home/state/workspace-launch.json"
if output=$(run_tty_confirmation y env -u MX_HOME -u MX_ROOT_OVERRIDE -u MX_STATE_OVERRIDE -u MX_CONFIG_OVERRIDE "$package/bin/mx" launcher-install --upgrade --package "$package" \
    --bin-dir "$install/bin" --config-dir "$install/config" --data-dir "$install/data" 2>&1); then :
else fail "standing interactive upgrade failed: $output"; fi
assert_contains "$output" 'stopped retained task/launch' 'standing confirmation omitted its identity'
[ "$(printf '%s' "$output" | python3 -c 'import sys; print(sys.stdin.read().count("[y/N]"))')" = 1 ] \
  || fail "standing plus stale launch did not contain exactly one confirmation: $output"
[ ! -e "$install/data/home/state/workspace-launch.json" ] || fail 'standing upgrade retained approved stale launch'
upgrade_standing --allow-stopped-agents >/dev/null || fail 'repeat standing upgrade failed'
cmp -s "$TMP_ROOT/standing-meta.before" "$standing_meta" || fail 'standing upgrade changed task history'
cmp -s "$TMP_ROOT/standing-lease.before" "$install/data/home/data/.home-allocation-$standing.json" \
  || fail 'standing upgrade changed home lease'
[ "$(cat "$standing_home/data/retained-private")" = 'private pending work' ] || fail 'standing upgrade lost private work'
[ "$(cat "$standing_worktree/retained-untracked")" = 'dirty standing work' ] || fail 'standing upgrade lost dirty worktree'
if "$package/bin/mx" launcher-install --uninstall --bin-dir "$install/bin" \
    --config-dir "$install/config" --data-dir "$install/data" >/dev/null 2>&1; then
  fail 'uninstall accepted retained standing records'
fi
. "$ROOT/tests/fixtures/upgrade-owned-stop-helpers.sh"
run_upgrade_owned_stop_checks
run_upgrade_private_home_check
run_upgrade_primary_stop_check
pass 'standing upgrades confirm once, preserve unfinished records and dirty work, and refuse uncertain owned child routes'
# Retired ownership is historical evidence. Keep the original launch receipt,
# require fresh endpoint absence, and never recreate or discard its retired home.
retired_home="$TMP_ROOT/retired-standing-home"
mv "$standing_home" "$retired_home"
jq --arg archive "$retired_home" '.state="retired" | .retained_path=$archive' \
  "$TMP_ROOT/standing-lease.before" >"$install/data/home/data/.home-allocation-$standing.json"
rm "$standing_meta"
cp "$install/data/home/state/.spawn-actions/$standing.json" "$TMP_ROOT/retired-action.before"
upgrade_standing --allow-stopped-agents >/dev/null || fail 'matched retired launch history blocked upgrade'
cmp -s "$TMP_ROOT/retired-action.before" "$install/data/home/state/.spawn-actions/$standing.json" \
  || fail 'historical upgrade changed retired launch receipt'
[ "$(cat "$retired_home/data/retained-private")" = 'private pending work' ] || fail 'historical upgrade changed retired home'
run_upgrade_retired_stop_check
jq '.binding.lease_id="foreign-lease"' "$install/data/home/data/.home-allocation-$standing.json" \
  >"$TMP_ROOT/retired-lease.bad"
cp "$TMP_ROOT/retired-lease.bad" "$install/data/home/data/.home-allocation-$standing.json"
if upgrade_standing --allow-stopped-agents >/dev/null 2>&1; then fail 'retired history accepted foreign lease'; fi
pass 'matched retired launch history survives upgrade; changed retirement lease remains refused'

# Fixture cleanup only: production upgrade never removes task/home/allocation records.
git -C "$worker_project" worktree remove --force "$standing_worktree"
rm "$install/data/home/state/.spawn-actions/$standing.json"

if MX_LAUNCHER_INSTALL_FAIL_AFTER=asset-0000 \
    "$package/bin/mx" launcher-install --uninstall \
      --bin-dir "$install/bin" --config-dir "$install/config" \
      --data-dir "$install/data" >/dev/null 2>&1; then
  fail 'injected package uninstall fault returned success'
fi
[ -x "$install/bin/multplx" ] && [ -f "$install/data/runtime/AGENTS.md" ] \
  || fail 'failed package uninstall did not restore the application generation'
[ "$(cat "$install/data/runtime/.multplx-config")" = "$install/config" ] \
  || fail 'failed package uninstall did not restore the runtime binding'
"$package/bin/mx" launcher-install --uninstall \
  --bin-dir "$install/bin" --config-dir "$install/config" \
  --data-dir "$install/data" >/dev/null
[ ! -e "$install/bin/multplx" ] && [ ! -e "$install/data/runtime/AGENTS.md" ] \
  || fail 'package uninstall retained owned application files'
[ ! -e "$install/data/runtime/.multplx-config" ] \
  || fail 'package uninstall retained the runtime binding'
[ "$(cat "$install/data/home/data/private-state")" = 'state sentinel' ] \
  || fail 'package uninstall changed operational state'
[ "$(cat "$project/untracked-sentinel")" = 'borrowed sentinel' ] \
  || fail 'package uninstall changed a borrowed repository'
pass 'package uninstall rolls back faults and preserves state and user repositories'
