# Multplx vision

Multplx aims to make sustained work with a team of AI agents practical from one responsive native Mac workspace.
The human directs the work through the orchestrator and can inspect individual assignments when useful.
A small 3D agent graph, the composer and recent conversation share Home so that the state of the team stays visible while the user works.

## Product direction

Keep common actions close and reveal detail on demand.
The graph gives a sense of ownership and progress.
Tasks, agent conversations and Inbox provide the details needed to act.
Questions should reach the person who can answer them and return to the right assignment.
Provider tool approvals require their own controls.
A saved message, a delivered answer and a completed task are different states.

The orchestrator coordinates, delegates, handles ordinary blockers and validates results.
Scoped sub-orchestrators manage a bounded branch of work.
Workers choose their methods and describe their findings in their own words.
Direct conversations help resolve local questions while the shared Inbox keeps decisions and outcomes visible.
Progress should remain useful through interruptions and resumption.

The runtime owns durable task identity, assignment and attempt ownership, dependencies, evidence and recovery.
Git worktrees isolate project changes from the original checkout.
Isolation alone does not restrict provider permissions.
Make model choice, account access and permission scope visible to the user.
Provider limits and availability can still block a turn.

Native sessions use the app's private host and do not require a terminal or Herdr.
The standalone Terminal and Browser are optional tools.
The compatibility CLI has separate configuration, state and backend requirements.
Background continuity depends on the installation and verified host state.
See [Multplx for Mac](docs/mac-app.md) for current capabilities and limits.

## Architecture

The Swift app owns the native workspace and presentation.
The private Rust host exposes typed operations and coordinates runtime state.
The Cargo workspace contains the `mx` CLI and shared domain behavior in `crates/`.
Shell scripts under `bin/` provide compatibility and host integration.
The filesystem state store supports durable coordination and recoverable mutations.
Keep ownership and permission checks at the runtime boundary and preserve existing task identities across recovery.
See [Architecture](docs/architecture.md) and [the accepted architecture contract](porting.md) for the CLI and shared runtime design.

## Developing Multplx

Read [Contributing](CONTRIBUTING.md) for build and verification commands.
The root [operating contract](AGENTS.md) governs the repository's agents.
The [private runtime contract](macos/Runtime/AGENTS.md) serves the Mac host's role-specific sessions.
Keep each contract aligned with its own runtime.

This development checkout is not an operational home.
For development, do not run Multplx session start in this checkout or use private homes as test fixtures.
Preserve unrelated changes and user data.
Do not inspect or use the local `firstmate/` directory.
Use disposable fixtures for tests and keep signing credentials out of pull requests.

For native work, use the focused host and Swift checks and bundle validation in [Native Mac builds](CONTRIBUTING.md#native-mac-builds).
For shared runtime changes, build the release binary before behavior tests.
Run `target/release/mx doc-audience-check` for maintained prose.
Record the checks actually run and distinguish controlled fixtures from live provider, signing and installed-system evidence.
The protected distribution build requires signing and notarization credentials.
A successful local build does not establish public distribution readiness.
