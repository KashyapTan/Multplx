# Primary turn-end supervision guard

This is the authoritative current contract for the "no turn ends blind" primary backstop referenced by the [operating contract](../cli/Runtime/AGENTS.md).
The production entry lives behind the Rust supervision dispatcher at `bin/mx-turnend-guard.sh`.
Primary scope lives in `bin/mx-primary-scope-lib.sh`, shared with the native session-start nudge in [`sessionstart-nudge.md`](sessionstart-nudge.md).
Harness hook files only adapt each verified harness's turn-end mechanism to that shared predicate and never choose the legacy implementation implicitly.

Related PreToolUse guards deny unsafe commands before execution rather than detecting a blind turn end afterward.
Their separate owners are [`arm-pretool-check.md`](arm-pretool-check.md), [`cd-guard.md`](cd-guard.md), and [`subagent-guard.md`](subagent-guard.md).
Do not infer this guard's scope, loop safety, or compatibility tradeoffs for those guards.

## Current invariant

`bin/mx-guard.sh` is a pull-based warning that runs only when another supervision command invokes it.
The turn-end guard closes the remaining gap at the primary's own turn boundary.
When work is in flight and no identity-matched watcher has a fresh beacon, the harness integration must either block the turn end or force one bounded follow-up that uses the recovery instruction from the emitted session-start protocol.
The guard remains a backstop; [`watcher-continuity.md`](watcher-continuity.md) owns normal continuity.

## Shared predicate

The guard first calls the shared primary scope.
A persistent-sub-agent home runs its own primary Multplx session, so a genuine `.mx-agent-home` marker (or its validated historical `.mx-daemon-home` alias) includes it whether the home is a linked worktree or plain clone.
The marker must be a regular non-symlink file whose whitespace-stripped first line is a non-empty identifier containing only letters, digits, dots, underscores, and dashes.
An unmarked checkout or invalid marker falls through to the git-dir check.
That check keeps sub-agent linked worktrees inert because their git dir differs from their git common dir.
It also requires `AGENTS.md`, `bin/`, and the effective state directory.
The exact root `AGENTS.md` filename scopes the primary backstop.

For an in-scope primary, the guard counts active work from `state/*.meta`, excluding only a valid schema-2 canonical assignment whose schedule is `completed`.
The exclusion requires an exact task-id match, a recognized assignment role and output, a current accepted attempt identity, and matching canonical compatibility fields.
Legacy, malformed, oversized and unreadable records remain in flight conservatively.
The shell compatibility predicate uses `jq` for this projection and conservatively counts all metadata when `jq` is unavailable.
Completed persistent workers and coordinators remain available without requiring periodic supervision solely because their metadata is retained.
Reopened or otherwise nonterminal work is counted again; unread and unfinished wakes and explicit checks continue to require supervision.
Evidenced assignment completion does not imply parent validation of full delivery; pending result wakes retain the parent reconciliation path.
The default cross-harness mode exits silently when no active work, pending wake or explicit check requires supervision.
Otherwise it calls `mx_watcher_healthy <state-dir> <watch-path> [grace-seconds] [home]` from `bin/mx-wake-lib.sh`, the same identity-matched lock and fresh-beacon check used by `bin/mx-watch-arm.sh`.
A stale beacon blocks even when a watcher pid is live.
A fresh leftover beacon blocks when the lock is missing, dead, or identity-mismatched.

`MX_STATE_OVERRIDE` wins over `MX_HOME/state`, and `MX_HOME` wins over repository-root `state/`.
`MX_GUARD_GRACE` controls beacon freshness and defaults to 300 seconds.
If `jq` is missing or hook stdin is empty, the guard exits 0 because it cannot safely read loop-guard fields.

## Harness integrations

- Claude registers two `Stop` hooks in `.claude/settings.json`, both anchored through `CLAUDE_PROJECT_DIR`: `bin/mx-turnend-guard.sh --claude`, and `bin/mx-claude-stop-autoarm.sh` with `asyncRewake: true` and `timeout: 28800`.
- Codex registers a `Stop` hook in `.codex/hooks.json`, anchors the executable to the hook process working directory, verifies a Multplx-shaped hook-bearing root, and starts the exact-thread queue bridge using the original hook payload.
  This path requires `MX_CODEX_IDLE_CLI=1`, set automatically by managed Codex CLI launchers and explicitly by direct CLI opt-in.
  The native SessionStart `--register` handshake must also publish a readiness receipt matching this thread, `CODEX_HOME` and live session-lock identity; the renderer and Stop adapter use the same read-only verifier.
  Without activation, the existing bounded foreground guard remains; Codex Desktop event delivery is unverified.
  Its short readiness check returns so model generation ends while the bridge owns watcher delivery.
