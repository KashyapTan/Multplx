# Architecture

## Instruction ownership

| Entry point | Source | How it is used |
| --- | --- | --- |
| Contributing | [Root AGENTS.md](../AGENTS.md) | `CLAUDE.md` points to the same guide. Opening the repo starts no Multplx hooks. |
| Native Mac | [Private instructions](../macos/Runtime/AGENTS.md) | The [host](../crates/multplx-host/src/tools/scope.rs) combines the shared text with the current assignment and permitted tools. |
| CLI | [Operating contract](../cli/Runtime/AGENTS.md) | The launcher selects the runtime directory. The [packager](../bin/mx-release-package.sh) puts its contract, internal skills and provider files directly under the installed runtime. |

The host distinguishes the main orchestrator, a scoped coordinator, a delegated worker and a user-created individual thread.
Only an assigned child has a parent to report to.
Side Chat uses a separate conversation for clarification.
The [native MCP schemas](../crates/multplx-host/src/tools/schema.rs) cover delegation, peer communication, questions and completion evidence.
External MCP server discovery has a separate lifecycle.

For CLI source installations, the provider starts in `cli/Runtime/` and relative links keep scripts and documentation reachable.
The checkout remains the code owner and `MX_HOME` remains the state owner.
A package keeps the existing flat provider layout and materializes Claude aliases as files.
Private homes keep their own state and follow the runtime through managed links.
Refresh recognizes links to the previous source locations and preserves conflicting local instructions for reconciliation.

## Native Mac workspace

The [Mac app](mac-app.md) communicates with its private Rust host through a versioned protocol.
One writer owns the root and verifies each assignment and provider execution before applying effects.
Foreground connections use private pipes.
A verified background service can relay the same requests.
An unavailable owner leaves writes unavailable.
The selected agent's current binding includes the owner, conversation, attempt, generation, revision and live execution.
The [transport](../crates/multplx-host/src/host/transport.rs) checks the owner's lease and routes slow inspections separately from workspace writes.
An inspection can time out without terminating the connection.
The [Mac client](../macos/Sources/Multplx/NativeHostStore.swift) checks connection health independently and verifies the workspace and snapshot cursor before allowing writes after reconnection.

A durable receipt acknowledges a request without claiming provider completion.
The composer saves each submission locally before dispatch and tracks its request ID through the queue, provider startup and transcript.
[Conversation recovery](../macos/Sources/Multplx/ConversationRecovery.swift) can preserve the open view across a verified owner change.
Actions still require the current target and cannot use that display match to resubmit an old request.
For an uncertain submission, [`inspect_send`](../crates/multplx-host/src/host/delivery.rs) checks the original ID against the current conversation and stored receipts.
Before returning `not_saved`, the host records that outcome against the ID so a delayed send cannot take effect after an explicit retry.

[Discovery](../crates/multplx-host/src/host/native/discovery.rs) can publish partial results for display while the host verifies the provider and account.
The [integration inventory](../crates/multplx-host/src/host/native/integrations.rs) projects access by provider, project, role and conversation for MCP settings and Tool library.
File definitions, provider reports and saved rules have separate identities even when their names match.
The host rechecks the assignment, permissions and applicable policy at execution.
[Successful tool use](../crates/multplx-host/src/host/observations.rs) contributes up to 256 recent records scoped to the original account and workspace.
These records omit tool arguments and results, confer no permissions and cannot establish a live connection after restart.

