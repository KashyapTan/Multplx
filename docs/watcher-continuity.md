# Watcher continuity

The watcher remains intentionally one-shot: one actionable reason closes one watcher cycle.
Must-work continuity now lives above that process boundary instead of depending on the model remembering a re-arm step.
The stable watcher, arm, checkpoint, Claude auto-arm, drain, and AFK entry names execute the Rust supervision runtime.

## Ownership

Pi's `.pi/extensions/mx-primary-pi-watch.ts` owns continuous re-arm after an actionable child close.
The adapter starts the next arm before delivering the wake prompt, checks current session-lock ownership at launch, preserves one child or scheduled retry at a time, and applies bounded exponential retry after an unexpected or failed close.
A failed follow-up never cancels continuity restoration.
Claude's `.claude/settings.json` Stop `asyncRewake` hook (`bin/mx-claude-stop-autoarm.sh`) owns routine tokenless re-arm.
The hook fires on every Stop, and an eligible primary with supervision need admits one home-scoped owner that foregrounds `bin/mx-watch-arm.sh` inside the hook-owned process tree.
A numeric session-lock owner that fails the shared `mx_harness_pid_alive` predicate is reclaimed through `bin/mx-lock.sh` before auto-arm state changes, while a live owner, absent lock, or malformed lock keeps the competing hook inert.
The stale-owner claim occurs only after the existing AFK and supervision-need gates pass.
While supervision is still needed and away mode remains inactive, an actionable close or typed failure wakes the idle session through exit 2.

Cursor's tracked interactive `stop` hook (`bin/mx-cursor-hook.sh stop`) owns a parked arm child after generation ends.
Only the session-lock owner's ancestry may claim the home baton, and each newer stop supersedes the previous claim.
The hook waits without model commands or tokens, emits one marked follow-up for a real watcher reason, and parks again when that handling turn ends.
Away mode, lost owner identity, termination, or a newer stop retires the old tracked process group and capture file.
Human input can run while a hook is parked; the older claim remains eligible for a real event until that human turn's next stop publishes the newer claim.
The durable claim, disposition and acknowledgement contract remains unchanged.

Codex's Stop hook starts a detached singleton bridge (`bin/mx-codex-idle.sh`) when `MX_CODEX_IDLE_CLI=1` activates it and the installed CLI supports `codex queue --thread --message`.
Managed Multplx Codex CLI launchers set the flag automatically; direct terminal CLI launches require explicit `MX_CODEX_IDLE_CLI=1 codex` opt-in.
Without activation, the Stop hook retains the bounded foreground protocol; Codex Desktop event delivery remains unverified.
The tracked native SessionStart `--register` handshake must also establish a matching readiness receipt before that queue path can run.
The receipt is bound to the hook-supplied thread and provider home and must match the subsequently acquired session-lock process lifetime; a flag alone or another session's receipt is insufficient.
Skipped native hook trust review or disabled hooks retain bounded foreground supervision without changing private trust state or forcing hooks enabled.
The bridge binds the hook-supplied exact thread UUID, canonical `CODEX_HOME`, and live session-lock process identity, owns a watcher child, and queues a marked input for a real actionable event.
The Stop hook returns without an idle model tool call; subsequent handling turns end normally while the bridge owns watcher continuity.
Queue receipts suppress repeated transport delivery but never claim, dispose or acknowledge canonical wakes.
The bridge observes durable unacknowledged queue and inbox events while its watcher remains live, so an already published report wake does not depend on another status change to reach the idle thread.
The shared watcher closes on a new current canonical report whose existing wake remains pending, without appending a second status wake; acknowledged reports and routine progress remain quiet.
An uncertain queue result retains a failure and requires explicit same-session recovery with `--retry`; recovery may duplicate an already accepted input, so wake handling stays idempotent.
Away mode, ownership loss, or exact-session end retires the bridge and its tracked watcher.
When no supervision work remains, the activated bridge stops its watcher child and waits without model input, retaining its exact-session binding through the task-completion to wake-publication window.
Retained requests in the local root-owned dispatch queue require supervision before task metadata exists; the background watcher invokes the admission owner when capacity or dependencies permit dispatch.
Repeated failures of the same dispatch observation retain one durable incident until the owner observes repair, while the watcher continues its normal interval.

## Actionable wake ordering