- Cursor registers a lower-camel `stop` hook in `.cursor/hooks.json`; `bin/mx-cursor-hook.sh stop` owns a tracked watcher park and returns a marked `followup_message` on a real event or bounded failure.
  The hook has an eight-hour timeout and `loop_limit: 200`, with an inner automatic follow-up ceiling of 180 and three failure notices per session by default.
- Pi listens for `agent_settled` in `.pi/extensions/mx-primary-turnend-guard.ts`, runs once per logical agent run, and calls `pi.sendUserMessage(..., { deliverAs: "followUp" })` once when the guard returns 2.

Claude can block a Stop directly with exit status 2 and stderr.
An activated Codex CLI Stop path starts its queue bridge and returns; unsupported queue capability or retained submission failure emits a visible warning without a repeating blocking continuation.
Without activation, the legacy bounded foreground guard applies instead of promising queue delivery.
Cursor cannot consume that shell convention directly, so its adapter keeps the stop hook pending while the model is idle and emits one JSON follow-up for an actionable watcher close.
The latest stop owns the home baton; away mode, ownership loss, termination, and a newer claim retire an older park without a stale follow-up.
Cursor stop hooks are interactive-only and do not fire under `agent --print`.
The shared legacy guard still accepts `stop_hook_active` to bound blocking continuations outside the modern Codex queue path.

Claude runs the guard with `--claude`, which ignores `stop_hook_active` and cooperates with the Stop-owned auto-arm.
Claude Code sets `stop_hook_active=true` on every stop after any stop-hook continuation, including `asyncRewake` rewakes, which re-opened the 2026-07-21 blind window under the default one-shot behavior.
The Claude mode waits up to `MX_CLAUDE_AUTOARM_SYNC_WAIT_MS` (default 800 milliseconds) and allows the stop when the watcher is healthy, `state/.claude-autoarm.lock` has a live owner, or `state/.claude-autoarm-epoch` contains a fresh rewake outcome.
When none of those proofs appears, it re-blocks up to `MX_CLAUDE_TURNEND_BLOCK_BUDGET` times (default 3, below Claude's 8-block override), then allows degraded with a visible `systemMessage`.
Any allow resets the budget.

Pi exposes a passive callback for this purpose.
Its adapter fails open at the hook boundary to protect the user session but schedules one bounded follow-up when the predicate blocks.
The generated prompts use the canonical `turn-end-guard` kind after the U+2063 `MULTPLX_OP: ` prefix, so Recap does not treat them as maintainer messages.
The adapter owns a loop latch.
Pi keeps the latch across internal tool turns and clears it only when the generated follow-up settles or delivery fails.

If a passive adapter cannot invoke its SDK, the next pull-based `mx-guard.sh` call reports the problem.
That warning uses `bin/mx-supervision-instructions.sh --repair-line`, so it always points to the active harness protocol rather than embedding another repair command.

## Compatibility limits

- Child sub-agent worktrees are outside scope.
- A valid persistent-sub-agent home is in scope; an idle persistent-sub-agent endpoint remains healthy because it has no supervision need.
- Claude blocks directly, activated Codex CLI owns an exact-thread queue bridge where supported, inactive Codex sessions retain their bounded foreground guard, Cursor owns its parked watcher cycle with bounded failure follow-ups, and Pi uses bounded passive follow-ups.
- Missing `jq` or unreadable hook input remains fail-open.
- No harness adapter uses a shell ampersand to manufacture supervision.

## Regression coverage

`tests/mx-turnend-guard.test.sh` covers the predicate, main and persistent-sub-agent primary scope, child-worktree exclusion, `MX_HOME` and `MX_STATE_OVERRIDE` precedence, the cooperative `--claude` claim wait, epoch allow, re-block budget, Pi logical-run latching, missing-`jq` behavior, and the existing registrations.
`tests/mx-cursor-adapter.test.sh` covers successive Cursor event follow-ups, park supersession, away mode, owner loss, signal cleanup and bounded failure feedback.
`tests/mx-supervision-instructions.test.sh` covers recovery-line ownership.
`MX_PI_LIVE_E2E=1 tests/mx-pi-primary-live-e2e.test.sh` is the opt-in isolated Pi path.
[`verification/supervision.md`](verification/supervision.md#turn-end-guard) records the active cross-harness empirical evidence, including the 2026-07-24 Claude `asyncRewake` revalidation.
