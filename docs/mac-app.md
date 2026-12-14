# Multplx for Mac

## Install

The app runs on macOS 14 or later.
[Install with Homebrew](getting-started.md#install-with-homebrew) for the app, `multplx --app` shortcut and terminal tools together.
The following instructions cover standalone builds.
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
It covers graph navigation, task search and previews, automatic workspace setup, provider selection, saved conversations, and sending a message to a fixture provider.
It also exercises editing and retrying user messages, including keeping the original transcript, attachments, and any open draft.
It opens the menu bar from Finder with the workspace window closed, checks each activity view, and verifies that menu actions reopen the workspace.
It also checks that a fixture provider console fits the display, follows light and dark appearance, and updates the provider's terminal when you change the text size.
CI runs the chat and workspace UI suites on separate Macs, each with its own signed app and disposable fixtures.
To run just one suite, put `--suite chat` or `--suite workspace` before the app path.
The chat suite covers presentation and composer controls, including click delivery to the orchestrator, a coordinator and a nested worker.
The workspace suite runs the remaining tests, including window resizing, navigation, activity and task history.
CI checks the XCTest outcomes against the test sources and retains result bundles with screenshots.
The workspace job also verifies the bundle and packaged runtime.

### Swift quality checks

The app target uses complete concurrency checking and treats compiler warnings as errors in the debug build used by SwiftPM tests.
Run `./macos/lint.sh` for the focused swift-format checks on forced unwraps, forced try, ambiguous trailing closure overloads and assignment inside expressions.
These checks use the selected Swift toolchain and leave the source files untouched.

CI checks SwiftPM discovery against its xUnit results and requires the packaged runtime test.
Only the named live provider checks can be skipped. CI reports those skips separately from passes.
The original SwiftPM JSON and summary remain available for comparing LLVM mapped lines and functions over time.
LLVM can count a line repeatedly when SwiftUI closures overlap.
The 85 percent release check uses the individual source line records in LLVM's LCOV export.
It counts each executable file and line once across the debug SwiftPM test binary and both optimized UI runs.
A line missed by every suite stays in the denominator, including debug-only lines removed by optimization.
Only app code under `macos/Sources` participates.
The embedded Metal shader string has no Swift execution counters.
The checker rejects unreported Swift files, incomplete suites, mismatched sources and different toolchains.
The per-file table lists the most missed lines first.

Run the complete check with Xcode in one checkout. The subshell stops on any failed suite before combining results.
The separate signed UI bundle stays in `macos/dist/coverage` and is never used for installation or Homebrew packaging.

```sh
(
  set -e
  report=$(mktemp -d)
  ./macos/build.sh --ui-coverage
  app=macos/dist/coverage/Multplx.app
  ./macos/test-bundle.sh --swift-tests "$app" --enable-code-coverage --xunit-output "$report/swift.xml"
  python3 macos/swift_coverage.py unit "$report"
  for suite in workspace chat; do
    MULTPLX_COVERAGE_DIR="$report" ./macos/test-ui.sh --suite "$suite" "$app" "$report/$suite.xcresult"
    xcrun xcresulttool get test-results tests --path "$report/$suite.xcresult" > "$report/$suite.json"
    python3 macos/check-ui-results.py "$suite" "$report/$suite.json"
  done
  python3 macos/swift_coverage.py check "$report"
)
```

## Workspace settings

Press Command-Comma or click **Workspace settings** in the toolbar.
Use the sidebar or press Option-Command with a number to switch sections.
In a narrow view, hover over an icon to see its name and shortcut.
Press Escape or choose **Done** to return to your workspace.

| Number | Section | What you can do |
| --- | --- | --- |
| 1 | Workspace | Choose the orchestrator model, inspect diagnostics or review a runtime upgrade. |
| 2 | Projects | Register local repositories and organize service groups. |
| 3 | Models | Connect provider CLIs and set [defaults](configuration.md#model-defaults-for-new-conversations-and-assignments) for the orchestrator, workers and researchers. |
| 4 | Usage | Compare [recorded usage](workspace-entry.md#provider-usage) and available quota reports across providers. |
| 5 | MCP | Inspect [MCP servers](configuration.md#mcp-servers-in-settings) and manage entries in selected provider profiles. |
| 6 | Skills | Find [skills](configuration.md#managed-skills) by source, change which ones are offered and import local skills. |
| 7 | Local tools | Check runtime dependencies and install missing tools with Homebrew. |
| 8 | Chat appearance | Set reading width and text size. |
| 9 | Notifications | Control alerts and preview menu bar activity. |
| 0 | Menu bar | Restore the status item or open workspace activity. |

Choose **Models** to check sign-in status and review installation options for Codex, Claude, Cursor and Pi.
New model defaults apply to future launches.
Keep the current chat open to continue using its existing settings.

**Usage** starts with local records and shows when limits were observed.
When your selection includes Codex, choose **Refresh** to request current limits through an already connected native Codex chat.
The app shows personal spend in dollars or credits when Codex reports it.
If that session cannot provide limits, the latest available local observation stays labeled with its time.
This action does not start a provider, sign you in or poll in the background.

**Models**, **Usage**, **MCP** and **Skills** require a runtime that supports `mx models`, `mx usage`, `mx mcp` and `mx skills`.
Check each command with `--help` or use the runtime included with this version of the app.
An older runtime may report an unrecognized command even when its version number matches.
If Settings asks you to update, save your work and choose **Workspace** then **Review upgrade and cleanup**.
If you set `MX_MACOS_EXECUTABLE`, point it to the updated `mx` before reopening the app.
See [terminal commands](commands.md#configure-models-usage-mcp-and-skills) for the same settings from the command line.

## First launch

The app shares the operational home used by your installed `multplx` command.
If the runtime is missing, the app installs its bundled runtime and initializes the workspace in your user account.
If installation needs attention, **Workspace settings** shows the installer's message and lets you retry.
The runtime uses Git, GitHub CLI, and `jq`.
Install `tmux` to let the app manage a detached session that can run while its windows are closed.
Without `tmux`, **Start Fresh** can open the provider in Terminal.
In [Workspace settings](#workspace-settings), **Local tools** covers dependencies and **Models** covers provider installation and sign-in.
Install and sign in to your chosen provider’s CLI before starting a conversation.

Multplx locates your home through the installed launcher and reconnects to a verified primary session when one is running.
Otherwise Chat shows the provider picker as soon as the workspace is ready.
Agents and Tasks read from the local Viz service over loopback.
Startup checks session and watcher locks and the wake queue, including repairs for proven stale watcher locks and proven orphan wake rows. [System doctor](doctor.md)
A stale primary lock remains available for the next managed conversation to claim during verified startup.
Expand **Startup checks** in Workspace settings to inspect findings, or choose **Run diagnostics** for a full report that includes registered projects and worktrees.
If macOS asks for access to Documents, respond to the prompt before retrying diagnostics.
Ad hoc signed builds can prompt again after a rebuild.
When you want to replace the installed runtime with the bundled version, choose **Review upgrade and cleanup** and follow the installer’s ownership checks and prompts.
Finish active work and exit the primary provider before upgrading the runtime if you want to avoid interrupting the conversation.
Replacing the desktop app itself leaves the installed runtime and live provider processes in place.

## Exploring the agent hierarchy

**Agents** opens in **Flat**.
Select a card in Flat or Atlas to open the agent’s conversation.
The sheet opens on **Chat** for every agent, including coordinators, nested workers and observed provider-native children.
Use **Tasks** for the selected assignment and directly delegated work, including open questions, pull requests and accepted briefs with a Viz preview.
**Activity** shows public work from the transcript, and **Details** shows the recorded session, model and context window when reported.
Use **Center this agent** to return to the graph focused on that node.
Use **Active** or **All**, collapse branches, or reveal folded history to choose which agents appear.
Choose **3D orbit** in the lower right to explore the same visible agents in depth.
Atlas arranges agents in a constellation and highlights the path back to the orchestrator.
At high density, zoom in or move the pointer over an agent to find its name. Select it to see the full details.
Drag to orbit, Shift-drag to pan, Option-drag to roll and scroll or pinch to zoom around the pointer.
Use Left and Right to step through agents, Up to select the parent, Down to select the first child and Return to center the selection. Use **Fit hierarchy** (⌥⌘0) to frame the tree or **Reset orbit** to restore the initial angle.
With Reduce Motion enabled, the camera stops when you release the pointer.
Choose **Flat** to return. If Metal is unavailable or more than 512 agents are visible, the app explains why it keeps the full hierarchy in Flat.

## Conversations

When there is no live primary, Chat shows which of the Codex, Claude, Cursor, and Pi CLIs are available.
Select a provider and click **Start Fresh** to open a new conversation.
Use **Resume Conversation** to pick up saved work.
The Chat sidebar shows the Multplx Orbit mark and **Multplx** above the **Agents** heading.
Use the button beside **Multplx** to hide the sidebar without losing a draft.
Reopen it from the left of the toolbar or press Control-Command-S.
Expand a branch to see its child agents, or hover over a shortened task name to read its title and status.
Choose an agent to open its verified conversation when available, or its task details or hierarchy when no conversation is available.
Select **Orchestrator** to return to the main conversation.
The project picker filters Chat and Tasks.
Use **New task** to send a new request to the orchestrator.
The workspace toolbar centers **Chat**, **Agents**, and **Tasks**.
On the right it places **Conversation history**, **Workspace activity**, and **Workspace settings** from left to right.
In **View**, choose **Zoom In** (⌘+ or ⌘=), **Zoom Out** (⌘−), or **Actual Size** (⌘0) to resize the workspace interface.
Add Option to ⌘= or ⌘− to zoom just the agent graph.
Double-click an empty part of the title bar to zoom or restore the window, subject to your macOS title bar preference.
If a refresh stalls, open **Workspace activity** and select **Last known state** to check the last update and retry.
For Codex, **Conversation history** lets you search, read, and select saved conversations associated with the Multplx runtime or home, including while Chat is connected.
Claude, Cursor, and Pi open their own saved-conversation picker in the interactive provider terminal.
Tasks and worktrees belong to the workspace and persist across conversations.

**Start Fresh** in Codex opens a launcher-managed app server that supplies the conversation to **Chat**.
Choose **Resume in Chat** to open the selected Codex conversation in Chat or **Resume in Console** to use its interactive CLI.
The **New Chat** pencil button beside **Console** starts a new conversation.
When an idle Codex session is managed by the app, confirm the change to save the current conversation in history and start or resume the chosen one.
Finish active turns, queued messages, and pending requests, and send or clear a composer draft before changing conversations.
For a provider session started in its own terminal, finish and exit there before changing conversations in the app.
With a verified Codex app-server connection, **Chat** streams messages from the running conversation.
A small droplet animation above the composer shows when the orchestrator has an active turn.
It disappears while Codex waits for an approval or answer and returns if work resumes.
A working label appears even before any steps arrive. It expands only when there are details to show.
It uses provider timing when available and stops counting while waiting for input.
With macOS Reduce Motion enabled, the label uses a static clock and the animation above the composer disappears.
For a managed Codex console session without that connection, Chat follows completed messages in the verified transcript and sends through the Codex queue when supported.
In that mode, the indicator follows the transcript's turn records and pauses for approval prompts recognized in the verified tmux pane.
Use **Navigate → Reconnect Chat** or the **Reconnect Chat** button in Workspace settings to refresh the connection, including after a Codex upgrade replaces the executable.
Use **Console** to handle prompts and approvals in that mode.
With tmux, Claude, Cursor, and Pi run in their interactive terminals inside Chat.
Provider terminals, including the separate Codex Console, display their own activity and prompts.
Type `/` or use **Commands** to show the provider’s live command menu.
For a primary started in a terminal without tmux, use the original terminal to continue.
Use the terminal for sign-in, folder access and hook reviews.
The console sheet adapts to the available space on the display and follows the app's light or dark appearance.

Activity in Chat comes from the selected provider session.
Codex streams item events through the app server and restores completed work from saved turns or the verified transcript.
Claude supplies a transcript through its SessionStart hook, and Pi supplies the active session file and branch through its trusted native extension.
Cursor records selected public hook fields in a private file under the Multplx home at `state/.chat-cursor-<conversation-id>.jsonl`.
These fields can include prompt and response text, tool names, commands and output.
Chat ignores private reasoning fields and filters common credential patterns, but commands and tool output can contain sensitive information.
Cursor history starts when those hooks become available for the conversation.
The app reads up to the most recent 8 MiB of a Claude, Cursor or Pi transcript and refreshes it while the session is connected.
Older runtimes or disabled hooks may leave only the terminal available.
The provider's terminal remains the place to approve requests and read omitted or truncated output.

Under **Chat appearance** in **Workspace settings**, pick **Fit Window**, **Comfortable**, or **Compact** and set the chat text size between 12 and 24 points.
Click the point size to reset it to 16 points.
Multplx remembers these preferences and uses them in the main conversation, worker chats, and saved conversation previews.
Assistant responses show the model and timestamp when available.
Expand **Worked for** above an answer to see the provider’s updates, tool calls, agent activity and reasoning summaries.
The label shows a step count when the provider omits the duration.
Expand a step to read its details or command output.
The answer stays visible and its copy button copies only the answer.
When a transcript is available above a provider terminal, drag the divider to resize it or choose **Hide Transcript** to give the CLI more room.
In a live native Codex chat, scroll to the top and choose **Load earlier messages** when more history is available.
The app keeps your current place as it adds the older page above it.
In worker chats and saved conversation previews, scroll up to see earlier messages from the verified transcript.

In a connected native chat, use **Edit message** to revise the text of an earlier user message, or **Retry message** to send the same message again.
Both actions ask you to confirm before sending a new turn and keep the original conversation, saved attachments, and unsent composer draft intact.
The provider receives the new message in its current session, so an earlier request can run again.
When a verified Codex transcript contains an embedded image, Multplx prepares a local copy of that image when you confirm the send.
The same actions are available for sent messages in worker chats with a verified direct route.
Saved conversation previews are read-only, and the actions are unavailable for provider commands, internal messages, and messages with missing input.

Use **+** in a message composer to attach files, or paste a file, screenshot, or text from the clipboard.
File names appear above the draft, with previews for images and a remove button for each attachment.
Press Return to send or Shift-Return to add a line.
Multplx keeps local copies of sent attachments so the recipient can read the files and the conversation can show them after the original moves.
Codex receives images as native inputs when its app-server connection supports them.
Text-only delivery includes the saved local paths and asks the selected agent to open the files or view the images.
Use **−** and **+** to change the console text size, or click the point size to reset it to 13 points.
Multplx remembers the text size and updates the provider's terminal rows and columns when the console or its text changes size.

In native Codex Chat, the controls below the draft open the model, reasoning effort, and permission pickers when the session supports them.
Opening **Permissions** shows the effective access profile and approval behavior and reads the available choices from Codex.
Codex requirements can disable profiles, approval policies, and reviewers.
Changes that can expand access or reduce human review require confirmation and apply to subsequent turns.
For a managed console connection, Multplx opens Codex's picker in the verified console.
Hover over the context ring to see the context window percentage and token counts when Codex reports them.
The ring shows an unavailable state while those measurements are missing.

### Slash commands

Type `/` in the Chat composer to see suggestions for its active provider.
Use the arrow keys to highlight a command, Tab to complete its name, or Return to run the selection.
Choose **Browse all** to open the live provider menu, including commands from configured skills, plugins, and extensions.
Command availability depends on the provider version, account, and session.
You can also type `/` in the provider terminal to open that menu.
For a native Codex connection, `/model` shows the models and reasoning levels reported by its app server, and `/effort` shows the levels for the current model.
Codex suggestions with a terminal icon come from the installed CLI's completion menu in a temporary session with no network access.
The live console shows the commands available for the current session and its configuration.
`/permissions` opens the session's permission picker.
`/compact` asks Codex to summarize the conversation once the active turn and pending approvals have finished.
`/skills` lists enabled skills reported for the active workspace and inserts the selected skill in the composer for the next message.
`/status` shows the active conversation, model, working directory, and permissions.
`/rename` opens a name field for the active conversation, and `/rename New name` applies the supplied name.
`/goal` shows the active conversation goal and progress when Codex reports one.
Open the provider console to set or change a goal.
When native execution is unavailable, **Open provider console** opens the verified provider route and keeps your draft in Chat.
In a launcher-managed Codex session, Chat and its Console share the same conversation and exchange responsibility for pending provider approvals when you switch between them.
In a managed Codex terminal, `/model` and `/effort` open Codex's own model and reasoning picker.
Claude Code 2.1.332 can show commands visible in the live completion menu and provides session-only model and reasoning changes through its verified tmux pane.
Other Claude versions use their own terminal menus.
Pi 1.9.0 offers native model and thinking controls when its trusted Multplx extension is active in the primary session.
The extension queries the current Pi model registry and command inventory, and choices apply to that same process and saved session.
Use `/model` and `/thinking` directly in a Pi terminal when the extension is unavailable.
Cursor Agent 2026.10.01-e373342 can show commands visible in its live completion menu.
On that version, Multplx can show the visible model choices and effective selection from Cursor’s live picker when it can verify the idle terminal.
Changing the model also saves it as Cursor’s default and requires confirmation.
Use Cursor’s `/model` menu for additional pages and reasoning parameters.
Cursor’s **Permissions** view can show read-only sandbox, Auto-review, and Run Everything status from the live menu.
Use the provider consoles to review Claude’s permission rules, respond to approvals, or change Cursor’s permission settings.
When a live menu cannot be identified, use the provider’s terminal directly.
For supported model and reasoning pickers, Multplx opens the menu in the verified terminal after checking that its composer is empty and recognizes the selected completion.
Worker chat and the task message sheet use the selected worker's harness and exact task attempt, including workers owned by nested coordinators.
The app embeds tmux panes and Herdr terminals when the running Herdr server exposes direct terminal attachment.
For cmux workers, **Open cmux** focuses the verified surface so you can enter the displayed command there.
If the provider is busy or requires input, finish the interaction in its terminal to continue.
If a terminal route cannot be verified or attached, open the provider's original terminal.
Slash commands require their own draft without attachments.

Choose **Switch conversation** in Chat to see how to release the current provider before starting another conversation.
For a managed Codex session, choose **End managed session** after the active turn and queued requests have finished.
For an interactive provider, let the current turn finish, then exit the provider in its console.
Closing the window leaves the menu bar app running, and **Quit Multplx** stops desktop updates.
A detached `tmux` session can keep running in both cases.
Click the monochrome Multplx mark at the right of the macOS menu bar and choose **Open workspace** to bring the window back.
The menu bar and Dock use the same Multplx Orbit mark.
If the mark is hidden, click Multplx in the Dock or reopen it from Spotlight.
You can also Control-click Multplx in the Dock and choose **Workspace Activity**.
Click **Workspace Activity** in the toolbar or press **Shift-Command-M** to open the same activity views.
In **Workspace setup**, **Restore menu bar item** checks the item's visibility.
On macOS 26, check that Multplx is enabled in **System Settings → Menu Bar** and make space in the menu bar if it is full.
When the mark is visible, hold Command and drag it to move it within the menu bar. [Apple menu bar guide](https://support.apple.com/guide/mac-help/mchlp1446/mac)

## If the workspace disconnects

If Chat loses its connection, use **Reconnect** or open **Console** to check provider startup and access prompts.
If the Viz service becomes unavailable, Agents and Tasks show the last available snapshot when one exists.
Use **Retry** to run the workspace checks again and refresh the snapshot.
Answering a task question requires a current snapshot so the app can confirm that the question is still open.

## Agents and tasks

- **Agents** shows the ownership tree.
  Pan and zoom, select a node for details, and unfold completed branches when needed.
  **Message** opens the same conversation as selecting the orchestrator or a managed agent.
  Send a message, attach files or paste a screenshot without leaving Agents.
  The conversation stays open when a message is accepted.
  Unsent text and attachments stay with their original recipient while the workspace is open.
  If the session changes, copy or clear that draft before reopening the agent.
  Model, permission and slash-command controls remain in Chat.
  Codex uses the connected Chat session. A supported trusted Pi session confirms a message through its private native control.
  Claude and Cursor can submit one short line through a verified, empty tmux composer. Multplx checks the staged text and waits for the same session to report your message.
  Longer messages, attachments for those terminals, older Pi sessions and unsupported terminal states require manual review in the existing console.
  If submission cannot be confirmed, check the transcript and the provider’s composer before enabling another send.
  **Copy path** in Details copies the selected workspace folder.
  Worker history requires a matching task, owner, attempt, brief and provider session.
  Older launches or missing provider hooks may leave no verified transcript.
  Managed agents with a verified route can also receive messages in their worker conversation in Chat.
  Direct messages require an updated runtime and a verifiable launch record for the selected agent.
  Herdr direct messages also require the running server to expose process information for the selected pane.
  If an older launch has no such record, use its terminal conversation or message the orchestrator until the next managed launch.
  Provider-native child sessions and agents without a verified route show **No direct message connection**.
  **New task** and formal question answers go to the main orchestrator.
- **Tasks** filters by project and searches titles, roles, and artifacts.
  Select a task to see its summary, latest update, review link and open questions.
  **View agent** focuses its node in Agents. **Message agent** is available for a verified live route.
  Use **Browse artifacts** to search files in the selected project.
  Briefs and other documents open in a large reader that follows the workspace window and zoom.
  The reader previews catalogued Markdown, text, HTML, PNG and JPEG files up to 4 MiB.
  HTML previews are static, with scripts, links and external resources disabled.
  Use **View source** to read the original HTML or Markdown.
  Markdown larger than 128 KiB opens directly as source.
  Expand **Recorded state** for the workflow, brief revision, commit and session history when available.
  Drag the sidebar divider to resize it or double-click the divider to return to its original width.
  Expand **Completed & archived** to see task history.
- **Answers** go to the main orchestrator with task and question context.
  The orchestrator verifies the current revision and records the decision through Multplx.
- **Menu bar** shows **Needs attention**, **Active**, and **Completed** views from any app.
  Select a question, review, or task to open it in the workspace.
  A dot beside the menu bar mark indicates items that need your attention.
  Enable alerts there or in Settings and allow macOS notifications.
  Select an alert to reopen the workspace.

For a read-only example graph, quit the app and run `open ~/Applications/Multplx.app --args --demo`.