[Inbox](../crates/multplx-host/src/host/application/inbox.rs) reads pending application changes and their outcomes from the same records used by Settings.
A decision updates the event for that proposal.
The host rechecks the caller, target and eligibility when applying the change.
New work requires an open chain of coordinators.
The [assignment checks](../crates/multplx-host/src/host/lifecycle/assignment.rs) allow the user to accept an existing verified result even after a coordinator closes.
[Graph visibility](mac-app.md#home-and-direct-conversations) is independent of [assignment completion and retirement](mac-app.md#finish-or-keep-an-assignment).

The host supplies a private role-specific digest alongside the first request.
Tools are scoped to that role and assignment.
The private resource tree supplies enabled guidance and workflow templates.
The app does not run the CLI bootstrap, inspect terminal panes or send a second startup message.
See [verification boundaries](verification/runtime-backends.md#native-mac-app).

## Command-line architecture

The following script, launcher, session and dashboard sections describe the separate CLI installation.

The [README](../README.md) introduces the two entry points.
The [documentation index](README.md) provides audience-specific reading paths.
This document expands every part of it.
The [CLI operating contract](../cli/Runtime/AGENTS.md) defines agent responsibilities in an operational home.
Lean Phase 02 implements the [shared sub-agent and project records](subagent-model.md); the legacy delivery, backend and release interfaces below remain until their assigned phases replace them.

## Rust runtime workspace

Rust-port Portion 01 added one Cargo workspace without moving a production behavior path.
Portion 02 makes `multplx-core` the shadow owner of filesystem, process, record, command, lock, session-lock, supervision, probe, transition, journal, tmux, and wake primitives.
The transferred contracts correspond to `mx-backend-hometag-lib.sh`, `mx-check-lib.sh`, `mx-classify-lib.sh`, `mx-composer-lib.sh`, `mx-gate-refuse-lib.sh`, `mx-journal-lib.sh`, `mx-lock-lib.sh`, `mx-lock.sh`, `mx-marker-lib.sh`, `mx-primary-scope-lib.sh`, `mx-probe-lib.sh`, `mx-session-lock-lib.sh`, `mx-supervision-lib.sh`, `mx-supervisor-target-lib.sh`, `mx-tangle-lib.sh`, `mx-tmux-lib.sh`, `mx-transition-lib.sh`, and `mx-wake-lib.sh`.
The Rust modules use typed identifiers and records, bounded no-follow reads, durable same-directory replacement, single-write append, owner-directory locks, PID identity, injected clocks and process probes, and typed command transports.
The Portion 10 `multplx-domain` authority layer owns typed decision identities, the closed maintainer-override registry and record transitions, constrained workflow parsing, immutable snapshots, and stage-order validation.
The exact maintainer-override state machine plugs into the session-lock primitive through its existing authority trait.
`multplx-domain` owns typed durable records and the common task and private-home lifecycle.
The [scoped coordinator reference](scoped-coordinators.md) describes domain assignments, canonical parent routes and mechanical outcome relay.
Coordinator summaries supplement original task facts; each home retains its own inbox consumption boundary.
Portion 04 makes `multplx-backend` the typed owner of the runtime-backend interface, bounded subprocess transport, tmux adapter, selector resolution, and sub-agent-state reconciliation.
Portion 06 adds the typed cmux runtime, harness detection and primary launch, configured concurrency headroom and durable dispatch queue.
Portion 07 adds typed task and persistent-sub-agent lifecycle state machines behind the stable lifecycle entry points.
Portion 08 makes Rust the production entry owner for supervision, watcher, wake, hook, reporting, and away-mode paths.
Portion 09 makes Rust the production entry owner for session start, bootstrap, doctor, snapshots, system view, supervision instructions, the native session-start nudge, and timeline rendering.
Portion 10 makes Rust the production entry owner for decisions, human overrides, canonical exception bindings, exact-command exceptions, and workflows.
Native override transitions, decision identities, workflow validation, workflow dry-run rendering, snapshot construction, and stage-order checks live in `multplx-domain`.
The Portion 09 snapshot module parses the canonical JSON into typed task, endpoint, backlog, queue, persistent-sub-agent, lifecycle-run, and artifact containers before the native human renderer consumes it.
The interface covers tool and version checks, container and task lifecycle, readiness, current path, bounded capture, composer state, literal and key sends, verified submission, native state, recovery-grade liveness, verified kill, live inventory, and optional event waits.
Selector resolution and sub-agent-state reconciliation depend on narrow read traits, while the full adapter remains available to lifecycle callers.
Every tmux command is an argument array executed with a stable locale, bounded output, a deadline, and owned process-group cleanup on timeout.
The backend, harness, and headroom entry points execute the Rust path and never fall back after execution begins.
`multplx-cli` builds the single `mx` multicall executable and keeps command handlers thin.
Portion 12 makes `multplx-services` the production owner of the disposable viz and vplan loopback HTTP services, their bounded HTTP framing, lifecycle records, token and PID-identity validation, child-command bounds, cache, and atomic confirmation persistence.
The stable shell adapters execute that Rust boundary before state access.
`multplx-test-support` owns shared deterministic Rust fixtures, while colocated core and CLI tests own Portion 02 fault, concurrency, and legacy-versus-Rust parity coverage.
The release binary exposes hidden diagnostics, primitive compatibility commands, and transport commands used by selected public shell adapters.
Every operator command, hook, skill, workflow, and launcher keeps its existing public interface.
The cross-cutting port contract and cutover gates remain owned by [`plans/rust_port/PORTING.md`](../plans/rust_port/PORTING.md).

## Health probes and recovery ownership

`bin/mx-doctor.sh` enters the Rust Portion 09 command boundary before running the read-only on-demand projection of system invariants across locks, liveness, tasks, worktrees, queues, holds, runs, tools, and compatibility paths.
It consumes the existing PID identity, stale-lock, backend target, supervision, backlog, and tangle owners instead of defining parallel proof rules.
`bin/mx-probe-lib.sh` is the single owner of structured tool and primary-tangle probes shared by doctor and session-start bootstrap.
Doctor's `--fix` surface is limited to a proof-bound stale watcher-lock cleanup and an under-lock orphan wake-row prune, while every lifecycle decision remains with its existing command or recovery procedure.
[`doctor.md`](doctor.md) owns the check catalog, severities, output contract, thresholds, and exact repair boundary.

## Event-driven supervision

The Rust supervision runtime is the production entry owner for status reporting, hook policies, durable wake draining, watcher cycles, checkpoints, turn-end adapters, and AFK transfer.
The stable `bin/` names are source-compatible transports to the Rust runtime.
The zero-token watcher (`bin/mx-watch.sh`) sleeps on the system and wakes the orchestrator only when something is actionable.
Actionable wakes include maintainer-relevant status signals, no-verb signals whose sub-agent is not provably working, authenticated check output such as PR merge polling, stale panes whose sub-agent is not provably working whether their status log looks terminal or non-terminal, provably-working stale panes that persist past `MX_STALE_ESCALATE_SECS`, declared external waits that remain paused past `MX_PAUSE_RESURFACE_SECS`, and heartbeat backstop hits.
Repeated provably-working stale escalations on the same unchanged pane add an escalation count to the wake reason and, at `MX_WEDGE_DEMAND_INSPECT_COUNT`, a `demand-deep-inspection` marker.
Those actionable wakes are written to a durable local queue (`state/.wake-queue`) before detector state advances, so a missed process exit can be recovered by draining the queue.
When a canonical validated PR poll returns exactly `merged`, the watcher appends that durable notification before publishing a private receipt bound to the poll's registration, bytes, file identities, metadata, provider, URL, and task ID.
The receipt makes retirement safely retryable across restarts: fixed-path recovery revalidates the same evidence, removes the runnable check first, removes its registration and data sidecars, removes the receipt last, and preserves task metadata including `pr=` and `pr_head=`.
A concurrent replacement remains armed, every non-merged or invalid observation remains unchanged, and retirement never performs task or persistent-sub-agent cleanup.
`multplx-cli::review` owns the receipt format and strict identity mechanics, while `multplx-cli::supervision` owns queue-before-retirement ordering.
No-verb wakes, such as `working:` notes and bare turn-ended signals, are benign only when `bin/mx-actor-state.sh` reports positive evidence that the sub-agent is still working from native runtime state, an attributed deep-review step, or a backend busy signature.
A sub-agent that declares `paused:` for a known external wait is separately absorbed while idle and re-surfaced only on the longer pause cadence, rather than being treated as a possible wedge.
For an ordinary sub-agent that has stopped, the normal-mode watcher first surfaces one stale wake, then applies that same cadence to an unchanged `paused:` or durable `maintainer-held` endpoint only when the backend confidently reports its agent dead.
Live or inconclusive liveness remains fail-open at that initial surface, and the persistent-sub-agent idle-endpoint exemption is unchanged.
Its initial normal-mode status signal still surfaces through the no-verb path, while away mode self-handles that routine signal and owns the later recheck.
Fresh stale panes use the same current-state read before trusting individual observations.
`multplx-core::classification` owns the exact signal-precedence contract; native runtime blockers surface immediately even while an attributed validation run continues, and schema-valid terminal reports outrank regex-only busy text.
No-change heartbeats are also benign.
Absorbed wakes advance their suppression markers, log to `state/.watch-triage.log`, and keep the watcher blocking without a queue record or LLM turn.
After each drain, `mx-wake-drain.sh` runs the same liveness guard as the supervision scripts, so a lapsed watcher chain surfaces even on a turn that only drains and handles queued wakes.
Routine watcher polling, supervision no-ops, elapsed waiting time, and absorbed benign wakes stay silent.
A declared external wait trades that silence for one bounded recheck per pause window, so a forgotten pause cannot remain invisible indefinitely.
Sub-agent status files are append-only wake-event logs, not current-state fields.
Sub-agents write status events through the task-bound `report_status` MCP tool when their harness exposes it or through `bin/mx-report` as the universal fallback.
The wrapper owns the closed sub-agent-writable vocabulary `working|paused|blocked|needs-decision|done|failed|resolved`, rejects multiline events and cross-task writes before opening a status file, and emits the existing plain or keyed line grammar.
Claude and Codex receive session-scoped MCP configuration from `mx-spawn.sh`; Cursor and Pi use the wrapper because no project-scoped MCP registration contract is verified for them.
The MCP adapter delegates every accepted call to the wrapper, so validation and append behavior have one owner.
After a successful durable append, `mx-report` may send a payload-free `USR1` nudge to the live watcher only when the PID and PID identity advertised by that home's singleton lock still match.
The signal interrupts the ordinary CLI watcher wait and causes the same scan loop to run early.
Missing, stale, disabled, or undeliverable nudges are silent, and the durable event plus the normal `MX_POLL` cycle remain authoritative.
This is a latency optimization over the existing reconstructable disk state, not a status-ingest daemon, socket, or second supervision path.
`bin/mx-actor-state.sh <id>` is the cheap current-state read for an actionable heartbeat review: it attributes a deep-review run, active or terminal, only when it matches the sub-agent's branch and current code identity, and retains that run-step across a closed pane unless a stronger native runtime verdict is present.
The Rust sub-agent-state backend owns the exact run-head ancestry rules.
Native runtime evidence outranks an attributed deep-review run, which in turn outranks schema-valid status events and pane heuristics.
When no native verdict or matching run exists, a schema-valid status event whose verb maps to a recognized run-state outranks the pane busy-signature; a dead pane without stronger evidence reports unknown instead of trusting a stale log.
Decision-only events such as `resolved` never become current state or leak their prose into the current-state detail.
In that status-log fallback, a declared external wait reports the distinct `paused` state with its reason.
For whole-system read-only review, the Rust-default `bin/mx-system-snapshot.sh --json` entry emits schema `mx-system-snapshot.v1` from the backlog, task metadata, current sub-agent state, endpoint probes, PR/report pointers, researcher reports, bounded current summaries from registered persistent-sub-agent homes, and persistent-sub-agent return-channel guidance.
The native Rust `bin/mx-system-view.sh` path parses that JSON into its typed snapshot model and renders it as Markdown for humans, while `bin/mx-status-snapshot.sh` provides the bounded catchup projection, so both views consume one structured contract instead of reparsing raw system files.
`multplx-cli::system_snapshot` and the typed snapshot model own the exact JSON schema.

## Task event journals

Every durable task-state writer also emits a best-effort event to `state/<id>.journal`.
The journal joins spawn, validated report, classification, deep-review, decision-hold, workflow, and delivery observations into append order without consolidating their authoritative state.
`multplx-core::journal` owns the closed allowlist, envelope construction, append mechanics, and failure swallowing used by production writers.
The Rust `bin/mx-timeline.sh` path is the only production journal reader and can filter or render one task's history as text, exact JSONL, or a private atomically published self-contained HTML artifact.
No operational component reads a journal, and an absent, malformed, torn, or unwritable journal has no effect on reconciliation or lifecycle behavior.
[`journal-events.md`](journal-events.md) owns the event vocabulary, detail contracts, and retention boundary.

## Visual review artifacts

vplan provides an explicitly requested maintainer-facing review surface for plans, structured reports, comparisons, and other responses that benefit from visual hierarchy.
`bin/mx-vplan.sh review` starts one loopback-only Rust service, injects the vendored comment SDK into the served copy, and records the exact process identity under `state/.vplan/`.
The run record binds the selected project root, artifact path and SHA-256, plus task, attempt and accepted brief revision when supplied.
The human queues element or text-anchored comments and confirms once.
The server atomically merges those comments into an inert `#vplan-comments` JSON block in the artifact, removes its matching run record, and exits.
The artifact is the feedback channel, so vplan adds no polling protocol, persistent service, or parallel completion policy.
[`vplan.md`](vplan.md) owns the lifecycle and persistence contracts, while [`vplan-authoring.md`](vplan-authoring.md) owns artifact design.

## Live system dashboard

`bin/mx-viz.sh serve` starts a disposable loopback-only dashboard over the canonical `mx-system-snapshot.v1` feed.
The stable adapter starts the Rust `multplx-services` process by default; the service bounds request parsing, connection concurrency, snapshot and diagnostic subprocesses, and response files.
The Phase 10 dashboard consumes the versioned `portfolio` projection within the canonical snapshot, separating requested tasks, execution attempts, sessions and domain coordinators.
CLI summaries and workspace clients consume the same task, project, dependency, decision, delivery, allocation and freshness facts.
Project filters change only the view; they never change task ownership or checkout bindings.
The page polls a shared server-side cache and exposes allowlisted plans and artifacts without parsing operational state itself.
Its HTTP surface is GET-only, its only lifecycle write is `state/.viz/server.run`, and no system behavior depends on whether the dashboard is running.
One snapshot refresh runs at a time, outside the service runtime mutex, while readers receive the last good snapshot with its age or an explicit initial-unavailability result.
Content revisions are separate from observation age, and browser polling preserves filters, focus and expanded task details.
Doctor and timeline detail use their sanctioned readers on explicit request.
[`viz.md`](viz.md) owns the lifecycle, cache, artifact, and read-only boundaries.
Unresolved human decisions return to `decision-hold-lifecycle` before the originating review is treated as complete.

### Registered persistent-sub-agent current state

A registered persistent sub-agent's validated home is the authority for catchup current state because it owns the child metadata inventory, each child's current-state result, endpoint observations, backlog holds and dependencies, keyed unresolved decisions, and recent Done baseline.
The original cross-home projection instead treated the persistent sub-agent as an ordinary parent task, so an idle persistent sub-agent's `mx-actor-state` fallback selected the latest append-only parent status event even when structured state in the registered home contradicted it.
The parent-status contract also required explicit keyed resolution for decisions and blockers but not for a material `working` phase, so a start event could remain unsuperseded after the corresponding home backlog had moved the work to Done.
Generated persistent-sub-agent charters reject generic receipt or start acknowledgements, key only supervisor-actionable material phase reports, and close an opened phase with a same-key later state or `resolved` event, while the structured home remains authoritative even if that closure is missing.
Cross-home reads validate the seeded identity and operational-directory boundaries, use per-home time and output bounds, and classify unavailable, malformed, or inconsistent structured state as unknown rather than reviving a parent event as current work.
When only an owned child's current classification is unavailable, the home classification stays unknown while independently trustworthy structured decisions, holds, queued and landed records, endpoint identities, counts, and provenance remain available; every other invalid path stays strict and exposes none of those child-derived surfaces.
A bounded direct-report terminal tail can help diagnose a mismatch by showing that historical parent wording is still visible, but it is untrusted supplemental evidence because scrollback, prompts, copied output, idle shells, and agent prose are not durable state.
The snapshot strips control sequences, retains only capture metadata and literal event-corroboration flags, and never lets terminal evidence override a valid structured classification.
The default path remains local-only; live GitHub enrichment exists only behind the catchup `--include-prs` opt-in.

At session start, `bin/mx-session-start.sh` emits exactly one primary-harness supervision block rendered by `bin/mx-supervision-instructions.sh` from `docs/supervision-protocols/`.
That block owns the live wait shape for the running primary harness: Claude's Stop `asyncRewake` hook owns tokenless re-arm cycles, Cursor's interactive stop hook owns a watcher park, Codex's Stop hook owns an exact-thread queue bridge when `MX_CODEX_IDLE_CLI=1` activates it and the CLI supports it, and Pi uses its two tracked primary extensions.
Managed Codex CLI launchers set the flag automatically; direct terminal CLI launches require explicit opt-in, and inactive sessions keep bounded foreground checkpoints.
Codex Desktop event delivery is unverified and is not automatically activated by the CLI adapter.
The CLI flag is insufficient without a matched native SessionStart registration receipt; the renderer and Stop adapter share the read-only thread, provider-home and process-identity verifier.
Skipped native hook review or disabled hooks retain the bounded foreground fallback rather than promising queue delivery.
Unsupported Codex queue versions emit a visible warning and retain the explicit bounded foreground checkpoint fallback.
`bin/mx-watch-arm.sh` remains the verified arm wrapper for protocols that call it; it forks the watcher as a tracked child, verifies it is genuinely alive with a fresh liveness beacon, and prints an honest `started`, `attached`, or nonzero `FAILED` status.
On `attached` it stays live across identity-matched successors, and an unexplained clean child close either attaches to a verified healthy successor or becomes the typed nonzero `watcher: FAILED - cycle ended without an actionable reason` result.
The arm layer records one bounded lifecycle row per observed cycle in `state/.watch-cycle-exits.log`; `state/.watch-triage.log` remains exclusively the absorbed-wake debug log.
Pi verifies session-lock ownership and launches one singleton successor from its child-close handler before delivering an actionable wake prompt, with bounded exponential retry for failed restoration.
Claude's `bin/mx-claude-stop-autoarm.sh` hook fires on every Stop and, when the home is eligible and still needs supervision, claims one home-scoped cycle, foregrounds the arm wrapper, and translates an actionable close or typed failure into one exit-2 rewake.
[`watcher-continuity.md`](watcher-continuity.md) owns Claude's residual active-turn coverage and watcher-status command-gating boundary.
The existing turn-end guard remains the final backstop for all four harness protocols, cooperating with the auto-arm claim in its `--claude` mode.
Its `--restart` mode signals only the watcher recorded in the current home's `state/.watch.lock`, so restarting one home cannot kill sibling persistent-sub-agent watchers.
A pull-based guard (`bin/mx-guard.sh`) warns through supervision tool output if the primary checkout is tangled, or if tasks are in flight and that watcher stops running or queued wakes are waiting to be drained.
The primary turn-end guard treats only valid completed ordinary task records as terminal; malformed, legacy, persistent, and coordinator records remain supervised.
The drain script calls that guard after emptying the queue, which avoids repeating the queued-wakes warning for records it just consumed while still warning on stale watcher liveness.
It leads with a prominent bordered tangle banner, while `multplx-cli::supervision` owns the stale-watcher banner/reminder policy so repeated guarded commands stay noisy without reprinting the full watcher-down banner in the same episode.
On every verified primary harness, tracked hook integration gives the primary session a push-based backstop: when work is in flight and no identity-matched watcher lock with a fresh beacon is live, direct Stop hooks block and passive turn-end hooks force one bounded follow-up.
The guard covers the main primary and genuinely marked persistent-sub-agent homes, exempts child sub-agent worktrees, is loop-safe per harness, and is documented in [turnend-guard.md](turnend-guard.md).

A presence-gated service daemon (`bin/mx-supervise-daemon.sh`) extends this for walk-away supervision: the `/afk` skill starts it through the Rust-dispatched foreground helper `bin/mx-afk-start.sh`, after which the watcher reverts to daemon-managed one-shot mode and the service daemon self-handles routine wakes without an orchestrator turn.
The watcher and service daemon share `multplx-core::classification` for maintainer-relevant status verbs, declared-external-wait vocabulary, and status-scan primitives.
Terminal verbs remain maintainer-relevant, while a nonterminal progress verb cannot become terminal merely because its prose contains a legacy free-text token such as `merged`; bare legacy free-text lines remain compatible.
The always-on watcher also uses that library's absorb classification on no-verb signals and first-sighting stale panes before status-log terminality is trusted, while the service daemon maintains distinct wedge and declared-pause recheck cadences.
In away mode, seen-status dedupe does not clear possible-wedge aging for nonterminal progress, so housekeeping still re-escalates an unchanged idle pane at the configured bound.
The service daemon escalates maintainer-relevant events, plus a bounded recheck for a declared pause that remains idle, as one batched, single-line digest using the canonical `away-supervisor` kind from `multplx-domain::operational_input` so the orchestrator can distinguish it structurally from real messages.
The CLI away-mode supervisor targets a tmux pane independently of the worker backend.
Pane checks, capture and verified submission use the shared tmux backend.
If a busy pane still has pending text after submission retries, the CLI treats Enter as queued to avoid resending.
An idle pane with pending text still requires attention.
The tmux and cmux adapters share the composer classifier in `bin/mx-composer-lib.sh`.
The supervisor only sends into a confirmed empty composer.
Unsupported supervisor backends refuse when the service daemon starts.
Stalled escalation delivery writes `state/.subsuper-inject-wedged` and attempts a configured backend-independent active alert after `MX_MAX_DEFER_SECS` instead of silently deferring forever.
On an unmarked return, `multplx-cli::supervision` owns ordered shutdown, durable catch-up evidence, and the fail-closed gate entered through `bin/mx-afk-return.sh` that keeps ordinary work behind every live orchestrator-actionable blocker.
`mx-send.sh` selects a pre-Enter popup-settle for slash commands and for codex `$...` skill invocations using metadata-routed target `harness=` values, then adds its own `MX_SEND_SETTLE` pause after successful text sends so immediate peeks catch the receiving turn starting; the sub-supervisor uses only the shared submit core and does not pay that post-submit pause.

## Runtime session backends

The runtime backend is the session-provider layer below the orchestrator's scripts.
It owns task endpoint creation at the allocated path, bounded capture, text/key sends, current-path observations, live-window fallback lookup, agent-process liveness probes where verified, and endpoint teardown.
The Rust CLI and `multplx-backend` centralize backend selection, `state/<id>.meta` handling, target resolution, and operation dispatch.
The CLI uses [tmux](tmux-backend.md) by default and supports experimental [cmux](cmux-backend.md).
An explicit backend option takes precedence over `MX_BACKEND`, local `config/backend` and runtime detection.
Detection checks tmux before cmux and defaults to tmux when neither is detected.
Unknown backend names fail loudly.
For compatibility, default tmux tasks do not write `backend=tmux`; every reader treats a missing `backend=` field as `tmux`.
The command-line watcher uses rendered pane signatures when the provider has no native busy state.
That poll loop is the default event source for backends with no native push events, so this stays an extraction of the abstraction rather than a watcher rewrite.
Persistent worker recovery checks process liveness separately on tmux.
cmux is experimental, GUI-first, macOS-only, and can be selected explicitly or by runtime auto-detection from its primary `CMUX_WORKSPACE_ID` marker plus documented fallback signals: the built-in Git lifecycle supplies its worktrees, [`cmux-backend.md`](cmux-backend.md) owns current setup and limits, and [`verification/runtime-backends.md`](verification/runtime-backends.md#cmux) owns active source and live evidence.
cmux's container shape is one workspace per task with one surface, no per-home container split; workspace titles are scoped by the active home label plus a short hash of the resolved `MX_ROOT` path, and `--persistent` spawns (including the historical `--daemon` alias) are refused.
Codex App support is recorded in `docs/codex-app-backend.md`; it is not selectable as a runtime backend.

## Worktrees, not branches in your checkout

The [built-in worktree owner](worktrees.md) acquires isolated Git worktrees before creating tmux or cmux task sessions.
The resource owner records exact project, base, path, attempt and lease generation before endpoint launch.
For implementation and research work, `mx-spawn.sh` refuses to launch unless the resolved task path is a real git worktree root that is distinct from the project primary checkout.

The Multplx repo has one extra exposure because it can dispatch sub-agents to work on itself.
Its operating checkout (`MX_ROOT`) and the disposable sub-agent worktrees are all linked git worktrees of the same repository, so the valid discriminator is branch state, not whether the checkout is linked.
The primary checkout is healthy on its default branch, and linked worktrees or persistent-sub-agent homes are healthy at detached HEAD.
Only a named non-default branch checked out in `MX_ROOT` is a worktree tangle.

`mx-tangle-lib.sh` resolves the default branch from `origin/HEAD`, then local `main` or `master`, and classifies that named non-default primary branch as the tangle.
`mx-guard.sh` prints the repair command on the next mutable system action, while `bin/mx-session-start.sh` reports the same condition through bootstrap as a `TANGLE:` line at session start.
If another live session holds the system lock, both surfaces keep the alarm but switch to read-only wording with no repair command.
Implementation briefs also tell the sub-agent to verify `pwd -P` and `git rev-parse --show-toplevel` before creating `mx/<id>`, then stop with a blocked status if it landed in the primary checkout.

## Optional deep-review authority boundary

An explicitly requested deep-review run needs an authority boundary separate from ordinary worktree isolation because a checkout can contain executable review configuration.
`bin/mx-deep-review.sh` reads code-executing configuration and documentation instructions from the trusted default-branch copy of `.deep-review.yaml`.
Branch-local commands remain inert unless that trusted copy explicitly sets `allow_repo_commands: true`, and `disable_project_settings: true` launches gate agents without branch-local project identity.
New runs bind the canonical task attempt, accepted brief, project allocation and exact commit, then record review evidence without creating a publication approval handoff.
Legacy runs without recorded explicit intent remain historical until the operator explicitly confirms continuation.
The Rust lifecycle entry points for `mx-send.sh` and `mx-teardown.sh` retain their existing deep-review gate refusal when `DEEP_REVIEW_GATE` is present.
Spawn no longer treats that marker as a blanket child-delegation prohibition; canonical task identity and explicit assignment still apply.
A normal primary checkout or sub-agent worktree has neither signal and remains unaffected.
The Rust lifecycle gate owns the exact marker and test-harness bypass contract.

## Workflow composition

`bin/mx-workflow.sh` composes existing Multplx primitives into user-defined strictly linear processes without copying their state machines.
The stable entry point selects the Rust authority runtime before any snapshot, run lock, stage record, hold, command, or exception mutation.
Rust parses and validates the constrained definition grammar without Node, models immutable run order and stage transitions as closed types, and rejects unsafe output traversal before execution.
Repo-tracked definitions under `workflows/` declare stage order, executor type, deterministic contract, and approval gate.
The engine snapshots a validated definition at launch and every resume reads only that snapshot, so a tracked edit cannot mutate an in-flight command boundary.
Interactive approvals reuse durable decision holds, orchestrator stages use an explicitly declared one-shot adapter, sub-agent stages reuse spawn and validated status reconciliation, command stages trust exit codes, and publication retains ordinary authentication while PR merging remains human-only.
Run state under `state/<run>.workflow/` is reconstructable from snapshot, per-stage records, actual artifacts, sub-agent state, git heads, command results, and decision holds.
[`workflows.md`](workflows.md) owns the definition schema, state layout, lifecycle, and trust posture.
The upstream-sync workflow composes that engine with a fetch-only private clone under the run artifact directory, and [`upstream.md`](upstream.md) owns its path map, review cursor, and retirement decision.

## Common tasks and separate assignments

Tasks record report or implementation output separately from researcher, implementer, reviewer or sub-orchestrator assignment and persistence.
Legacy delivery/scout/daemon kinds are compatibility projections of the [versioned record](subagent-model.md), not delegation permission classes.
Accepted brief revisions, execution generations and selected checkout identities travel with launch, reports and queued work.
The [intake contract](../porting.md#task-intake-roles-and-quality) delegates requested research and other substantive deliverables, while allowing coordinators narrow routing inspection, discussion and synthesis.
Workers execute their recorded assignments; loading a shared operating contract does not turn them into root coordinators.

## Dispatch profiles

Ordinary sub-agent dispatch resolves `config/subagent-harness` and optional `config/subagent-dispatch.json`, with `actor-harness` and `actor-dispatch.json` retained as bounded aliases.
The dispatch file is intentionally judgment-based: the orchestrator reads the natural-language rules at intake, chooses the best matching rule, resolves profile arrays from current capacity and task requirements, and passes only concrete `--harness`, `--model`, and `--effort` axes to `mx-spawn.sh`.
The Rust owner validates the JSON shape and verified harness/effort combinations without parsing task intent or selecting profiles.
The session-start bootstrap step keeps valid dispatch configuration silent unless verbose facts are enabled and surfaces a concise invalid-config line when validation fails.
When the file exists, `mx-spawn.sh` refuses sub-agent launches without an explicit harness, so `config/actor-harness` is only automatic when no dispatch profile file is active.
Persistent-sub-agent launches are exempt because they resolve the standing-agent harness configuration and its explicit legacy aliases and any optional model or effort tokens instead.
Unsupported effort values are still recorded in task meta when passed to `mx-spawn.sh`, but the launch template omits any effort flag that the selected harness does not accept.
That keeps spawn launch compatible across claude, codex, and pi while preserving the requested profile for later audit.

## Standing sub-agents by default

Dispatch selects standing managed workers and coordinators under the [operating contract](../cli/Runtime/AGENTS.md#9-persistent-coordinators-and-parent-reporting).
Persistent implementers launch at a separate exact-base project allocation using the [standing worker commands](commands.md#standing-implementation-worker); the home remains available after verified delivery without automatic reuse.

`data/agents.md` records standing agents (existing `data/daemons.md` layouts remain compatible) with natural-language scopes, project references, and home paths.
`mx-home-seed.sh` provisions a private home, remembers selected project checkouts, copies the charter to `data/charter.md`, and `mx spawn --persistent` launches it through the common session-provider and report path; `--daemon` remains a compatibility alias.
A deliberate `--no-projects` seed creates a project-less home; later project work receives isolated allocations from its explicitly selected repository.
The signal cannot be mixed with project names or omitted accidentally, and a populated home cannot be converted in place; the full seed contract is in [configuration.md](configuration.md#persistent-sub-agent-routes-datadaemonsmd).
When seeded with `-`, a private home has a durable identity and reservation that survives zero live processes.
See [worktrees](worktrees.md) for allocation, retention and retirement mechanics.
Retirement archives private home material through its exact lease; deliberate Git-backed homes remain retained in place.
If ownership or occupant checks fail, teardown leaves the route and home intact.
Interrupted seeding restores recorded parent artifacts and preserves the reserved home for reconciliation.
Local-only and remote-free projects can be selected for persistent homes without inventing a publication remote.
The same project may appear in multiple persistent-sub-agent homes when their scopes differ, such as issue triage versus feature development.
Persistent sub-agents are idle by default: after startup recovery reconciles only work already in their own home, an empty queue waits silently for routed tasks, and they never self-initiate surveys or audits.
When called with `MX_HOME=<this-parent-home>` or when `MX_HOME` is already set to the active Multplx home, metadata-routed `mx-send.sh` requests to a live `kind=daemon` use the canonical `from-parent` carrier owned by `multplx-domain::operational_input`, so the persistent sub-agent returns terse answers through status lines and detailed answers through docs plus status pointers instead of replying only in its own chat.
The parent guards every marked request against a missing correlated report without reading the persistent sub-agent's conversation; `multplx-domain::lifecycle::pending_reply` owns the correlation, recovery, escalation, and retention contract.
Explicit backend-target sends and direct human typing stay unmarked, so human intervention in a persistent-sub-agent pane remains conversational.
After seeding a persistent sub-agent, `mx-backlog-handoff.sh` validates the system-specific handoff, then atomically routes already-judged in-scope queued item moves through the owned backlog library so the domain queue starts in the right place.
Idle persistent-sub-agent panes are healthy; teardown is explicit and refuses while the persistent-sub-agent home has in-flight work unless the human has approved discard with `--force`.

Persistent-sub-agent homes converge conservatively to the primary's version and declared inherited local material at launch and during locked session start.
[Configuration](configuration.md#persistent-home-inheritance) owns the full guarded sync, propagation, nudge, and mid-session local-material push contract.

Persistent sub-agents can run on a different verified harness than their child sub-agents.
`config/standing-agent-harness` controls persistent launch defaults, with `config/persistent-subagent-harness` and `config/daemon-harness` retained as legacy aliases, and may carry model and effort tokens as `<harness> [<model>] [<effort>]` on the first non-empty, non-comment line.
A bare harness line remains harness-only, so existing `config/daemon-harness` files keep their previous behavior.
When the harness token is unset or `default`, launch falls back to `config/actor-harness`, then to the primary's own harness, and the model and effort tokens are ignored.
Those optional tokens are re-read on every persistent-sub-agent spawn or respawn and are overridden by explicit per-spawn `--model` or `--effort` flags.
An explicit per-spawn verified harness does not inherit model or effort tokens from the selected standing-agent harness configuration.
`config/actor-harness` remains the sub-agent harness alias and is inherited into persistent-sub-agent homes.
`config/actor-dispatch.json` is inherited too; persistent sub-agents use the same natural-language dispatch profiles when spawning their own child sub-agents.
[Configuration](configuration.md#persistent-home-inheritance) owns the complete inherited-local-material allowlist and propagation contract.

The `data/agents.md` line contract (also used by existing `data/daemons.md` layouts) is owned by the [route schema](configuration.md#persistent-sub-agent-routes-datadaemonsmd), and the persistent-sub-agent compatibility environment variables are documented in [configuration.md](configuration.md).

## Project modes are explicit

`data/projects.json` records canonical project and checkout identity, ownership and publication destination; `data/projects.md` remains the legacy mode reader.
Historical `+yolo` values grant no merge authority, and legacy deep-review mode does not select a new review run implicitly.
Implementers publish task branches and open or update PRs with ordinary authentication.
Optional review evidence and actual checks remain bound to their exact commit and accepted scope; publication does not imply readiness or a merge.
`local-only` projects retain their local outcome without inventing a remote.
When a selected delivery path calls for a diff, the Rust-default `bin/mx-review-diff.sh` boundary refreshes the authoritative base and, when task meta records `pr=`, always fetches and compares against `refs/pull/<n>/head` by default (recorded `pr_head=` is only an offline fallback) before falling back to the local branch with a warning.
The gate persists private restart-safe state under `state/<id>.gate/`, including its sanitized intent, run record, findings, harness session ids, and command output.
It never stores validation evidence in the project branch.
Repeat-safe publication is owned by the Rust command boundary entered through `bin/mx-deliver.sh` and described in [delivery.md](delivery.md).
It reconciles the task branch and canonical PR before retrying uncertain actions, and records directly opened PRs through the same PR owner.
PR merges belong to humans; `bin/mx-pr-merge.sh` is a human-shell helper and refuses known agent sessions.
It accepts only canonical GitHub PR identity and does not expose standing, yolo, merge-red, auto-merge or merge-queue authority to agents.
`multplx-domain::review_delivery` owns canonical GitHub identity reconstruction, exact SHA and ref validation, closed delivery and poll schemas, no-follow private-file reads, and the inert intent sanitizer.
Fixed shell filenames remain available where existing homes or host integrations require a pathname, and they delegate to the Rust command boundary.
Teardown is fail-closed for delivery worktrees: dirty or uncertain work stays retained, committed work must be landed, and the exact allocation token must pass safe release and prune checks.
The `mx teardown --help` contract and [`bin/mx-teardown.sh`](../bin/mx-teardown.sh)'s compatibility header describe the landed-work proofs, PR-discovery fallback, and stale-lock recovery procedure implemented by the Rust lifecycle layer.

## Project memory belongs to projects

Durable project-intrinsic agent knowledge lives in each project's committed `AGENTS.md`, with `CLAUDE.md` as a symlink.
Implementation briefs prompt sub-agents to create or update those files through the normal delivery path; `data/projects.md` stays a thin private registry.
Each project `AGENTS.md` carries a short `## Maintaining this file` self-governance section; `multplx-domain::lifecycle::ensure_agents` owns the canonical wording and injects it idempotently when creating the skeleton, promoting an existing `CLAUDE.md`, or reconciling an existing `AGENTS.md` that still lacks it.
It refuses a case-variant real memory file such as a lowercase `agents.md`, whose `CLAUDE.md` symlink would carry an uppercase literal target that dangles on a case-sensitive filesystem, and surfaces the mismatch for manual reconciliation.
[Configuration](configuration.md) owns private storage locations; the optional [stow reference](../cli/Runtime/.agents/skills/stow/SKILL.md) describes inspect-before-update mechanics.

## Operational memory routing

`/stow` sweeps the current session for durable knowledge that only exists in conversation and routes each finding to the most specific disk home.
Home-domain human preferences go to `data/maintainer.md`, cross-domain shared human preferences go to the primary home's `data/maintainer-shared.md`, system-local operational facts and gotchas go to home-local `data/learnings.md`, project-intrinsic knowledge can remain in task artifacts or appropriate scoped project documentation, and task-scoped notes or undone next steps go to the backlog.
Memory writes use inspect-then-update: read the current destination first, then rewrite or prune matching bullets or notes in place instead of appending by default.
Task-scoped notes use `bin/mx-backlog.sh show <id>` followed by `bin/mx-backlog.sh update <id> --body-file <path>`, adding `--archive-body` when the prior body should remain recoverable.
Generalizable orchestrator knowledge goes to shared tracked docs through the normal PR pipeline; the orchestrator-internal `/stow` deliberately never stores findings in either skill directory.

## Local clones stay fresh

The locked session-start bootstrap step, PR-based teardown, and merged-PR wake handling refresh remote-backed project clones when the clone is safe to move.
Wake-time refreshes can target a single clone by project name, so the primary home also catches up when a persistent sub-agent reports a merge from its own home.
Clean default-branch clones fast-forward to `origin/<default>`, and a clean detached HEAD that holds no unique commits is re-attached to the default branch before the same fast-forward path runs.
Dirty clones, non-default branches, detached HEADs with unique commits, diverged defaults, and default branches checked out in another worktree are reported as `STUCK:` with their behind count and left untouched.
Fetches blocked by an orphaned `.git/packed-refs.lock` use bounded retries and remove the lock only when the shared staleness proof can prove it abandoned; [configuration.md](configuration.md#toolchain) owns the recovery details and tuning knobs.
Local-only projects, clones without an origin remote, and fetch failures remain benign skips.
The refresh also prunes local branches whose remote is gone and that no worktree still needs.

## Self-updates stay safe

`/updatemultplx` fast-forwards the running Multplx repo and registered persistent-sub-agent homes from `origin`, then re-reads updated instructions and nudges updated persistent sub-agents without touching project clones.
The update is fast-forward only: dirty, diverged, offline, and off-default targets are reported and left untouched.
The origin-based updater and the local persistent-sub-agent sync share the same guarded fast-forward helper; only the origin mode fetches.
The update command owns mechanics; the optional [updatemultplx reference](../cli/Runtime/.agents/skills/updatemultplx/SKILL.md) provides discovery.

## Restart-proof

System state lives in each task's session-provider backend (tmux by default, cmux when selected or auto-detected), private `state/<id>.gate/` deep-review records, status event logs, local markdown under `data/` including `data/maintainer.md`, `data/maintainer-shared.md`, and `data/learnings.md`, and persistent-sub-agent homes.
At session start, confirmed-dead persistent-sub-agent endpoints are closed and relaunched through the same compatibility spawn path, while ambiguous liveness reads are left untouched to avoid duplicate supervisors.
Use `/stow` before an intentional reset when the conversation may hold durable knowledge that has not yet been written to disk; after that, the next orchestrator session can reconcile and carry on.

## Development notes

The current watcher reliability work combines always-on bash triage with a durable queue for actionable wakes, a race-proof singleton lock, duplicate self-eviction, drain-time liveness assertion, and a self-verifying tracked-child arm wrapper.
The presence-gated service daemon (`bin/mx-supervise-daemon.sh`) provides walk-away supervision via the `/afk` skill while reusing the same shared wake classifier as the always-on watcher.
