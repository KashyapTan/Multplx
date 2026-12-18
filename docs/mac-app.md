# Multplx for Mac

The home screen shows the orchestrator and its agents on a graph.
Send a request from Home, open an agent to talk directly or check **Inbox** for decisions and results.
The standalone app carries its own private Rust host, Git, instructions, skills and workflow templates.
App workflows require no public command, terminal setup, global provider hooks, PATH changes or Homebrew.
The [command-line workspace](getting-started.md#prerequisites) keeps its own tasks and sessions.

## Availability and installation

To build from source, follow [Native Mac builds](../CONTRIBUTING.md#native-mac-builds).
From the checkout root, run `./macos/build.sh`, then open `macos/dist/Multplx.app` in Finder.
This development build uses an ad hoc signature and a separate workspace.
A public notarized standalone download is not established by this checkout.
The deployment target is macOS 14 or later.
The supported provider packages require Apple silicon.
A working provider also requires a supported build, account, model and service access.

When a verified distribution build is available, copy **Multplx.app** to **Applications** and open it from Finder.
If macOS rejects the signature or Multplx reports a missing or changed component, keep your existing workspace and obtain an intact compatible build.
Avoid replacing individual helpers or turning off macOS security checks.
The [Homebrew installation guide](getting-started.md) covers the separate CLI distribution, which also includes an ad hoc signed app.

## First conversation

1. Open Multplx and choose a provider in the setup window.
   Choose **Set up later** to explore the graph and return through **Workspace settings → Models & accounts**.
2. Review the [package and sign-in options](#packages-and-sign-in).
   Multplx looks for a local installation without signing you in or sending a prompt.
3. Choose how to sign in and complete any browser prompts.
   Check the account, model list and any plan warning before continuing.
   Keep credentials out of chat.
4. If offered, select **Choose a model for this chat** and save your choice under **Current chat**.
   Choose the orchestrator's provider before saving preferences or starting the first conversation.
   Check [session permissions](#session-permissions) before sending your first request.
   New sessions request **Full access** by default.
5. For repository work, open **Workspace settings → Projects** and add a local checkout with a committed revision.
   Project-free research needs no checkout.
6. Send a request from Home, such as “Investigate why the export test fails in Atlas and report the cause before making changes.”

## Packages and sign-in

When Multplx finds a CLI profile, choose **Continue with Codex** or **Continue with Claude** to check and reuse its login.
Finding a profile does not confirm that you’re signed in.
**The provider can refresh your CLI login and write new chats to its history.**
Multplx shows only conversations from its own workspace.
Choose **More options → Use a separate account** to keep the login and chat history separate.
Without a profile, choose **Sign in to Codex** or **Sign in to Claude**.
For Codex, review how [hooks](#codex-hooks) and [personal instructions](#codex-personal-instructions) apply before connecting.

Choose **Continue with Cursor** to use Cursor Agent.
Cursor reuses this workspace's private sign-in or opens your browser if needed.
This connection requires the Cursor Agent CLI. Other tools that use the `agent` command cannot share their login with Cursor Agent.

If Multplx can't find a compatible installation, review the offered download and its size.
Choose **Download and Connect** for a private sign-in, or continue with your detected profile to download and verify a workspace copy.
Multplx verifies the package and keeps a private copy even when you share a CLI profile.

| Provider | Minimum version | Download offered | Account requirements |
| --- | --- | --- | --- |
| Codex | 0.174.0 | 0.179.0 | ChatGPT with a verified personal or organization workspace |
| Claude Code | 2.1.332 | 2.1.352 | Personal Claude.ai Pro, Max or Ultra with extra usage off |
| Cursor Agent CLI | 2026.10.01 | 2026.12.15-99da7c2 | Private Cursor sign-in and [approval for possible charges](#costs-and-limits) |

Multplx considers versions at or above these minimums, including releases newer than the offered downloads.
It verifies the package and checks the provider features, account, model and [agent role](#workspace-settings) before use.
Verifying a local Cursor Agent installation can require downloading the matching release from Cursor.

If you install a CLI while setup is open, choose **Check again** to rescan this Mac.
Look under **More options** if the action is hidden.
You can also select a package yourself with **Choose Existing…** or the chooser for your sign-in method.
Select `bin/codex` from an extracted Codex package, the native Claude executable or `cursor-agent` from its dated release folder.
For Codex 0.174.0, 0.177.4 and 0.179.0 you can also select the official Apple silicon package archive directly.
For a standalone Claude executable, Multplx can confirm the version after you select it and the app verifies its signature.
If a copy fails verification, check the reason and review another detected version or use the offered download.

### Sharing a CLI profile

Use your standard `~/.codex` or `~/.claude` directory with compatible settings and permissions.
Codex supports `file`, `auto` and `keyring` credential storage when verification succeeds.
Before sharing your Codex profile, check the active ChatGPT workspace and review its policies and plan limits.
If you switch workspaces in the CLI, return to the original one and verify it before continuing a saved conversation.
Claude must confirm your account and organization, and local policy must allow the connection.
Claude Team and Enterprise plans remain unavailable because the host cannot confirm their included usage and required policy before launch.
If a private Claude sign-in fails because of the plan and Multplx offers **Use a different Claude account**, choose it to sign in with an eligible account for this workspace.
Your CLI profile stays separate.
Stopping setup does not undo a sign-in completed in the browser.
Custom profile paths, external Cursor logins, API-key setup and Pi are unavailable in this app.
Multplx never switches profiles automatically.
If you stop setup, close any remaining browser sign-in window separately.

### Codex hooks

Hooks are commands that Codex can run during a session.
They can see prompts and tool activity from the orchestrator and workers across projects.
Your organization's managed hooks apply to both private and shared sign-ins.
Sharing your CLI profile also lets Codex run personal command hooks you already trust.
Multplx leaves your Codex trust settings unchanged.
If a permission hook can approve actions automatically, Multplx blocks sessions that require manual decisions, including those using configured MCP servers.
You can still check your account and sign out.

If Codex asks you to review hooks again, disconnect the account in **Models & accounts** and review the notice before reconnecting.
If only your personal settings are incompatible, you can use a private sign-in.
If a managed hook blocks setup, ask your administrator to review it.

### Codex personal instructions

With a shared CLI profile, Codex can include `~/.codex/AGENTS.md` in model requests for the main conversation and workers, including resumed conversations.
Choose private sign-in to keep this workspace's Codex profile and its instructions separate.
Earlier connections can continue without an instructions file if they pass the current connection checks.
To use a personal file, disconnect the shared profile in **Models & accounts** and reconnect it after reviewing the notice.
Check paused messages before resuming.

Open **Workspace settings → User Preferences → Edit instructions** to review or change the selected profile's `AGENTS.md`.
Check the profile label before saving.
**Shared with Codex CLI** changes the same file used by Codex outside Multplx.
**Multplx only** edits the workspace's private Codex profile.
With Codex installed and no account connected, you can prepare the private file before signing in.
Saving creates a missing file or updates the existing text.
Saving empty text clears the contents and leaves the file in place.
Wait for active Codex work to finish before saving.
If the file or account changed, copy any edits you want to keep, cancel, then reopen the file to review the current version.

Keep secrets out of these instructions.
Existing conversations can retain earlier instructions in their history.
Multplx's assignment, permissions, tools and approval rules take priority over personal preferences.
Project workers are asked to check applicable guidance in the assigned checkout as needed.
Opening a project does not automatically load every project's instructions or grant trust to its settings.

Use an ordinary, user-owned UTF-8 file up to 64 KiB.
Codex can use a safe, approved read-only file, but the editor stays closed until it is writable.
Links, executable files, files writable by other users and `AGENTS.override.md` are unsupported.
A shared profile must still pass the existing account and configuration checks.

### Costs and limits

A connected account and a listed model do not guarantee included usage.
Check the provider's billing settings before sending work.
**Usage** shows the last available readings.
Multplx cannot enforce a spending cap.

- **Codex** follows your ChatGPT plan and usage limits.
  Use **Verify** when available to refresh the account and usage.
- **Claude Code** must report its rate limits and confirm that extra usage is off before each turn.
  A check cannot prevent later account changes.
- For Cursor Agent, Multplx cannot verify your tier or remaining included usage.
  **Use my Cursor plan** is off by default.
  Enabling it allows work that may incur charges on the verified account.
  Approval applies only to that private profile, account, team if present and package.
  Leave it off if you require a no-charge guarantee.
  To withdraw permission, choose **Stop using my Cursor plan** under **Models & accounts**.

### Disconnect or sign out

Expand the provider in **Models & accounts** and check the displayed account and profile.
**Disconnect…** removes the Multplx connection and leaves the CLI login or private Claude or Cursor profile signed in.
**Sign Out…** signs out only the private Codex profile.
Reconnect with the original profile, account and workspace to continue saved conversations.

## Home and direct conversations

The compact composer on Home always addresses the orchestrator.
Select the orchestrator or press **⌘1** to open the full conversation.
Select a worker on the graph to read its assignment and send a direct message.

Home counts workers and coordinators with current work, even when they are waiting for a decision or parent acceptance.
Once a parent accepts a result and nothing is pending, the agent leaves the default graph.
A coordinator stays visible while a child still has work.
Results stay in **Inbox**.

Use **Find Agent** (**⌘F**) to search by name, task or role, or **Recenter** to reset the view.
Open **Previous agents** to browse earlier work or turn on **Show history on graph** to see it alongside current work.
Sending a follow-up to a completed agent brings it back to the graph.
Open **Navigate → Conversation history** to search saved chats without starting a turn.
Choose **Open conversation** to return to a chat.
To continue, the provider must recognize the saved session in its original workspace and account.
Multplx also checks that the selected model and permissions still fit the assignment.

## Queue, Steer and Stop

Check the recipient and assignment before sending.
Multplx saves drafts, attachments and queued messages locally for their original conversation.
Switching agents or reopening the app preserves saved drafts.
Open the conversation's settings and choose **Chat → When busy** to set how follow-ups work.
The orchestrator and each worker have separate settings.

| Action | Effect in the selected conversation |
| --- | --- |
| **Queue** (default) | Saves the message for a later turn in arrival order. |
| **Steer** | Requests an interruption of this recipient's active turn and starts a replacement only after the stop is confirmed. |
| **Stop turn** | Requests a stop without a replacement and pauses this queue until you resume it. |

Steer keeps the earlier queue intact.
On Home, an empty composer shows a square **Stop turn** button when the orchestrator can be interrupted.
While typing in the Home composer, press **Command-Period** to stop that turn without sending the draft.
Open the full conversation to edit or delete queued messages and **Resume queue** when ready.
A held edit keeps its place and blocks later messages.

Stopping or steering a parent leaves its workers running.
To stop several turns, choose **Stop Team…** and review the list before confirming.
**Cancel assignment** applies to the selected task.
A saved message can still be waiting for capacity, provider access or a decision.

### Simultaneous turns

In **Workspace settings → Workspace → Advanced**, set **Simultaneous turns** from 1 to 20.
The default is 8, with one slot reserved for the orchestrator and up to seven shared by workers and scoped coordinators.
At any limit of 2 or more, one slot stays available for the orchestrator even when its queue is empty.
At 2, a coordinator must finish its turn before a child can use the same background slot.
At 1, the orchestrator and background work take turns when both are ready.
Lowering the limit lets existing turns finish.
Unconfirmed stops still count, so a new turn may have to wait while the workspace returns to the new limit.
Increasing the limit can increase usage, and provider limits still apply.

## Review work and decisions

Open the **Tasks** widget on Home to check an assignment, its revision and the available evidence.
Drag the Tasks panel to move it or drag a corner to resize it.
Use **Inbox** to review **Questions**, **Approvals**, **Updates** and **Results** together.
Check the sender and current assignment before using **Answer**, **Allow** or **Decline**.
A chat reply cannot approve a tool request.
Saving an answer, sending it and receiving acknowledgement happen separately.
If delivery is uncertain, choose **Check delivery** before responding again.

Check reported commits, tests, limitations and source artifacts before accepting a result.
Implementation, review, publication and merge are separate outcomes.
Only humans merge pull requests.
A template describes stages and decisions.
Its presence in the bundle does not start a workflow.

## Workspace settings

From Home, open **Workspace settings** for the orchestrator.
Inside a conversation, use **Agent settings** and confirm the name at the top.

- **Chat** controls the selected conversation's model, reasoning effort, permissions and busy behavior where available.
  Wait for the current turn and queue to finish before changing the model or [session permissions](#session-permissions).
- **Models & accounts** shows provider connections and **Current chat**.
  Saving a choice links that chat to the selected account.
  Existing sessions and workers keep their provider.
  **Model defaults** for **Orchestrator**, **Workers** and **Researchers** apply to new sessions.
  Multplx checks the package, account, model and plan consent for each role, including coordinators, sub-orchestrators, reviewers and implementers.
  If a usage limit or unfinished upgrade blocks a provider, resolve it before assigning work.
- **User Preferences** lets you [edit Codex personal instructions](#codex-personal-instructions).
- **Workspace** shows connection state, background controls and advanced options.
- **Projects** manages local checkouts.
  Changing the selected project leaves previous assignments bound to their original checkout.
- In **Skills**, choose **Add skill** to copy a trusted `SKILL.md` file or its folder.
  The file can be up to 64 KiB, including its header.
  Open the imported skill to **Edit** its instructions, then choose **Save**.
  **Use in main chat** attaches the current version to your draft without sending it.
  If you edit a skill already in your draft, remove the old attachment and choose the skill again.
  Turn off the switch to disable a skill in Multplx while keeping its files.
  Providers can still discover skills independently.
  **Remove** archives the imported copy and leaves the original in place.
  Multplx keeps previous versions and removed copies in the private workspace outside the active catalog.
  Only imports that Multplx can verify support editing and removal.
- **MCP** manages workspace servers.
  Only add MCP servers you trust.
  A configured server can require separate authorization and access to your files.
  Refresh during a Codex turn to check the connection and see available tools.
  After the turn ends, its tool list disappears on the next refresh.
  Claude and Cursor show saved configuration only.
- **Usage** shows available observations.
  Confirm billing with the provider.
- **Updates & recovery** shows component status and any available recovery actions.

Personal browser, GitHub and shell tools are optional.
They do not control agent sessions or establish ownership.
Review the destination before sharing files or authorizing third-party access.
The GitHub reader requires a registered read-only GitHub App, device authorization, repository access and a working private Keychain.
Organization approval or SSO can also be required.
The reader cannot publish or merge a pull request.
A linked repository and a working provider account are independent of GitHub access.

### Session permissions

Open **Workspace settings → Chat → Permissions for new sessions**, choose a mode and click **Save default**.
This applies to new agents and a new orchestrator before its first use.
Existing chats, assignments and explicitly saved choices keep their permissions.

- **Full access** is the default for all roles, including researchers and reviewers.
  Agents can run commands, change files outside the assigned checkout and use the network without asking first.
  A separate checkout and a role's tool list do not confine file access.
  Your provider, organization and macOS can still restrict operations or require approval.
- **Workspace edit** requests edits in an implementer's assigned checkout.
  Sessions without a qualifying checkout start with **Read only**.
- **Read only** lets agents inspect files without permission to edit them.

For one conversation, open **Chat → Permissions** in its settings, choose the access for future turns and click **Save**.
A chat can be **Read only** while its new workers follow a broader workspace default.
Check **New workers** under **Permissions** to see which limit applies.
To keep workers read-only even if the workspace default changes, choose **Limit new workers to Read only** or select **Read only** again and click **Save**.
The saved setting shows **Read only (chat limit)**.
Changing only the model or reasoning effort keeps the previous worker limit.
Other chats, existing workers and the workspace default stay unchanged.
If a launch fails and **Permissions** offers a lower setting, you can save it without removing queued messages.
Review those messages before you select **Resume queue**.
A Cursor session cannot switch into or out of **Full access** after it starts.
Choose the desired default before starting a new session.
Review any individual tool requests in **Inbox → Approvals** and answer questions separately under **Questions**.

## Closing the window and quitting

Closing the workspace window can leave Multplx running.
Reopen the workspace from the menu bar or Dock.
Keep the app running for foreground work.
For active foreground attempts, review the list before choosing **Quit & Stop** or **Cancel Quit**.
Quit & Stop pauses admission and requests a checkpoint.
An unconfirmed stop needs review.

Use **Enable Background Work** only when offered by an eligible signed installation.
macOS may ask you to approve the service in Login Items.
Wait for **Background host connected** before relying on **Quit** to leave work running.
Permission alone does not verify the active service.
**Run While App Is Open** switches back to foreground operation when safe.
A development signature, closing the window or a successful foreground test does not demonstrate continuity across Quit, logout, sleep or restart.

## Home widgets

**Tasks** starts at the bottom left. To add a widget, open **Workspace settings → Widgets** and turn it on.
Widgets use recorded activity or local data. Turning one on never starts an agent or sends a message.

Drag the title to move a widget and any corner to resize it. Use the chevron for a one-line summary or the diagonal arrows for a larger view.
Hover over a control for its name. With the title focused, use the arrow keys to move, **Shift** and arrows to resize, or **Option** and a horizontal arrow to change sides.
Return to **Widgets** to show a hidden widget or reset the layout.

- **Questions** lets you select questions and send the same answer to each. Check every recipient first. Use **Inbox → Approvals** for tool requests.
- **Review Groups** can alert you when all selected results are delivered. Enable alerts in **Workspace settings → Notifications**. The original results stay in Inbox.
- **Git & Pull Requests** uses your selected checkout. Connect [GitHub](mac-app.md#workspace-settings) separately for pull requests.
- **Notes** saves one page locally. **Copy Tray** saves only the text or images you paste into it. Neither sends content to agents.
- **Calendar** needs Full Access from macOS to read events. Choose the calendars to show. Multplx doesn't edit them.

### Use Stay Awake

Set a duration, then choose **Start** to prevent idle sleep. Select the closed laptop to request closed-lid mode for that duration or the remaining time.
This needs administrator approval and affects the whole Mac. It can block manual Sleep and use extra battery.
Lid behavior varies by Mac. Keep it ventilated and out of bags.

Choose the open laptop to restore normal lid behavior and keep the timer running. Choose **Stop**, hide the widget or turn it off to end the timer.
An interruption can leave sleep disabled across restarts. If a red **!** appears, click it or open **Workspace settings → Widgets**, even if the widget is hidden.
Check whether another app needs to prevent sleep before choosing **Open lid** to restore sleep for the whole Mac.

## Updates and recovery

If a turn or stop is unconfirmed, open the affected conversation and choose **Check delivery** when offered.
Review any changes already made.
**Recover conversation… → Verify and recover** checks that the prior run ended before closing its session.
Recovery leaves drafts saved and the queue paused without replaying requests.
Review the account, model, permissions and queued work before resuming.

### Before updating

1. Review active attempts, held edits and outstanding decisions before an update.
   Preserve unpublished work and allow active operations to settle.
2. Open **Workspace settings → Updates & recovery** and choose **Check again**.
   Review the affected component and version.
   Use **Later**, **Recover** or **Roll back** only when available for that component.
   Replacing a provider can require renewed verification of saved sessions.
   A saved Codex CLI session cannot be verified through the private profile during package replacement.
   Keep its original provider package to continue that session, even if you temporarily disconnect the CLI account.
   Saved Claude Code and Cursor Agent sessions require an identical copy of the original package.
3. If another installer changed the app, host or provider, reopen the workspace and review the connection, account, assignment and pending actions before resuming.
   A missing connection does not prove that a request failed.
   Keep uncertain messages and evidence in place without sending duplicates.
4. If recovery remains unavailable, keep the original files and export diagnostics from **Workspace settings → Workspace → Advanced** for review.
   Check the report before sharing it.
   Never delete workspace state or launch a second writer to clear a warning.

### Updating the app

Where **Choose Update…** is available, select a local copy of Multplx from a verified distribution.
There is no automatic download feed.
The updater requires a writable standalone release in Applications, the same notarized Developer ID team and product, compatible workspace and host versions, and a newer build.
Return to **Run While App Is Open** before starting.
Resolve queued requests, held edits, unanswered questions and unfinished operations first.
Close other copies of the app.

The updater switches the app and its private runtime together.
If interrupted, reopen the app, review the pending update and select how to continue.
Leave the prior copy and transaction records in place.
A failed launch may allow the app to restore the previous pair before the handoff completes.
After the handoff, recover the current installation instead of opening an older copy against newer data.
Homebrew and development builds do not use this distribution updater.

### Updating Codex

Updating the external CLI leaves this workspace's private package unchanged.
Keep the original private package if you need to continue a saved CLI session.
Otherwise, wait for affected conversations to become idle and disconnect any shared Codex CLI profile.
Choose **Update Codex…** in **Models & accounts** when available.
Review the new version and confirm the private package replacement.
When offered, **Recover** checks saved private conversations without sending a message.
Review the managed hook notice before confirming recovery.
Reconnect and verify the same account, project and saved conversation before continuing.
A failed check or lost reply can leave the old conversation blocked.
Rollback requires a retained previous version and becomes unavailable once session recovery starts.
It cannot undo provider requests or restore permission for a different account.

### Earlier workspaces

The regular app keeps its private workspace in the user's Application Support folder under Multplx/Workspace.
Development builds use Multplx Development/Workspace.
In **Earlier workspaces**, inspection leaves the source unchanged.
Review the report before choosing **Archive history…**.
Use **Check archive** to check the copy and **Undo archive…** only when offered.
An archive preserves historical records without reactivating prior sessions, decisions or queued messages.
Register any current checkouts separately.

See the [Mac verification record](verification/runtime-backends.md#native-mac-app) and [Cursor Agent limitations](verification/cursor-agent-acp.md) for details.