After an actionable Pi child close, the adapter starts and verifies one singleton successor before it delivers the original wake.
It waits at most one readiness timeout per attempt, then sends TERM and waits a bounded retirement confirmation before the next lock-verified exponential retry.
If the unready arm does not retire within that bound, the adapter keeps ownership, starts no overlapping retry, and delivers the typed fallback immediately.
When that retained arm later closes, its actual close is classified as a new supervised event without replaying the earlier fallback.
After the configured retry bound is exhausted, it delivers the original wake with a typed continuity-restoration failure even if every successor arm hung without reporting readiness.
This is deliberate Option B ordering: the system is protected before the model handles the wake whenever restoration succeeds, but the model is never left blind when it does not.

Claude's Stop hook starts the successor arm at the next Stop after the handling turn, rather than before notification as Pi does.
The durable wake queue preserves actionable events during the residual active-turn window, and the unchanged bounded turn-end guard enforces recovery at Stop when no watcher or auto-arm claim is present.
No PreToolUse hook denies system commands based on watcher status.
The model no longer re-arms after ordinary wakes.
Terminal arm-output classification (`started`, `attached`, or `FAILED`) remains defense in depth for the manual recovery path.
Cursor uses the same next-turn-end re-arm ordering as Claude, with a separate bounded failure-feedback budget and automatic follow-up ceiling.
When Codex CLI bridge activation is absent or queue capability is unavailable, supervision is visibly degraded and one bounded foreground checkpoint is permitted only for explicit recovery.
If native delivery remains unavailable, retain unfinished wakes, name the concrete readiness or compatibility blocker and use the next human message or repaired native startup as the resumption trigger.
Do not repeat quiet model-authored checkpoints, sleeps or manual re-arm commands.
No adapter starts a replacement with shell `&`.

The turn-end guard remains the final backstop rather than the normal continuity mechanism and cooperates with the auto-arm in its `--claude` mode.

## Status-report latency nudge

After `mx-report` durably appends an event, it may send `USR1` only to a live process whose current PID identity matches the watcher lock's recorded identity.
The watcher traps that payload-free signal and interrupts only its ordinary terminal poll sleep so the existing scan runs early.
No watcher, a stale or incomplete lock, an identity mismatch, disabled nudging, or failed signal delivery silently falls back to the unchanged `MX_POLL` cycle.
The nudge creates no recoverable state and no listener process; the append-only event and polling path remain the source of truth.

## Signal precedence

Relayed parent outcomes can close the root watcher from the canonical wake queue or durable inbox, even when the root has no status file for the reporting task.
The relay takes a stable inbox snapshot under the publication lock before checking for foreign entries.
The watcher checks the original reporting attempt and brief through the parent channel's route receipt and uses the configured signal grace to coalesce current, unacknowledged events before handing them off as one reason.
Manual arms, checkpoints, and the Claude and Cursor hooks record a handoff after their final output flushes successfully.
The away-mode supervisor records a handoff after saving its escalation for terminal delivery.
The Codex bridge reads the canonical queue directly, while its watcher continues promoting parent outcomes and handling local status signals.
The same session's successive cycles suppress recorded event IDs until the wake owner resumes an acknowledged wait.
A failed publication leaves the original wake available to the next arm or Stop hook, and a replacement session can receive any remaining current events.
Pi verifies its successor before reporting readiness if an initial retained event closes the watcher immediately.
Pi holds in-flight event IDs out of its successor's scan and records delivery when it observes the exact native user message.
The handoff carries every event ID independently of the shorter display summary, so Pi can suppress an entire burst if another turn has already acknowledged it.
If Pi cannot observe an input, it reports a delivery failure and retains the group.
The explicit `/mx-watch-arm-pi` repair checks acknowledgements, session history and an empty native queue before resubmitting an unobserved group to idle Pi.
The wake owner still records a disposition and acknowledges each event separately.

`bin/mx-classify-lib.sh` is the single owner of same-moment signal precedence used by the watcher, native push handler, current-state reader, and away-mode classifier.
A native runtime blocker closes the watcher cycle immediately even while attributed validation continues, while a schema-valid terminal report cannot be hidden by regex-only busy text.
The resulting wake lets the orchestrator report both the blocker and any concurrent validation progress without waiting for that validation to finish.

