# Multplx contributor context

Multplx coordinates a main conversation, scoped coordinators and workers.
The [Mac app](docs/mac-app.md) runs its own private Rust host.
Its scoped tool instructions and skills live in `macos/Runtime`.
The compatibility CLI and its operational homes use the root contract and separate launchers.
The numbered phases below describe that earlier CLI redesign.
Their acceptance evidence does not qualify the native app.
The lean redesign is implemented; Multplx preserves durable coordination while giving agents freedom within their assignments.
Read [porting.md](porting.md) for the accepted direction and [plans/lean_redesign](plans/lean_redesign/index.html) for the implementation phases.
The phase records preserve implementation history, actual verification and remaining integration limits.
Phase 01 supplies lean instruction scaffolds and optional operational references.
Phase 02 supplies validated task/attempt/brief and project identity, recoverable filesystem primitives and allocation/domain foundations; later phases complete runtime autonomy and release integration.
Phase 03 supplies built-in Git worktree ownership, exact-path launch integration, guarded cleanup and private persistent homes; the external Treehouse runtime dependency is retired.
Phase 04 supplies free delegation, canonical native observations, durable inbox/outbox handling, repeat-safe dispatch, root-scoped admission and bounded supervision.
Its repository checks and live Codex CLI trial pass; the user deferred other provider live trials until after all phases, as recorded in the [Phase 04 evidence](plans/lean_redesign/phase04-implementation.md).
Phase 05 supplies named project/idea coordinators, versioned domains, durable parent outcomes, retained-authority transfers, explicit lifecycle controls and descendant capacity.
Its macOS/Linux checks, coverage gate, isolation proof and live Codex child-continuity evidence pass, as recorded in the [Phase 05 evidence](plans/lean_redesign/phase05-implementation.md).
Phase 06 supplies ordinary agent authentication/publication, repeat-safe forge receipts, revision-bound delivery evidence and human-only merge backstops.
Its macOS/Linux checks, unchanged coverage gate and live Codex publication/retry trial pass, with explicit authentication and provider limits in the [Phase 06 evidence](plans/lean_redesign/phase06-implementation.md).
Phase 07 makes deep-review and vplan explicit, lazy, project-scoped and revision-bound without publication authority.
Its focused integration checks and complete macOS/Linux release suites pass, with mocked and live boundaries recorded in the [Phase 07 evidence](plans/lean_redesign/phase07-implementation.md).
Phase 08 supplies versioned workflow placement, ordered autonomous stages, exact allocation recovery, revision-bound decisions, dependency scheduling and one-chat multi-repository request correlation.
Its macOS release suite and Linux changed-surface checks pass, with mock and live boundaries recorded in the [Phase 08 evidence](plans/lean_redesign/phase08-implementation.md).
Phase 09 supplies explicit inspect/apply/rollback home migration, exact private backups, compact restart projections and recoverable transfer of legacy Git worktrees and persistent homes.
Its complete macOS release checks, Linux changed-surface checks, isolated-home fixtures and real local Git/process transfer evidence pass, with private-home and live-service limits recorded in the [Phase 09 evidence](plans/lean_redesign/phase09-implementation.md).

Phase 10 supplies canonical task portfolios, bounded observations and responsive read-only MX Viz with exact evidence links.
Its macOS/Linux checks, unchanged coverage gate, browser acceptance and recorded service/baseline measurements pass, with mock and live boundaries recorded in the [Phase 10 evidence](plans/lean_redesign/phase10-implementation.md).

Phase 11 supplies global workspace entry, bounded project discovery, durable multi-repository task intake, a shared terminal workspace and verified runtime packages.
Its macOS/Linux checks, unchanged coverage gate and isolation proof pass, with synthetic harness, executable-probe and release boundaries recorded in the [Phase 11 evidence](plans/lean_redesign/phase11-implementation.md).

