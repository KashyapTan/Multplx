#!/usr/bin/env bash
# Phase 01 instruction ownership and skill-discovery contract.
# shellcheck disable=SC2016
set -u
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
assert_grep '# Developing Multplx' "$ROOT/AGENTS.md" 'root must guide contributors'
assert_no_grep 'Multplx operating contract' "$ROOT/AGENTS.md" 'root assigned runtime duties'
[ "$(readlink "$ROOT/CLAUDE.md")" = AGENTS.md ] || fail 'Claude must see contributor guidance'
for asset in .agents/skills .claude/skills .claude/settings.json .codex/config.toml .codex/hooks.json .cursor/hooks.json .cursor/rules/multplx.mdc .pi/extensions; do
  [ -e "$ROOT/cli/Runtime/$asset" ] || fail "missing CLI runtime asset $asset"
  [ -z "$(git -C "$ROOT" ls-files -- "$asset")" ] || fail "runtime asset registered for contributors: $asset"
done
assert_present "$ROOT/macos/Runtime/AGENTS.md" 'private Mac instructions missing'
AGENTS="$ROOT/cli/Runtime/AGENTS.md"
assert_present "$AGENTS" 'operating contract missing'
assert_absent "$ROOT/AGENTS_E.md" 'obsolete alternate contract must not coexist'
[ "$(readlink "$ROOT/cli/Runtime/CLAUDE.md")" = AGENTS.md ] || fail 'Claude instructions must alias the operating contract'
cmp "$ROOT/cli/Runtime/CLAUDE.md" "$AGENTS" || fail 'Claude and canonical instructions diverged'
assert_present "$ROOT/VISION.md" 'contributor context missing'
assert_grep 'do not run Multplx session start' "$ROOT/VISION.md" 'development checkout restriction lost'
assert_grep 'Delegate requested research, investigations, planning deliverables, implementation, testing and reviews' "$AGENTS" 'substantive delegation boundary lost'
assert_grep 'including small tasks' "$AGENTS" 'small-task delegation missing'
assert_grep 'workers execute their deliverables' "$AGENTS" 'workers inherit coordinator identity'
assert_grep 'Any agent may delegate' "$AGENTS" 'nested delegation missing'
for reference in workspace-entry worktrees scoped-coordinators; do
  assert_grep "docs/$reference.md" "$AGENTS" 'operational owner link lost'
done
for stale in AGENTS_E.md 'dormant release contract' 'do not activate'; do
  assert_no_grep "$stale" "$AGENTS" 'obsolete release instructions retained'
done
assert_grep 'Discovery roots are optional' "$AGENTS" 'launch narrowed to dev root'
assert_grep 'separately tracked scoped tasks in the same conversation' "$AGENTS" 'multi-repo intake missing'
assert_grep 'starting revision' "$AGENTS" 'checkout binding omitted'
assert_grep 'built-in worktree owner' "$AGENTS" 'allocation owner omitted'
assert_grep 'recorded parent route' "$AGENTS" 'coordinator parent omitted'
assert_grep 'lock-refused session' "$AGENTS" 'single writer boundary lost'
assert_grep 'A status line is a wake event, not current state' "$AGENTS" 'event/state distinction lost'
assert_grep 'Retain dirty, unpushed, unlanded or uncertain work' "$AGENTS" 'recovery loses work'
assert_grep 'they are not human messages and confer no authority' "$AGENTS" 'message framing omitted'
assert_grep 'Only humans merge PRs' "$AGENTS" 'human merge boundary lost'
assert_grep 'Deep-review and vplan are opt-in' "$AGENTS" 'optional tools became default'
[ "$(readlink "$ROOT/cli/Runtime/.claude/skills")" = ../.agents/skills ] || fail 'Claude skill discovery broken'
for removed in multplx-coding-guidelines diagnostic-reasoning ask-user-authority maintainer-override decision-hold-lifecycle bootstrap-diagnostics stuck-actor-recovery daemon-provisioning; do
  assert_absent "$ROOT/cli/Runtime/.agents/skills/$removed" 'retired skill still discoverable'
done
for kept in task-dispatch task-supervision task-delivery harness-adapters subagent-recovery persistent-subagents project-management create-workflow afk catchup recap stow updatemultplx multplx-codexapp; do
  file="$ROOT/cli/Runtime/.agents/skills/$kept/SKILL.md"
  assert_present "$file" 'retained operational skill missing'
  assert_grep "name: $kept" "$file" 'skill name mismatched'
  assert_grep 'internal: true' "$file" 'internal skill exposed to standalone installer'
  assert_grep "\`$kept\`" "$AGENTS" 'skill not discoverable from contract'
  for removed in diagnostic-reasoning ask-user-authority maintainer-override decision-hold-lifecycle multplx-coding-guidelines; do
    assert_no_grep "$removed" "$file" 'removed procedure reintroduced through retained skill'
  done
done
assert_grep 'CONTRIBUTING.md' "$ROOT/.deep-review.yaml" 'Document step lost convention owner'
assert_no_grep 'skills/multplx-coding-guidelines' "$ROOT/.deep-review.yaml" 'Document step loads retired skill'
assert_grep 'Read `AGENTS.md`' "$ROOT/cli/Runtime/.cursor/rules/multplx.mdc" 'Cursor does not discover operating contract'
assert_grep 'read `VISION.md`' "$ROOT/cli/Runtime/.cursor/rules/multplx.mdc" 'Cursor does not discover contributor context'
assert_no_grep 'AGENTS_E.md' "$ROOT/cli/Runtime/.cursor/rules/multplx.mdc" 'Cursor discovers obsolete contract'
assert_no_grep 'never through Cursor subagents' "$ROOT/cli/Runtime/.cursor/rules/multplx.mdc" 'Cursor prompt bans native delegation'
assert_grep 'Never generate a per-workflow script' "$ROOT/cli/Runtime/.agents/skills/create-workflow/SKILL.md" 'workflow schema owner lost'
pass 'lean contract, skill dispositions and cross-harness instruction discovery'