A canonical worker's accepted `paused` report suppresses short inactivity and wedge alerts only while the same attempt and brief retain a named wait in the owning home.
That wait must belong to the current task schedule or to the exact pause report's durable waiting wake, with its recorded condition and trigger or bounded recheck.
Resumed, handled, and superseded wake dispositions do not establish a wait, and an older same-text report cannot lend its wait to a new pause.
The endpoint must still be alive and idle, with actor evidence of a pause or native turn completion and no conflicting validation evidence.
Canonical signal handoffs use the same eligibility rule, so informational replies preserve the existing pause cadence while a new ordinary pause starts a fresh cadence.
Native blocked or working evidence, unknown health, resume, and replacement or revised assignments retain ordinary detection.
A valid pause clears prior wedge history and uses the existing `MX_PAUSE_RESURFACE_SECS` wait-confirmation cadence (six hours by default), which may emit an `awaiting external` recheck rather than a wedge alert.
The configured long recheck can wake the parent to confirm the wait; it creates no new scheduler or automatic worker turn, and the parent's explicit handoff still resumes dependent work.

## Arm-layer cycle contract

`bin/mx-watch-arm.sh` never returns a clean empty success.
An actionable child output returns that reason normally.
A zero/empty child return rechecks the home lock and beacon, attaches to a verified healthy successor when one exists, or emits `watcher: FAILED - cycle ended without an actionable reason` and exits nonzero.
An attached arm follows verified identity-matched successors and reports the same typed failure if that chain ends without one.

The arm layer appends one tab-separated record per observed cycle to `state/.watch-cycle-exits.log`.
Each record includes arm and watcher PIDs, start and end timestamps, exit code and signal, classified reason, beacon age, lock identity before and after close, and successor disposition.
The file is size-capped through `MX_WATCH_CYCLE_LOG_MAX_BYTES` and `MX_WATCH_CYCLE_LOG_KEEP_LINES`.
`state/.watch-triage.log` remains only the watcher's bounded absorbed-wake debug log and carries no lifecycle semantics.

The default 300-second grace is unchanged.
Only the watcher process touches `state/.last-watcher-beat`; no helper process can make a wedged watcher appear healthy.

## Regression coverage

`tests/mx-pi-watch-extension.test.sh` checks Pi's first-cycle-or-explicit-repair tool metadata and ownership-based redundant-call no-ops, then simulates actionable and empty child closes against the actual Pi close handler, blocks prompt delivery to prove the successor launches first, verifies single-flight behavior, changes the session lock before close to prove ownership is rechecked, and hangs each successor arm to prove bounded fallback delivery includes the typed restoration failure.
`tests/mx-watcher-lock.test.sh` covers verified-successor attach, the typed self-eviction failure, bounded and successor-linked lifecycle rows, and a SIGSTOP counterfactual that distinguishes a live PID from a stale beacon before classifying termination.
`tests/mx-subagent-pretool-check.test.sh` proves native capability stays available for explicit human selection while Claude retains the unrelated Bash seatbelts.
`tests/mx-claude-stop-autoarm.test.sh` covers the auto-arm's scope, stale and live session owners, unchanged AFK and need boundaries, single-flight, and exit-2 translation.
`MX_CLAUDE_LIVE_E2E=1 tests/mx-claude-stop-autoarm-live-e2e.test.sh` starts with the reproduced stale-lock state, runs session start first, completes two tokenless cycles, and checks the competing-live-owner negative control.
`tests/mx-turnend-guard.test.sh` covers the cooperative `--claude` guard.

## Active limits and verification

The goal is continuity without a Pi model-memory re-arm step.
No zero-latency guarantee is claimed because lock verification, watcher startup, and bounded retry delays remain deliberate safety work.
Claude depends on the Stop `asyncRewake` rewake, and Codex depends on explicit CLI bridge activation and exact-thread queue support for turn-ended event delivery.
Unsupported Codex queue versions retain the explicit bounded foreground checkpoint fallback after a visible warning.
Cursor requires interactive `agent --trust`; print mode has no stop events.
The hook timeout is eight hours, its failure notice budget defaults to three, and automatic follow-ups stop with an explicit notice at 180 consecutive hook-driven turns until the next human message.

[`verification/supervision.md`](verification/supervision.md#watcher-continuity) records the current per-harness live evidence, the 2026-07-24 Stop-owned Claude auto-arm results, and exact opt-in commands.