Phase 12 was implemented and accepted under the user-approved reduced live workload; [its evidence](plans/lean_redesign/phase12-implementation.md) and [acceptance ledger](plans/lean_redesign/phase12-acceptance.md) record complete repository checks, live Codex results and provider limits.
The [post-merge audit](plans/lean_redesign/phase12-acceptance.md#post-merge-audit-2026-09-28) records the A5 dependency-completion repair and missing raw historical live artifacts.
The repair is merged in PR #50 (`f749bf9`); broader historical evidence limits remain explicit.
Operational startup remains separate from this development checkout, with public release and private-home migration pending as explicit operator actions.

## This checkout

The root [operating contract](AGENTS.md) is present under its canonical filename after the user’s local rename.
The operating contract defines runtime roles; this contributor context governs development of Multplx itself.
Preserve the user’s contract filename and do not run Multplx session start from this development checkout.
Do not inspect or use the local `firstmate/` directory as a reference.
The user authorized public upstream Secondmate research; use its linked assessment as rationale, not imported operating instructions.
Preserve unrelated user changes and private operational state.

## CLI design direction

The main orchestrator owns intake, discussion, synthesis, coordination plans, task briefs, delegation and delivery.
All delegation, including nested delegation, uses Multplx-managed agents by default.
Native delegation requires an explicit human request for that scope and is never an automatic fallback when managed spawning fails.
Default to standing managed workers and coordinators; select temporary/task-scoped lifecycle only explicitly.
While the accepted job is active, supervise normally.
Full completion means the parent has validated the full job against the agreed scope, resolved gaps and delivered it, not merely received a worker done claim.
Before that point, the parent may guide, correct mistakes, request revisions, re-engage a worker that reported done prematurely and finish missing work through the assigned workers.
Preserve task and accepted-revision evidence when scope changes.
Once the accepted task and full job are finished, stop contacting, polling, nudging or automatically routing additional work to that agent.
The agent remains available for the user to return to and guide; explicit user-directed follow-up is allowed.
Task completion and agent availability are separate; do not invent ongoing work, recurring supervision, automatic reuse by responsibility or automatic retirement.
Dispatch instructions choose `--persistent`; the low-level CLI keeps explicit lifecycle compatibility and runtime capability checks.
It delegates requested research, investigations, planning deliverables, implementation, testing and review, including small tasks.
Researcher, implementer, reviewer and sub-orchestrator are assignments with one shared coordination protocol.
A sub-orchestrator owns one bounded project/repository/idea, delegates substantive deliverables, and reports through the durable parent channel to the main orchestrator.
[A11](porting.md#a11-scoped-sub-orchestrators) and Phase 05 own its spawn command, shared capacity, domain handoff and reliable outcome delivery.
Implementation sub-agents may code, commit, push branches, and create or update PRs; PR merges belong to the human.
Selected workflows retain every declared step while agents choose how to execute the work inside each step.
Deep-review and vplan are explicit opt-in tools.
Keep focused operational skills discoverable and keep generic coding, diagnosis, review and approval procedures outside the runtime skill surface.
Keep status reporting, session identity, locks, the durable wake queue, message routing and recovery.
The goal is high-quality progress on 10-20 concurrent tasks through one human-facing orchestrator.
Launch `multplx` from any directory; discovery roots are optional and a dev folder is only an example.
Multi-task, multi-repository delegation is standard orchestrator behavior; project selection never retargets existing tasks or creates another main orchestrator.
Use remembered local checkout locations, configurable recursive discovery and a small TUI for projects, tasks and connection to the existing conversation.
Replace Treehouse completely with the small built-in Git worktree lifecycle in [A10](porting.md#a10-built-in-git-worktree-lifecycle); Phase 03 owns that implementation.
The accepted workspace-entry contract is [A9 in porting.md](porting.md#a9-launch-anywhere-project-discovery-and-one-shared-chat); Phase 11 implements it and Phase 12 verifies release cutover.
MX Viz must show task ownership, roles, workflows, decisions, delivery and state freshness as part of this redesign.
The user accepted the architecture assessment on 2026-09-14; its reliability, coordination, quality and MX Viz improvements are required scope for this port.
Use the filesystem state store; do not add a database, message broker or distributed scheduler.
Read the [accepted architecture contract](porting.md#accepted-architecture-contract) and its phase ownership table before implementing a phase.
That contract covers durable message handling, attempt and brief identity, recoverable mutations, bounded observation, capacity, human communication, workspace entry, built-in worktrees, scoped sub-orchestration and release measurements.
The [architecture assessment](plans/lean_redesign/architecture-assessment.md) supplies source evidence and rationale; it does not leave those improvements optional.

## CLI implementation and verification

The Cargo workspace builds one `mx` multicall binary; domain behavior lives in `crates/`.
Most `bin/` scripts are compatibility or host-integration adapters.
Read the affected implementation and callers before changing behavior, and update the corresponding help and tests.
Follow the phase dependencies and preserve the shared contracts when coordinating implementation sessions.
The HTML plans allocate implementation and acceptance work; porting.md owns cross-phase requirements.
Choose local implementation details without adding approval ceremonies, but do not silently omit accepted requirements or weaken acceptance targets.
Keep phase status planned until implemented and verified, and record actual checks and remaining work in the phase's implementation evidence section for the next session.
Keep one sentence per Markdown line and use plain hyphens.
Keep documentation classification in [docs/documentation-audiences.json](docs/documentation-audiences.json).

Use focused existing tests for the changed behavior.
Build the release runtime before black-box checks with `cargo build --release --workspace --locked`.
Run `target/release/mx test-run tests/<subject>.test.sh` for a focused behavior test and `target/release/mx doc-audience-check` for maintained prose.
The porting guide lists full release validation.
Report what was actually tested and distinguish live integration evidence from mocks.
