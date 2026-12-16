<h1 align="center">Multplx</h1>

<h3 align="center">One conversation. Parallel agents. Durable coordination.</h3>

<p align="center">
  <a href="./LICENSE"><img alt="License" src="https://img.shields.io/github/license/KashyapTan/Multplx?style=for-the-badge&label=License"></a>
  <a href="https://github.com/KashyapTan/Multplx/actions/workflows/ci.yml"><img alt="CI" src="https://img.shields.io/github/actions/workflow/status/KashyapTan/Multplx/ci.yml?branch=main&style=for-the-badge&label=CI"></a>
  <a href="https://github.com/KashyapTan/Multplx/stargazers"><img alt="Stars" src="https://img.shields.io/github/stars/KashyapTan/Multplx?style=for-the-badge&label=Stars"></a>
</p>

<p align="center">
  <a href="./docs/getting-started.md"><img alt="Get Started" src="https://img.shields.io/badge/Get%20Started-0f172a?style=for-the-badge&logo=bookstack&logoColor=white"></a>
  <a href="./docs/README.md"><img alt="Documentation" src="https://img.shields.io/badge/Documentation-1d4ed8?style=for-the-badge&logo=gitbook&logoColor=white"></a>
  <a href="./CONTRIBUTING.md"><img alt="Contributing" src="https://img.shields.io/badge/Contributing-0f766e?style=for-the-badge&logo=github&logoColor=white"></a>
</p>

---

## Multplx

An open-source workspace for coordinating AI agents across your repositories through **one main conversation**.
Ask for a bug fix, a research task and a review together.
The orchestrator delegates work, tracks ownership and brings decisions back to you.
Only humans merge pull requests.

## Getting started

### Native Mac app

Follow [Your first task in Multplx for Mac](./docs/mac-getting-started.md) to sign in, send a request and find your agents on the graph.
The standalone Mac build includes a private host and works without public commands, terminal setup or Homebrew.
The supported Codex, Claude Code and Cursor Agent packages require Apple silicon.
Account, model and service access are checked separately.
See [Multplx for Mac](./docs/mac-app.md) for availability, first use, background work and recovery.
A development build does not establish a signed public release.

### Command-line workspace

[Getting started](./docs/getting-started.md) covers the separate compatibility installation on macOS and Linux, prerequisites, first task and upgrades.
Use [the user guide](./docs/user-guide.md) for day-to-day CLI work and [the command reference](./docs/commands.md) for exact examples.
The CLI uses its own operational home, provider configuration and terminal backends.
The Mac app can reuse an eligible Codex or Claude CLI profile with your permission.

## How work moves

- **One chat across projects** - Ask for independent work across registered repositories.
- **Isolated worktrees** - Implementers start from a committed revision and preserve the original checkout.
- **Visible ownership** - Follow coordinators and workers and see which assignment needs a decision.
- **Durable coordination** - Review queued work, questions and results after an interruption.
- **Evidence** - Check exact commits, tests and limitations before reviewing a proposed change.

A saved request can still be waiting for a prerequisite or available capacity.
A retained session does not guarantee unattended completion.

## CLI dashboard

The [MX Viz dashboard](./docs/viz.md) shows the CLI's agent graph and assignment details.
This example uses synthetic data.

![MX Viz agent graph](./docs/images/mx-viz-agent-graph.png)

## Documentation

| Document | Description |
| --- | --- |
| [Documentation index](./docs/README.md) | Full documentation map and reading paths |
| [Getting started](./docs/getting-started.md) | Installation, first task, upgrades and uninstall |
| [Human command reference](./docs/commands.md) | Features, commands, examples and terminal keys |
| [User guide](./docs/user-guide.md) | Everyday project, task, coordinator and recovery workflows |
| [Workspace entry](./docs/workspace-entry.md) | Launch from anywhere and use one shared conversation |
| [MX Viz](./docs/viz.md) | Task portfolio, agent graph and artifact browsing |
| [Configuration](./docs/configuration.md) | Toolchain, dispatch, paths and local settings |
| [Workflows](./docs/workflows.md) | Reusable stages and explicit human decisions |
| [Worktrees](./docs/worktrees.md) | Allocation, isolation and cleanup |
| [Scoped coordinators](./docs/scoped-coordinators.md) | Project and idea coordination with nested workers |
| [Delivery](./docs/delivery.md) | Evidence, PR publication and completion semantics |
| [Architecture](./docs/architecture.md) | Runtime ownership, supervision and state |
| [Contributing](./CONTRIBUTING.md) | Development workflow and validation |

Documentation ownership is defined in [Documentation audiences](./docs/documentation-audiences.md).

---

## Contributing

Contributions are welcome.
Read [Contributing](./CONTRIBUTING.md) before opening a PR.

---

## License

[MIT](./LICENSE)

---

## Sponsor

<a href="https://github.com/sponsors/KashyapTan">
  <img src="https://img.shields.io/badge/Sponsor-%E2%9D%A4-ea4aaa?style=for-the-badge&logo=github-sponsors&logoColor=white" alt="Sponsor KashyapTan">
</a>
