# Multplx documentation

Start with the [product overview](../README.md) or [your first task on Mac](mac-getting-started.md).
The native workspace and the CLI have separate setup and runtime instructions.

## Develop Multplx

- [Vision](../VISION.md) explains why agents choose their own methods and the runtime owns coordination.
- [Contributor guide](../AGENTS.md) covers core behavior, focused changes, tests and visual evidence.
- [Build and verification](../CONTRIBUTING.md#local-preflight) covers local preflight, [Mac evidence for every PR](../CONTRIBUTING.md#native-verification) and [native builds](../CONTRIBUTING.md#native-mac-builds).
- [Instruction ownership](architecture.md#instruction-ownership) maps the repo guide, [Mac instructions](../macos/Runtime/AGENTS.md), [CLI operating contract](../cli/Runtime/AGENTS.md) and [CLI skills](../cli/Runtime/.agents/skills/).

## Mac workspace

- [Your first task in Multplx for Mac](mac-getting-started.md) walks you through sign-in, your first message and where to find replies.
- [Multplx for Mac](mac-app.md) covers source installation, the standalone app, provider limits and update recovery.
- [Create a custom widget](mac-app.md#create-a-custom-widget) explains how to request a widget, revise it from another chat and manage it in Settings.
- [Secrets](mac-app.md#secrets) explains how to save a credential, review agent requests and connect a private widget feed.

## Command-line workspace

- [Getting Started](getting-started.md) takes a new operator from installation to a safe first orchestrator request.
- [Human command reference](commands.md) collects install, workspace, project, task, coordinator, workflow, dashboard and recovery commands.
- [User guide](user-guide.md) explains practical project, task, scoped coordinator, workflow, delivery, visualization, and recovery operations.
- [Architecture](architecture.md) explains the maintainer, orchestrator, sub-agent, scoped coordinator, persistent sub-agent, service daemon, worktree, supervision, and delivery model.
- [Workspace entry and local projects](workspace-entry.md) covers one chat, optional discovery, local reuse, terminal intake and connection limits.
- [Configuration](configuration.md) owns `MX_HOME`, local settings, harness selection, dispatch profiles, capacity, and the universal toolchain.
- [Sub-agent records](subagent-model.md) explains task, attempt, accepted brief, project and checkout identity and the lean compatibility boundary.
- [Operational-home migration](state-migration.md) explains inspect, apply, rollback, compact restart context and exact legacy worktree transfer.
- [Delivery](delivery.md) explains branch publication, revision-bound evidence and human-only PR merges.

## Operate Multplx

- [System doctor](doctor.md) lists health checks, severities, and the two proof-bound repairs.
- [Live system dashboard](viz.md) covers the disposable read-only `mx-viz` view.
- [vplan review artifacts](vplan.md) covers one-shot annotated HTML reviews.
- [Workflow definitions and runs](workflows.md) owns the declarative workflow schema and lifecycle.
- [Maintainer-scoped exceptions](maintainer-overrides.md) explains exact one-use authority, truthful exceptional outcomes, and the boundary registry.
- [Pi Calm mode](calm.md) describes the optional Pi-only presentation toggle.
- [The `bin/` toolbelt](scripts.md) is a concise compatibility-path index; release-command `--help` and the named Rust modules own exact mechanics.
- [Task journal events](journal-events.md) defines the best-effort event vocabulary used by `mx-timeline`.

## CLI runtime backends

- [tmux](tmux-backend.md) is the verified reference backend and the baseline for persistent sub-agent homes.
- [cmux](cmux-backend.md) is an experimental macOS GUI backend.
- [Codex App](codex-app-backend.md) is not a selectable runtime backend; its page records the missing bridge and acceptance boundary.

## Safety and supervision

- [Native session-start nudge](sessionstart-nudge.md), [turn-end guard](turnend-guard.md), and [watcher continuity](watcher-continuity.md) explain the primary supervision chain.
- [Watcher arm guard](arm-pretool-check.md) and [cd guard](cd-guard.md) document the primary-session safety seatbelts.
- [Delegation and native observation](subagent-guard.md) explains managed defaults, explicitly selected native capability, lifecycle evidence and session-bound recovery limits.
- [Durable coordination](durable-coordination.md) describes wake handling, task-scoped messaging and repeat-safe terminal requests.
- [Decision hold lifecycle](decision-hold-lifecycle.md) explains how unresolved maintainer decisions survive teardown.
- [Guard verification](verification/guards.md) holds current cross-harness empirical proof for those safety mechanisms.
- [Orchestrator contract verification](verification/orchestrator-contract.md) records instruction discovery, delivery packaging and bounded behavioral trial evidence.
- [Agent contract friction](verification/agent-contract-friction.md) distinguishes coordination instruction gaps, command usability defects and application scope limits from the October 2026 native trials.
- [Supervision verification](verification/supervision.md) and [runtime backend verification](verification/runtime-backends.md) hold the other active version-scoped evidence.
- [Launcher verification](verification/launcher.md) records global path, shell, lock, harness, and performance evidence.
- [Rust port final cutover](verification/rust-port-final-cutover.md) records the Portion 13 full-suite, isolation, fresh-session, dependency, and performance closeout evidence.
- [Cursor CLI verification](verification/cursor-cli.md) records the pinned live adapter matrix and explicit unsupported boundaries.

## Contribute and maintain

- [Contributing](../CONTRIBUTING.md) covers the contribution workflow, repository conventions, and test entry points.
- In a source checkout, `sdk/widgets/README.md` covers the widget API, TypeScript and local checks.
- [Documentation audiences](documentation-audiences.md) owns placement policy and the machine-consumed maintained-surface inventory.
- [Upstream review](upstream.md) owns the fork point, relevance map, review cursor, and review-and-reimplement process.
- [Test performance](mx-test-performance.md), [test isolation proof](mx-test-isolation-proof.md), [portable shards](mx-test-portable-shards.md), [Rust port final cutover](verification/rust-port-final-cutover.md), and [Pi Calm feasibility](calm-mode-feasibility.md) are maintained verification records.

## Reading paths

| Reader | Suggested path |
| --- | --- |
| New CLI operator | [Getting Started](getting-started.md) -> [User guide](user-guide.md) -> [Configuration](configuration.md) -> one backend guide -> [Delivery](delivery.md) |
| Day-to-day operator | [User guide](user-guide.md) -> [Doctor](doctor.md) -> [mx-viz](viz.md) -> [vplan](vplan.md) or [Workflows](workflows.md) |
| Contributor | [Contributor guide](../AGENTS.md) -> [Contributing](../CONTRIBUTING.md) -> [Architecture](architecture.md) -> the relevant mechanism page |
| Maintainer validating a guarantee | The relevant page under [guard](verification/guards.md), [supervision](verification/supervision.md), backend, or test verification |

Maintained prose is audience-classified in [`documentation-audiences.json`](documentation-audiences.json).
