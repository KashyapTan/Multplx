# Multplx vision

Multplx gives people one place to work with AI agents, from a single conversation to a team working across projects.
A user should be able to describe an outcome, see what is happening and step in when their judgment is needed.

## Give agents room to solve problems

Give each agent the goal, relevant context, tools and the limits of its authority.
Let it choose how to investigate, implement and verify the work.
Avoid turning one successful approach into a required workflow or adding a new role to handle one prompt.

For example, two agents changing opposite ends of an API can find each other and agree on the interface.
Their parent can point out the overlap when delegating.
The user should never have to draw a link before those agents can talk.

Multplx owns reliable communication, permissions, task identity and recovery.
An agent can choose its methods within that boundary.
A message saved locally, a reply delivered to a teammate and an assignment reported complete are different outcomes.
Preserve those distinctions through retries, provider changes and restarts.

## Make work easy to follow

- Start with the orchestrator to coordinate a team, or open an individual thread for independent work.
  An individual thread can delegate without reporting to the main orchestrator.
- Keep ownership, activity and requests for input visible in the graph and thread view.
  Let people inspect a conversation, ask a question in Side Chat or bring another thread into scope by reference.
- Route questions, answers, approvals and results to the right person or agent.
  Keep account choice and permission scope clear across Codex, Claude Code and Cursor Agent.
- Keep everyday controls small and recognizable.
  Show details on demand and let users extend the workspace with their own widgets.

See [Multplx for Mac](docs/mac-app.md) for supported features, setup and limits.

## Put reliability in the runtime

The Swift app presents the workspace and talks to a private Rust host.
The host owns native MCP tools, provider connections, task routing, persistence and recovery.
Git worktrees isolate project edits while the host and providers enforce permissions.
The separate CLI uses its own launcher, operational home and provider hooks.
See [Architecture](docs/architecture.md) for boundaries and [Configuration](docs/configuration.md) for CLI state.

## Developing Multplx

Read [the contributor guide](AGENTS.md) and [build and verification instructions](CONTRIBUTING.md).
The [Mac instructions](macos/Runtime/AGENTS.md) and [CLI operating contract](cli/Runtime/AGENTS.md) belong to their respective runtimes.
Opening the repository to work on Multplx assigns no operating role.

For development, do not run Multplx session start in this checkout or use private homes as test fixtures.
Preserve unrelated changes and user data.
Do not inspect or use the local `firstmate/` directory.
Use disposable fixtures and keep signing credentials out of pull requests.
Record what you actually tested, including where you used simulated providers.
A local build alone cannot establish signing, notarization or distribution readiness.
