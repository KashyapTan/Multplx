# Multplx for Mac

## Install

The app runs on macOS 14 or later.
To build from a checkout, use Swift 6.2 or newer with the macOS SDK, Git, and the Rust toolchain specified in `rust-toolchain.toml`.
Use Xcode or Command Line Tools that include the required Swift version.
The first build fetches dependencies and compiles the Rust runtime into the app bundle.

```sh
./macos/build.sh --install
open ~/Applications/Multplx.app
```

Omit `--install` to build `macos/dist/Multplx.app` without copying it to `~/Applications`.
The bundle targets the build Mac’s architecture and uses an ad hoc signature by default.
Set `MULTPLX_SIGN_IDENTITY` to use a specific signing identity.
To replace the app in `~/Applications`, quit Multplx before rerunning the build with `--install`.

## Verify a checkout

Install `jq`, `ripgrep`, and `tmux` for the full Mac test run.
Run the following commands from the repository root.

```sh
./macos/build.sh
./macos/test-bundle.sh --swift-tests macos/dist/Multplx.app --enable-code-coverage
swift test --package-path macos --show-codecov-path
```

The bundle check verifies code signing and exercises install and upgrade in disposable XDG directories.
The Swift suite checks app models and chat behavior and starts the bundled Rust runtime's Viz service against a disposable workspace.
The Viz test checks nested ownership, project filtering, brief previews, snapshot refresh, and reconnection after stopping the service.
Run `./macos/test-bundle.sh` for the installer check alone, or `./macos/test.sh` for the standalone Swift suite.

Run the native UI suite from a logged-in macOS desktop with full Xcode selected.

```sh
./macos/test-ui.sh macos/dist/Multplx.app "$(mktemp -d)/multplx-native-ui.xcresult"
```

XCTest drives the signed app with controlled fixtures and saves its results in an `.xcresult` bundle.
It covers graph navigation, task search and previews, workspace setup, saved conversations, and sending a message to a fixture provider.
The Mac CI job runs alongside the other Multplx jobs and shares one signed app build across the bundle, packaged-runtime, and UI checks.
It publishes Swift unit and integration line coverage and the separate XCTest result bundle.

## First launch

The app shares the operational home used by your installed `multplx` command.
If the runtime is missing, open **Workspace setup** and choose **Install Multplx** to install the bundled runtime in your account.
The runtime uses Git, GitHub CLI, and `jq`.
Install `tmux` to let the app manage a detached session that can run while its windows are closed.
Without `tmux`, **Start Fresh** can open the provider in Terminal.
Workspace setup can install missing tools with Homebrew and install or sign in to Codex.
Install and sign in to your chosen provider’s CLI before starting a conversation.

On launch, Multplx locates your home through the installed launcher and reconnects to a verified primary session when one is running.
You can browse history and start or resume a conversation while startup diagnostics run, subject to the launcher’s session ownership checks.
Agents and Tasks read from the local Viz service over loopback.
Startup runs `doctor --fix`, which can clear proven stale watcher locks and remove proven orphan wake rows. [System doctor](doctor.md)
Expand **Startup checks** in Workspace setup to inspect warnings and unresolved records, or use **Run diagnostics** to inspect the current state.
If macOS asks for access to Documents, allow it to inspect registered projects and worktrees stored there.
If diagnostics time out, Chat stays available and you can use **Run diagnostics** after responding to any folder access prompts.
When you want to replace the installed runtime with the bundled version, choose **Review upgrade and cleanup** and follow the installer’s ownership checks and prompts.

## Conversations

When there is no live primary, **Resume Conversation** opens saved Codex threads and **Start Fresh** starts a new conversation with Codex, Claude, Cursor, or Pi.
The conversation picker is also available from the toolbar, where you can search and read saved Codex conversations associated with the Multplx runtime or home.
Select a thread to resume it when the current primary has exited.
Tasks and worktrees belong to the workspace and persist across conversations.

With a compatible Codex app-server connection, **Chat** streams messages from the running conversation.
For a managed Codex console session without that connection, Chat follows completed messages in the verified transcript and sends through the Codex queue when supported.
Use **Console** to handle prompts and approvals in that mode.
Claude, Cursor, and Pi conversations run in the provider console.
Use the console for slash commands, sign-in, folder access and hook reviews.
When the app offers to insert a command, press Enter in the console to run it.

To switch conversations, let the current turn finish, then exit the provider from its console.
In Codex, enter `/exit` and return to Chat to choose a conversation.
Closing the window leaves the menu bar app running, and **Quit Multplx** stops desktop updates.
A detached `tmux` session can keep running in both cases.
Reopen the workspace from the menu bar, or relaunch Multplx to reconnect.

## If the workspace disconnects

If Chat loses its connection, use **Reconnect** or open **Console** to check provider startup and access prompts.
If the Viz service becomes unavailable, Agents and Tasks show the last available snapshot when one exists.
Use **Retry** to run the workspace checks again and refresh the snapshot.
Answering a task question requires a current snapshot so the app can confirm that the question is still open.

## Agents and tasks

- **Agents** shows the ownership tree.
  Pan and zoom, select a node for details, and unfold completed branches when needed.
  Send a request through the orchestrator or answer a question on the relevant node.
- **Tasks** filters by project and searches titles, roles, and artifacts.
  Select a task to see its summary, review link, open questions, and available text artifacts.
  Expand **Completed & archived** to see task history.
- **Answers** go to the main orchestrator with task and question context.
  The orchestrator verifies the current revision and records the decision through Multplx.
- **Menu bar** shows outstanding questions, reviews, and current work.
  Enable alerts there or in Settings and allow macOS notifications.
  Select an alert to reopen the workspace.

For a read-only example graph, quit the app and run `open ~/Applications/Multplx.app --args --demo`.
