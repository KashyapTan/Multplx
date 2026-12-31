# Developing Multplx

This guide applies only to people and coding agents developing Multplx itself.
Opening this repository assigns no runtime role.
When Multplx runs from source, its agents follow their runtime instructions and the guidance of the project they work on.

## Product philosophy

Multplx helps agents work together while preserving each agent's freedom to solve problems.
Give agents the goal, relevant context and tools to communicate, delegate and report results.
Let them choose how to do the work within the user's instructions and permissions.

For example, let agents find and message relevant teammates without requiring the user to link them first.
Avoid adding roles, mandatory workflows or prompt rules for one narrow use case.
Keep permissions, approvals and reliable delivery in the runtime so agents can concentrate on the task.

## Testing

- Define the expected behavior and trace affected dependencies, callers and entry points before editing.
  For shared composer changes, check keyboard input in both graph and thread views.
- Use unit tests for new logic and integration tests for interactions between components.
  Extend existing tests where possible and avoid duplicate coverage.
- Add regression tests for existing flows each feature or behavior change could break.
  For bugs, show the same test failing before the fix and passing afterward.
- Update expectations alongside intentional behavior changes.
  Investigate unexpected failures without weakening assertions or hiding them with retries.
- Preview checks with `./ci/preflight fast --plan`.
  Run affected tests locally before pushing, including any missed tests for unchanged callers.

## Core behavior to preserve

Check the paths your change can affect, including through shared code.

- **Sign-in.** Verify sign-in, reconnect and the first successful message for each affected provider.
  Changes to shared authentication must cover Codex, Claude Code and Cursor Agent.
  Keep accounts and credentials isolated.
- **Startup and recovery.** Verify that a fresh launch and a restart both reach a usable workspace.
  Preserve drafts, attachments and history across thread switches and restarts.
- **Messaging.** Send from new and existing conversations, watch replies stream and verify message order after reopening.
  Check that peer messages reach only the intended teammate.
- **Delegation.** Verify that work reaches the assigned agent, questions reach the Inbox and answers return to the requester.
  The parent must receive each completion report once, even after a reconnect.
- **Multplx’s native MCP tools.** Preserve the tools Multplx gives its own agents for inspection, delegation, communication and reporting.
  Check that each role sees the right tools and that `mx_delegate`, `mx_send`, `mx_ask` and `mx_reply` route to the right assignment.
  Verify peer delivery, waits and the handoff from `mx_record_evidence` to `mx_report_status`.
  Preserve schemas, approvals and error responses. A declined call must have no side effects.

## Native Mac verification

**Keep every PR in draft until Linux CI passes and the PR body shows local Mac verification for the latest commit.**

Review the code on a trusted, isolated Apple Silicon Mac with Xcode.
Use a clean checkout of the PR commit that includes the current base.
Replace `NUMBER` with the PR number.

1. Preview the selection with `./ci/mac-evidence --disposable-mac --pr NUMBER --plan`.
   Cover all affected paths and their dependents.
   Extend `ci/native_impact.py` for new UI flows.
2. Quit Multplx before foreground tests.
   Run `./ci/mac-evidence --disposable-mac --pr NUMBER` to verify and post results.
   Add `--full` if the impact is unclear.
3. Confirm the generated `### Native Mac verification` section shows success or the tool's explicit no-native-changes result.
   Document blockers and incomplete checks.
   Rerun after any push, rebase or base change.

## Visual proof

For every visible change, exercise the app and add a **Visual proof** section to the PR.
Include **Before** and **After** screenshots at the same window size with matching sample data.
For end-to-end flows, record a video from first action through visible result.
If recording is impractical, explain why and show the key steps in screenshots.
Attach evidence to the PR and keep private data out.

## Focused pull requests

Each PR should deliver one release-ready feature or fix.
Keep related fixes together and split unrelated work regardless of line count.
Describe the outcome, affected paths, tests and remaining risks.
Distinguish simulated results from live verification.

## Protect the app

- Fix causes before adding settings or warnings.
  Keep provider-specific behavior in adapters.
- Report before and after timings when adding work to startup, opening threads, sending or streaming.
- Preserve active sessions, local edits and secrets.
  Use disposable fixtures and never start an operational session from this checkout.

## Where to look

Start with the [product vision](VISION.md), [documentation index](docs/README.md) or [build and verification guide](CONTRIBUTING.md#native-verification).
Paths below are relative to the repository root.

| Working on | Start here |
| --- | --- |
| Graph, chat and settings | `macos/Sources/Multplx/` and the [Mac guide](docs/mac-app.md) |
| Swift and Rust communication | `macos/Sources/HostBridge/` and `crates/multplx-host/src/protocol.rs` |
| Mac sessions, providers and native MCP tools | Under `crates/multplx-host/src/`, see `host/`, `providers/`, `tools/schema.rs` and `tools/scope.rs` |
| Agent instructions in the Mac app | `macos/Runtime/AGENTS.md` and `crates/multplx-host/src/tools/scope.rs` |
| CLI instructions, skills and provider hooks | [CLI runtime](cli/Runtime/AGENTS.md) and `bin/mx-release-package.sh` |
| CLI and shared task logic | `crates/multplx-cli/` and `crates/multplx-domain/` |
| Tests | `macos/Tests/`, `macos/UITests/`, the affected Rust crate and `tests/` |
