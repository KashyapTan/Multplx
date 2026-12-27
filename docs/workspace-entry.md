# Workspace entry and local projects

This page covers the command-line workspace.
For native Mac onboarding, see [Multplx for Mac](mac-app.md).

One configured operational home and one main orchestrator conversation coordinate every selected repository.
The installed runtime supplies code and instructions, the operational home holds durable work, and optional discovery roots identify places to search.
These paths are independent of the directory from which `multplx` is launched.

[Getting started](getting-started.md) owns installation and first entry; [configuration](configuration.md) owns persistent settings.
The exact command grammar is available through `multplx --help`, `multplx projects --help` and `multplx task --help`.

## Provider usage

Run `multplx usage` or `mx usage --days 90 --json` for daily tokens, observed tool calls and dollar values.
The default is 30 UTC days including today, with a range of 1 to 365.
The command reads local files without starting a provider, reading credentials or sending requests.
If you [share a Codex or Claude CLI profile with the Mac app](mac-app.md#packages-and-sign-in), its saved chats can contribute to those totals.
Only aggregate data is returned.
It covers retained activity across projects and potentially multiple accounts on this machine.
A day with no records is omitted.

- Codex reads `sessions` and `archived_sessions` under `CODEX_HOME` (default `~/.codex`), including Zstandard-compressed JSONL.
  The latest recorded Codex limit snapshot supplies the [plan label](https://github.com/openai/codex/blob/main/codex-rs/protocol/src/auth.rs), percentage used and reset time when available.
  Check the observation time before relying on a limit, especially after a reset or account change.
  Repeated cumulative events are skipped and cached input and reasoning are counted once.
- Claude Code reads `projects` under `CLAUDE_CONFIG_DIR` (default `~/.claude`) and combines streamed blocks by assistant message ID.
- Pi reads `sessions` under `PI_CODING_AGENT_DIR` (default `~/.pi/agent`), including assistant messages and separate usage, compaction and branch summary entries.
- For Cursor, choose a CSV export from the [usage dashboard](https://cursor.com/dashboard/usage) in the Mac app’s Usage pane.
  The app keeps the selected export’s aggregates in memory.
  To inspect one file from the command line, use `MX_USAGE_CURSOR_CSV=/absolute/path/to/export.csv mx usage --cursor-only --json`.
  For automatic inclusion in command-line reports, save one export to `~/.cursor/usage.csv` (or `usage.csv` in `CURSOR_CONFIG_DIR`).
  Replace the file when refreshing so overlapping exports are counted once.
  The export needs a timestamped Date, Input (w/ Cache Write), Input (w/o Cache Write), Cache Read and Output Tokens columns.
  The optional Cost column supplies reported dollars.
  Cursor exports omit tool calls.

In JSON, `generated_at`, `observed_at` and `resets_at` are Unix seconds.
Each provider has a status, a note about coverage, any recorded limits and a `daily` list.
Input excludes cache reads and writes, which have separate counts.
Tool counts reflect logged invocations, including calls that failed.
Each event contributes to at most one dollar column.
Provider-reported values (`reported_usd`) take priority and can include Pi's estimates or Cursor's included usage.
Otherwise, `estimated_usd` gives the standard API equivalent for the recorded model, using [OpenAI](https://developers.openai.com/api/docs/pricing), [Anthropic](https://platform.claude.com/docs/en/about-claude/pricing) and [Composer 2.5](https://cursor.com/docs/models) prices checked on 2026-12-26.
This lets you compare usage across subscriptions and API accounts.
Estimates exclude service-tier and regional adjustments, tool fees, subscription fees and taxes.
Actual bills can differ.

Multplx prices individual observations before adding them to a UTC day.
The estimates reflect the [GPT-5.6 launch rates](https://openai.com/index/previewing-gpt-5-6-sol/), [July 30 Terra and Luna reductions](https://developers.openai.com/api/docs/changelog/) and [Sol promotion](https://community.openai.com/t/20-price-reduction-for-gpt-5-6-sol-api-codex-credits-and-chatgpt-work/1391726) from August 21 through November 29, 2026.
Other estimates use the published standard rates above, including for earlier activity.
Prompt length includes cache reads and writes when choosing long-context rates.
Combined requests can make that estimate less precise.
Cache writes use the short-lived rate unless a longer duration is recorded.
When a model or applicable rate is unknown, its tokens appear in `unpriced_tokens` and contribute no dollars to the estimate.

The scan visits up to 32,768 entries and reads recent files first, with a 6 GiB decoded budget, 2 MiB record limit and 250,000 events per provider.
The time budget for log scanning is eight seconds for Codex and four each for Claude Code and Pi.
Cursor accepts a single export up to 16 MiB.
An interrupted scan or invalid record can yield partial results.
Missing or unsupported data appears as unavailable when no usable observations remain.

## Local checkout lifecycle

Remember an existing checkout without cloning or moving it:

```sh
multplx projects register ~/dev/my-app --alias my-app
multplx projects list
multplx projects resolve my-app
```

Exact aliases, project and checkout identifiers, and validated paths select a known checkout.
Ambiguous names report candidate paths instead of choosing a clone by basename or remote URL.
Distinct clones retain distinct checkout identity; linked worktrees share repository identity while retaining separate checkout locations.
The registry revalidates location identity before dispatch and retains history when a checkout is missing or replaced.
A project context applies to the next request; changing it never rebinds accepted work.
Outside a repository, the launcher shows the workspace overview without silently selecting the last project.
Discovery does not execute repository instructions or register every result automatically.

Registration defaults to user-owned status.
Refresh does not fetch into, reset, stash or clean a borrowed checkout, and unregister removes only the remembered location.
Implementation uses an isolated allocation from an explicit starting commit through the [built-in worktree owner](worktrees.md).
Dirty working files are excluded from that committed base and remain untouched; discuss working changes explicitly rather than assuming they entered the task.
Remote-free repositories support local work, and unversioned folders do not gain Git, worktree or forge capabilities merely by appearing in discovery.

### Service groups

Open **Workspace settings** from the toolbar or press Command-comma on macOS.
In **Projects**, add a local Git folder or enter its absolute path.
The list includes every registered project and its checkouts, even without running tasks.
Use the small copy button beside a project name to copy its full checkout path.
A short identifier distinguishes repositories with the same display name and linked checkouts.
Search still matches full paths and aliases.
Choose **New group**, name the service, then use **Add** beside each checkout.
Select a group to add or remove members, rename it or delete it.
Removing a membership or deleting a group leaves the projects, files and accepted tasks intact.

The same catalog is available to every harness in the operational home.
For example, after registering three repositories with the aliases below, inspect their current bindings together.

```sh
mx project group create Checkout
mx project group add Checkout checkout-app
mx project group add Checkout checkout-config
mx project group add Checkout checkout-deploy
mx project group list
mx project group resolve Checkout
```

Group names are case-insensitive within their own namespace.
A checkout can belong to several groups.
Each group pins one exact checkout per project, so adding a linked worktree later cannot redirect a service.
Use the checkout ID when an alias or project name is ambiguous.
A moved checkout keeps its memberships through identity-checked repair, and forgetting a checkout removes its memberships.
Group resolution fails if any member is unavailable or replaced, or if the group is empty.
Use `mx project list` to inspect remembered locations and memberships even while a disk is disconnected.

`mx project resolve SELECTOR` keeps the single binding on stdout and reports matching groups on stderr.
`mx brief` and new coordinator charters include matching group names and only the selected checkout IDs.
A new private catalog inherits the group names and memberships for its explicitly selected checkouts only.
These are snapshots of the parent catalog at assignment time.
Group changes never revise an accepted brief, private home or domain.
Selecting a group grants no permissions and starts no agents.

For work across the service, resolve the group and use each authorized member's checkout and starting revision for a separate task.
For example, a Codex worker can update the app while a Claude worker checks deployment configuration in a different repository.
Keep each repository's instructions and delivery evidence with its own task.
For an explicitly requested [scoped coordinator](scoped-coordinators.md), pass one `--project CHECKOUT_ID` per selected member to `mx spawn ID --sub-orchestrator` with the accepted `--scope`.
This keeps the coordinator's project domain explicit even when the group later changes.

### Codex folder consent before delegation

Registering or selecting a checkout does not grant Codex folder consent.
Only if native review has not already been completed for this repository with the workers' `CODEX_HOME`, ask the user to run the exact command printed during registration or selection in their foreground terminal before starting workers:

```sh
multplx projects consent my-app --harness codex
```

This explicit foreground action revalidates the registered checkout and opens the installed native Codex UI at its canonical path, without supplying a model request or changing permission settings.
Run it with the same `CODEX_HOME` environment as the primary and workers; consent saved in another Codex home does not transfer.
Review the native folder prompt, then exit Codex with Ctrl-C at its empty prompt to return to your terminal.
Canceling grants no consent, and a successful process exit does not prove that a decision was saved.
Do not repeat known approval. A registration message or noninteractive refusal does not mean that an already reviewed repository needs another review.
If the checkout is already trusted, Codex may open directly at the empty prompt.
The primary conversation keeps its runtime directory, configuration, instructions and operational home.

Codex 0.162.1 resolves valid linked worktrees to their main repository for saved folder consent; approving the repository before concurrent workers start avoids their initial folder prompts when no exact worktree or working-directory trust entry overrides it.
A different repository still needs its own native review, including a project added after the primary conversation is already running.
Already-open consent dialogs may remain after another session approves the repository, so complete any outstanding review before fan-out.
Worker homes, project hooks and changed hook definitions can have separate native review requirements; folder consent does not approve them.
This command requires a human foreground terminal and refuses noninteractive calls, so agents must present it to the user only when review is outstanding, instead of launching a nested review session.
Multplx does not write provider trust entries, approve a parent directory, or infer consent from project registration.
The [official configuration reference](https://learn.chatgpt.com/docs/config-file/config-reference) describes saved project trust separately from permission settings.
The linked-worktree inheritance claim was checked against the [Codex 0.162.1 trust resolver](https://github.com/openai/codex/blob/rust-v0.162.1/codex-rs/git-utils/src/trust.rs) and fresh native CLI trials; it is not a promise about every provider version.

## Configured discovery

Roots are optional and persist under the operational home's `config/project-discovery.json`.
The derived cache at `data/project-discovery-cache.json` contains results, scan progress, observation time and errors; it is not the project registry.
For example:

```sh
multplx projects roots add ~/dev --depth 6
multplx projects roots list
multplx projects discover --refresh
multplx projects configure --no-follow-symlinks --exclude node_modules --exclude target
```

Depth is bounded, overlapping roots and symlink aliases are deduplicated, and Git internals are excluded.
Supplying exclusions replaces the configured list; follow-symlink traversal is explicit and detects cycles.
Cached results remain available while a refresh runs.
Missing roots and folders without a usable Git commit retain visible capability limits.
Use `multplx projects roots remove PATH` to stop discovering a root.
A moved checkout can be repaired with `multplx projects repair CHECKOUT_ID PATH` only when its recorded identity matches; a replacement repository is not a move.

## One conversation and durable requests

An ordinary chat request can include independent work in several repositories:

```text
Implement feature A in repo-one, investigate issue B in repo-two, and research feature C in repo-three.
```

Each accepted item retains its own project, checkout, starting revision, scope, dependencies, evidence and delivery outcome.
An ambiguous item needs clarification without blocking independent items.
The [durable coordination owner](durable-coordination.md) distinguishes accepted, delivered, acknowledged, answered and completed requests.
A terminal receipt establishes durable intake, not a running implementation or a completed task.

```sh
multplx task --project my-app --request-id login-1 --batch-id release-1 "Fix login"
multplx chat codex
```

Repeat the same `--request-id` and immutable request fields after an uncertain submission.
Use separate request IDs with one `--batch-id` for independent items; changed input under an accepted identity refuses.
`--start REVISION` selects a different committed base, and `--domain COORDINATOR` routes to an explicitly recorded domain that contains the project.

The launcher remembers an explicitly selected supported harness.
A second terminal connects through the recorded route when supported; otherwise it shows the existing conversation route and leaves durable submission available.
It never replaces a live owner merely because attachment is unavailable.
Dead-owner reconciliation preserves queued requests and independent children.
State recovery does not promise restoration of a provider transcript that the provider cannot resume.

### Managed Codex conversations

CLI-managed Codex conversations use the launcher's own Codex app server.
The launcher verifies the provider executable and process lifetime, private Unix socket, Codex home, workspace and exact thread ID.
It loads the thread, starts the normal Multplx startup turn and waits for the native SessionStart hook before exposing the route.
Use the foreground Codex console for initial sign-in and native hook review in the same workspace and `CODEX_HOME`, then exit it before starting a managed conversation.
Review any startup approval in the verified CLI frontend.

To move a saved Codex conversation, finish its current turn and any approval or queued input, then exit its original terminal.
For the CLI's own managed route, run `multplx chat codex --mx-app-server THREAD_ID` in the foreground.
This command refuses to move an active writer, a thread still loaded by the default Codex daemon, a different workspace, or an unresolved native wake receipt.
The CLI owner is independent of the standalone Mac app.
Use `multplx chat codex --mx-codex-console` for a terminal client on the same private socket.
Exit the other console before switching frontends so one client handles approvals.
Use `multplx chat codex --mx-codex-stop` to stop the verified idle owner without discarding its saved history or durable work.

The watcher sends pending wakes to the same thread and socket.
A native submission receipt records delivery to Codex.
Only the normal durable wake disposition and acknowledgement settle the Multplx event.
Retained or uncertain native submissions require reconciliation before handoff.
See the [launcher verification record](verification/launcher.md#managed-codex-owner) for the tested CLI and fixtures.

## Terminal workspace

`mx viz` or `multplx viz` opens the dashboard for that same configured home from any directory; the workspace's `v` key opens its returned URL as well.
Use `mx viz --no-open` to print the URL without opening a browser.
Bare `multplx` opens the terminal workspace, while `multplx workspace --plain` provides a noninteractive view.
The workspace displays projects, cross-repository tasks, pending decisions, current context and connection state.
Its task and domain facts come from the same canonical projection as CLI status and [MX Viz](viz.md).
Search and selection are presentation state; the terminal interface has no separate model, task store or workflow engine.
Closing it leaves independent work running.
Use `multplx chat codex` to go straight to the orchestrator conversation without opening the dashboard.

Use `Tab` to switch between projects, tasks, decisions and domains.
Arrow keys or `j`/`k` move within a view, `/` searches projects, `t` enters task text for a selected project, `r` refreshes discovery and task state, `c` enters chat, `v` opens MX Viz and `q` leaves.
The mouse wheel moves through the current list; `Ctrl+C` also exits while editing text.
The screen adapts to terminal size and preserves selection as cached discovery results change.
Interactive rendering uses [Ratatui](https://ratatui.rs/) with Crossterm for terminal events.
It uses the terminal's alternate screen, keeping dashboard redraws out of normal shell scrollback, and restores the shell screen when leaving the workspace.
Task observation age stays visible between explicit refreshes.
Discovery progress and unavailable observations remain visible while known projects and chat entry stay usable.
`multplx shell` retains explicit shell activation, including the existing named-harness shims.

## Scoped coordinators

Project selection never creates a coordinator.
Use the explicit [scoped coordinator](scoped-coordinators.md) commands when a bounded repository or idea benefits from delegation.
The global launcher exposes the existing command owners without selecting a different home:

```sh
multplx spawn --help
multplx domain inspect app-coordinator
multplx task --project my-app --domain app-coordinator --request-id login-2 "Investigate login failures"
```
The same main chat can coordinate direct tasks alongside domain work and inspect child outcomes through the shared projection.
The existing provider and persistent-home support limits still apply.
