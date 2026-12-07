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

The bundle check verifies code signing and the shipped artwork, then exercises install and upgrade in disposable XDG directories.
The Swift suite checks app models and chat behavior and starts the bundled Rust runtime's Viz service against a disposable workspace.
The console integration test compares the terminal grid with the dimensions received by a child process at startup and after size changes.
The Viz test checks nested ownership, project filtering, brief previews, snapshot refresh, and reconnection after stopping the service.
Run `./macos/test-bundle.sh` for the installer check alone, or `./macos/test.sh` for the standalone Swift suite.

Run the native UI suite from a logged-in macOS desktop with full Xcode selected.

```sh
./macos/test-ui.sh macos/dist/Multplx.app "$(mktemp -d)/multplx-native-ui.xcresult"
```

XCTest drives the signed app with controlled fixtures and saves its results in an `.xcresult` bundle.
It covers graph navigation, task search and previews, workspace setup, saved conversations, and sending a message to a fixture provider.
It opens the menu bar from Finder with the workspace window closed, checks each activity view, and verifies that menu actions reopen the workspace.
It also checks that a fixture provider console fits the display, follows light and dark appearance, and updates the provider's terminal when you change the text size.
The Mac CI job runs alongside the other Multplx jobs and shares one signed app build across the bundle, packaged-runtime, and UI checks.
It publishes Swift unit and integration line coverage, XCTest case outcomes, and the XCTest result bundle with screenshots.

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
Finish active work and exit the primary provider before upgrading the runtime if you want to avoid interrupting the conversation.
Replacing the desktop app itself leaves the installed runtime and live provider processes in place.

## Conversations

When there is no live primary, **Resume Conversation** opens saved Codex threads and **Start Fresh** starts a new conversation with Codex, Claude, Cursor, or Pi.
The conversation picker is also available from the toolbar, where you can search and read saved Codex conversations associated with the Multplx runtime or home.
Select a thread to resume it when the current primary has exited.
Tasks and worktrees belong to the workspace and persist across conversations.

With a compatible Codex app-server connection, **Chat** streams messages from the running conversation.
For a managed Codex console session without that connection, Chat follows completed messages in the verified transcript and sends through the Codex queue when supported.
If a Codex upgrade replaces the executable, reconnect to use the current Codex CLI with the verified running session.
Use **Console** to handle prompts and approvals in that mode.
Claude, Cursor, and Pi conversations run in the provider console.
Use the console for slash commands, sign-in, folder access and hook reviews.
When the app offers to insert a command, press Enter in the console to run it.
The console sheet adapts to the available space on the display and follows the app's light or dark appearance.

Use **+** in a message composer to attach files, or paste a file, screenshot, or text from the clipboard.
File names appear above the draft, with previews for images and a remove button for each attachment.
Press Return to send or Shift-Return to add a line.
Multplx keeps local copies of sent attachments so the recipient can read the files and the conversation can show them after the original moves.
Codex receives images as native inputs when its app-server connection supports them.
Text-only delivery includes the saved local paths and asks the selected agent to open the files or view the images.
Use **−** and **+** to change the console text size, or click the point size to reset it to 13 points.
Multplx remembers the text size and updates the provider's terminal rows and columns when the console or its text changes size.

To switch conversations, let the current turn finish, then exit the provider from its console.
In Codex, enter `/exit` and return to Chat to choose a conversation.
Closing the window leaves the menu bar app running, and **Quit Multplx** stops desktop updates.
A detached `tmux` session can keep running in both cases.
Click the monochrome Multplx mark at the right of the macOS menu bar and choose **Open workspace** to bring the window back.
The menu bar and Dock use the same Xpdite mark.

## If the workspace disconnects

If Chat loses its connection, use **Reconnect** or open **Console** to check provider startup and access prompts.
If the Viz service becomes unavailable, Agents and Tasks show the last available snapshot when one exists.
Use **Retry** to run the workspace checks again and refresh the snapshot.
Answering a task question requires a current snapshot so the app can confirm that the question is still open.

## Agents and tasks

- **Agents** shows the ownership tree.
  Pan and zoom, select a node for details, and unfold completed branches when needed.
  **Message** opens a draft addressed to the selected orchestrator or managed agent, including managed agents nested under a coordinator.
  Managed agents with a verified route can also receive messages in their worker conversation in Chat.
  Direct messages require an updated runtime and a verifiable launch record for the selected agent.
  Herdr direct messages also require the running server to expose process information for the selected pane.
  If an older launch has no such record, use its terminal conversation or message the orchestrator until the next managed launch.
  Provider-native child sessions and agents without a verified route show **No direct message connection**.
  **New task** and formal question answers go to the main orchestrator.
- **Tasks** filters by project and searches titles, roles, and artifacts.
  Select a task to see its summary, review link, open questions, and available text artifacts.
  Expand **Completed & archived** to see task history.
- **Answers** go to the main orchestrator with task and question context.
  The orchestrator verifies the current revision and records the decision through Multplx.
- **Menu bar** shows **Needs attention**, **Active**, and **Completed** views from any app.
  Select a question, review, or task to open it in the workspace.
  A dot beside the menu bar mark indicates items that need your attention.
  Enable alerts there or in Settings and allow macOS notifications.
  Select an alert to reopen the workspace.

For a read-only example graph, quit the app and run `open ~/Applications/Multplx.app --args --demo`.
