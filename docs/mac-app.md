# Multplx for Mac

The home screen shows the orchestrator and its agents on a graph.
Send a request from Home, open an agent to talk directly or check **Inbox** for decisions and results.
The app includes a private Rust host, Git, instructions, skills and workflow templates.
Agents use the official provider CLIs installed on your Mac.
The [command-line workspace](getting-started.md#prerequisites) keeps its own tasks and sessions.

## Availability and installation

Use macOS 14 or later on Apple silicon.
With [Homebrew](getting-started.md#install-with-homebrew), use the same command for a new install or to add the Applications launcher to an existing formula.

```sh
brew install --appdir="$HOME/Applications" kashyaptan/multplx/multplx kashyaptan/multplx/multplx-app
```

Open **Multplx (Homebrew)** from your user Applications folder or search for it in Spotlight after indexing.
The named formula installs the app and commands.
The companion cask builds the launcher locally with Apple Command Line Tools.
The Homebrew app uses an ad hoc signature without Apple notarization.
If your organization requires a local build, see the [source build and launcher instructions](getting-started.md#install-with-homebrew).
For a separate development workspace, follow [Native Mac builds](../CONTRIBUTING.md#native-mac-builds) and open `macos/dist/Multplx.app`.
If macOS rejects the signature or Multplx reports a changed component, preserve the workspace and get an intact build your administrator permits.
Keep macOS security checks enabled.

## First conversation

1. On first launch, review the provider shown or select one under **Choose a provider**.
   To explore first, choose **Set up later** and return through **Settings → Models & accounts**.
2. [Verify the CLI and connect](#packages-and-sign-in).
   Check the provider’s CLI for the active account and organization and review the [billing terms](#costs-and-limits).
3. If prompted, choose a model under **Current chat**.
   Review [session permissions](#session-permissions) before sending a request.
   **Full access** is the default.
4. Choose **Skip** when offered or **Browse** to [review tools](#skills-and-mcp).
   For repository work, add a local checkout with a commit under **Settings → Projects**.
5. Send a request from Home, such as “Investigate why the export test fails in Atlas and report the cause before making changes.”

## Packages and sign-in

Multplx looks for the CLI on the app's search path and in standard Homebrew, npm, local and provider installation directories.
It uses the installation in place.
A newer build can qualify if its package and required protocol features pass verification.

| Official CLI | Minimum version | What to check |
| --- | --- | --- |
| Codex | 0.174.0 | User and active workspace, including the correct ChatGPT workspace after SSO |
| Claude Code | 2.1.332 | User, login method, provider and organization where applicable |
| Cursor Agent | 2026.10.01 | Browser login, user, team where applicable and separate spending approval |

- If setup detects your CLI, check the path and choose **Verify** for that provider if offered.
  Cursor verification may download the matching release for comparison.
  Check **Skipped installations** for rejected copies.
  Use **Other installations** or **More options → Choose CLI…** when available to select the original executable instead of a launcher script.
- If the CLI is missing, choose **Install** when offered to install a Homebrew cask available in Terminal.
  Otherwise follow the provider's installation instructions or update the CLI through its original installer, then use the **Check again** refresh button.
  Review Cursor's installer before running it because it may replace `agent` and `cursor-agent` links used by another vendor's CLI.
  If several tools share those names, select the verified Cursor Agent executable using **Other installations**.
  The Mac app supports only the three providers listed above.
- If already signed in, review [what the CLI shares](#sharing-a-cli-profile) and the billing notices before connecting.
  To check the account first, use the provider’s CLI or choose **Set up later** and open **Settings → Models & accounts**.
  In **Models & accounts**, look for **Which profile settings apply?** when offered.
  Choose **Connect** for that provider or select additional verified accounts under **Also connect** on first launch.
  Extras start unchecked.
  Confirm the selected accounts together and check each result.
  Choose **Review** for a failed connection or finish it later in **Models & accounts**.
  Migration, sign-in and Cursor spending approval remain separate.
- If signed out, choose **Sign in** for the official CLI login and follow any browser or SSO prompts.
  Cancelling a check does not close an open browser or undo a completed login.
  Keep credentials out of chat.

### Sharing a CLI profile

Connecting allows agents to use that CLI's account, settings and integrations under the provider's policies.
The CLI can refresh credentials, record new chats in its history and run trusted or mandatory hooks, plugins and servers.
Even checks that send no prompt can run provider code or contact services.
Only connect installations and profiles you trust.
Earlier CLI chats stay with the provider.
[Chat history](#start-or-revisit-a-session) lists your Multplx sessions.

The provider interprets its configuration, including managed settings and marketplaces.
Multplx applies session permissions and controls delegation.
For example, it turns off Codex native subagents for its own sessions.
Claude Code limits project settings for restricted turns.
**Full access** can activate project hooks.
A provider or administrator can still block a model, integration or operation.

### Disconnect or switch accounts

After active work finishes, expand the provider in **Models & accounts** and choose **Disconnect…**.
The CLI stays signed in.
To use another account for new work, switch in the official CLI, choose **Check again** and review the new identity before choosing **Connect**.
A login alone cannot switch a workspace with saved CLI conversations to a different account.
Earlier chats and queued messages stay with their original account.

To return, disconnect the newer account, restore the original CLI profile, user and workspace, organization or team, then check the account again.
For a **Previous private profile**, Multplx can match a saved conversation even after you disconnected and used another account.
Choose **Reconnect** only after Multplx confirms the match.
If identity cannot be verified, keep the earlier profile and history for [recovery](#updates-and-recovery).
Multplx leaves previous credentials intact and does not transfer tokens or provider session files.
The native CLI must still recognize the saved session to resume it.

### If sign-in fails

Open **Settings → Updates & recovery → Support** and expand the affected provider’s diagnostics.
Check the version, executable, profile, last verification and failed operation.
Open **Technical details** for the stage, error code, timing where available and suggested next step.
Choose **Copy diagnostics** before disconnecting or restarting, which clears recent failures.
The report omits account identities, paths, commands and provider output.
Review it before sharing and avoid screenshots of private account details.

**Run a check** lets you verify the account, initialization or configuration, refresh models, usage or tools, and check local session recovery.
Several checks share a single profile verification.
They send no prompt.
Local recovery checks do not resume a conversation.
Refreshing tools can start configured servers or contact services.

- For an expired login, sign in through the official CLI with the same account and organization, then choose **Verify renewed login** when offered.
- For an account change, restore the original CLI profile, account and workspace or team before choosing **Verify original account**.
- For a timeout or service failure, check connectivity and retry when service returns.
- For a policy restriction, ask your administrator about the affected operation before choosing **Retry after policy review**.
- If Cursor reports sign-in without account details, check certificates and proxy settings before retrying **Test account details**.
  Cursor requires a verifiable OAuth login.
  The app blocks a stored Cursor API key or ambiguous credential store because starting the provider can clear credentials.
  Avoid changing accounts while a check or turn is running.

### If a signed-in provider cannot start work

- If asked to restore a saved session, restore the original CLI and login first.
  **Recheck installation** checks the installation without restoring the CLI or switching accounts.
  If the provider cannot reopen the session, review the [recovery options](#updates-and-recovery).
- If an [updated CLI](#updating-provider-clis) still needs attention, choose **Recheck installation** if offered.
  Review the component and version before confirming **Recover installation** or **Recover Multplx**.
  Recovery checks saved work with the original account and leaves messages paused for [review](#updates-and-recovery).
- If Cursor Agent reports that runtime markers failed verification, let active work finish before closing Cursor Agent and rechecking the installation.
  If package verification still fails, repair the installation through its original installer.
- For a usage limit, check the provider's terms and refresh the affected account in **Settings → Usage** after the limit changes.
  To keep a delegated task moving, [hand it off](#hand-off-an-assignment) to an available model on another connected provider.
- For a model restriction, choose a model the account can use.
  If access is managed, ask your administrator about model availability.

### Finder, proxies and certificates

Finder and the background service can have a different environment from Terminal.
Multplx uses the macOS user identity and home, absolute search path entries and standard tool locations.
It respects XDG settings and supported profile paths such as `CODEX_HOME`, `CLAUDE_CONFIG_DIR` and `CURSOR_CONFIG_DIR`.
It leaves an unset Claude configuration directory unset so the CLI can find its usual login.
The app does not source shell startup files or pass through arbitrary secrets or paid API keys.

Make custom paths, `HTTPS_PROXY`, `HTTP_PROXY`, `NO_PROXY`, `SSL_CERT_FILE`, `SSL_CERT_DIR` and `NODE_EXTRA_CA_CERTS` available to the app and service at login where needed.
**Network and certificates** shows detected settings.
A configured proxy or certificate does not establish connectivity.

For shell-only settings, open **Advanced launch settings** under the provider's diagnostics when available.
Use **Choose profile folder…** to set a fallback directory for that provider or **Reset folder** to remove it.
For a shared proxy, enter an HTTP or HTTPS address with a host and port, without credentials, path or query.
Use **Bypass** for comma-separated hosts, domains or IP addresses.
Choose **Save proxy** or **Reset proxy**.
Existing launch settings take priority, including `NO_PROXY` and Cursor’s `XDG_CONFIG_HOME`.
Confirm **Apply after restart**, restart Multplx and the background service, then verify the original account.

If the CA bundle is available only in your shell, use **Network and certificates → Choose CA file…** and review an administrator-provided public PEM bundle before choosing **Trust certificate**.
This adds trust for CLIs using `NODE_EXTRA_CA_CERTS` and Tool library HTTP connections.
It leaves system trust and an existing launch setting unchanged.
Use a regular file up to 4 MiB owned by you or root, without symlinks or group or public write access.
Reselect a changed file or choose **Remove override**.
Restart Multplx and its background service after changes.

### Codex hooks

Trusted personal hooks and managed hooks can see prompts and tool activity across projects, run commands and change or block actions.
If a permission hook can approve automatically, sessions requiring manual decisions can be blocked.
Review the hook notice and ask your administrator about any conflicting policy.
Keep mandatory hooks in place.

### Codex personal instructions

Codex can include its profile's `AGENTS.md` in requests for the main conversation and workers, including resumed chats.
Open **Settings → Personal instructions** to review the file and use the info button to check its scope.
Your draft stays in the editor when you switch Settings pages.
Use **Revert** to discard unsaved edits or **Save** to write them.
**When the editor says Shared with Codex CLI, saving also changes instructions outside Multplx.**
Wait for active Codex work to finish before saving.
Saving empty text clears the contents and leaves the file in place.
If the file changed or the save could not be confirmed, copy any edits you want to keep before choosing **Revert** to reopen the file.
If you change accounts, reconnect the original profile to see its draft.

Keep secrets out of these instructions.
Existing conversations can retain earlier instructions in their history.
Multplx's assignment, permissions, tools and approval rules take priority over personal preferences.
Project workers are asked to check applicable guidance in the assigned checkout as needed.
Opening a project does not automatically load every project's instructions or grant trust to its settings.

Use an ordinary, user-owned UTF-8 file up to 64 KiB.
Codex can use a safe, approved read-only file, but the editor stays closed until it is writable.
The editor rejects links, executable files, files writable by other users and profiles with `AGENTS.override.md`.
Codex itself can use that override instead of `AGENTS.md`.

### Costs and limits

**Using a connected account can incur charges under its current billing terms.**
Check the provider dashboard before sending work.
A login, model listing or usage reading cannot guarantee a free turn or impose a spending cap.
Multplx does not enable extra usage or purchase credits.
The provider enforces billing, rate limits and organization policies.

**Settings → Usage** shows daily token totals by provider over 7, 14 or 30 days.
Check for missing or partial data when comparing days.
Refresh **Account limits** for each provider separately.
A quota reading cannot tell you how much you spent.
Missing windows or balances establish neither available funds nor exhaustion.
Authorized usage can proceed unless a required check fails or a restriction applies.
An explicit spending or rate limit can pause work even while the account stays signed in.

- Codex can report organization allowances, credits or rolling limits.
  An enterprise ChatGPT workspace can use SSO without a separate API key.
- Claude Code can report personal, Team or Enterprise usage, including enabled additional spending.
  Plan labels can vary across checks.
  The CLI must still establish the user and applicable organization unambiguously.
  An API key or cloud provider name alone cannot identify the user.
- For Cursor, choose **Use my Cursor plan** only if you accept possible charges even when the remaining balance is unknown.
  Approval follows the verified account, profile and team through compatible upgrades.
  A changed identity needs verification.
  To withdraw consent choose **Stop using my Cursor plan** in **Models & accounts**.

## Home and direct conversations

The composer on Home addresses the orchestrator.
Graph labels appear only when you hover over an agent or move keyboard focus to it.
The center animates during the orchestrator’s turn, or shows a static cue with Reduce Motion.
Hover over or focus the center to see the **Working** label during that turn.
A soft light sweeps from left to right across each worker or sub-orchestrator while it works.
The light stops when the agent waits for input or approval, or when Reduce Motion is on.
VoiceOver can read each agent’s name and status even when the label is hidden.

Select the orchestrator or press **⌘1** to open the full conversation.
Select a worker or sub-orchestrator on the graph to message that agent directly.
With the graph focused, use the arrow keys to move between agents and Return to open Chat.

In the full-window conversation, choose an agent under **Threads** on the left.
The current thread is highlighted and each draft stays with its conversation.
Use [Paste Secret](#paste-a-secret) to attach a name to a draft without putting the credential in the message.
A pencil beside another thread means you have a draft there.
Use **Tree** to see who delegated each assignment or **Status** to group agents under **Needs me**, **Working**, **Waiting** and **Done**.
Hover over a thread’s provider icon to see the reported model.
**Requested** means the provider hasn’t confirmed the model yet.

Switch between **Chat** for messages and **Timeline** for events.
Timeline shows the newest events first.
Check **Tasks** and **Git** on the right for the session’s work and pull requests.
Drag the divider beside the right panel or focus it and use the left and right arrow keys.
Multplx saves one width for the **Tasks** and **Git** panel and another for **Side Chat**.
If a panel is hidden, choose **Show threads** or **Show Tasks and Git** in the header.
Choose **Close conversation** (×) or press Escape to return to Home while work continues.

Click the model in the composer to see choices grouped by connected provider.
Select a model, set **Reasoning effort** if available and choose **Save**.
To change only the effort, choose a level directly in the composer.
For Codex, **Persistent** appears after **Ultra** when the selected model and account support it.
A model change applies to the next turn and keeps your draft and [permissions](#session-permissions).
Use **Settings → Chat → Permissions** to review or change access.

Open **Context window** in the composer to see the tokens used, total capacity and percentage used together inside the bar.
If the provider does not report capacity, the panel shows **Unavailable**.
Check [Usage](#costs-and-limits) separately for account limits.

For an eligible Codex or Claude conversation, wait for the turn and queue to finish.
Open **Context window** and choose **Compact** to reduce the context the provider carries forward.
Check the outcome there before retrying.
Compacting keeps the same session, local history and drafts.
Cursor does not support manual compaction in Multplx.

Drag the graph to look around. Click the **Multplx** logo or name at the top left to recenter it.
Once you or the parent accept a result and nothing is pending, the agent leaves the default graph.
By default, a coordinator stays visible while a child still has work.
An accepted follow-up brings a completed agent back to the active graph unless you hid it.

### Start an individual thread

Choose **+** at the top right of Home or **New Thread** in the **Threads** sidebar.
Both open a blank draft in the current session.
If you already have a blank draft, you return to it.
Type a message, add a file or insert a reference before choosing **New Thread** again to keep separate drafts.
You can return to your saved drafts in **Threads** or choose **Discard draft** beside one to remove it from this Mac.
An empty draft disappears from the list when you leave it.
Each draft keeps the project selected when you opened it, or uses a private workspace if none was selected.
Check the model and reasoning effort in the composer before sending your first message.
Drafts stay off the graph and out of **Tasks** until you send a message.
Sending the first message gives the thread a [short title](#chat-titles).
Other agents see a label such as **Thread 1** in their directory.

Select the thread on Home or in **Threads** to continue.
It answers you directly and has no parent.
It can delegate parts of your request when useful.
Those agents appear under the thread on the graph and report back to it.
The orchestrator receives no automatic updates from that branch.
[Session permissions](#session-permissions) and approval requirements still apply.

After the first message, it can [exchange messages with other agents](#how-agents-message-each-other) in the session.
Use [@ references](#reference-another-chat) to share a conversation with it.

### Chat titles

Multplx gives each new session or individual thread a two- to six-word title on your Mac when you send the first message.
You can find the title in **Chat history** for a session, or in **Threads** and on Home for an individual thread.
The orchestrator keeps its role label. Existing conversations and named tasks keep their names.

For a short text opening, Codex can refine the title once when it answers.
Multplx requests low effort on the conversation’s model, with no tools or new chat turn.
It skips this request for drafts, attachments, chat references, recognized secrets and messages over 1,024 bytes.
Claude Code, Cursor and chats without a usable reply keep the local title. Multplx never retries or switches providers for a title.

Codex uses the conversation context, so even a short title can count toward plan limits or incur API charges.
When [prompt suggestions](#prompt-suggestions) are on, the orchestrator’s first title and suggestion share a single request.
Turning suggestions off still allows the title request.

### Find an agent, message or decision

On Home, open **Search agents** (**⌘F**) and type a name or phrase.
**Agents** (**⌥⌘1**) finds names and task titles in the current session, including hidden agents.
Choose **Everything** (**⌥⌘2**) to search saved sessions for titles, agents, task descriptions, messages, questions, decisions and results.
For example, enter a phrase from an earlier reply and switch to **Everything** without retyping it.

Choose **Show more results** to continue through the list.
Use the arrow keys and Return to open a result in its original session.
If a message is outside the visible chat history, Multplx opens a read-only view of the match.
Choose **Show chat** to return to that conversation.
Drafts stay with their original conversations and hidden agents stay hidden on the graph.
A message you’ve sent stays searchable while it’s queued or on hold.
If you’re editing that message, search shows the saved text until you save the edit.
Search runs locally and skips drafts, unsaved edits, attachment contents and private provider records.

### Ask a question in Side Chat

Open the full **Chat** window for the orchestrator, a sub-orchestrator or a worker.
Choose **Open Side Chat** in the header to replace **Tasks** and **Git** on the right.
To ask about a passage, select text in a reply and choose **Ask in Side Chat** or press **⇧⌘S**.
In an expanded HTML preview from a reply, select text and right-click it to find the same action.
Review the quote, type your question and send it when ready.
Your original draft stays in place and the agent can keep working.

The first question starts a separate conversation with the same provider, account, model and assigned folder.
It includes a limited excerpt from the original conversation and available progress, even during the first turn.
Side Chat can read newer messages from that conversation on demand.
Drafts, queued messages, private provider history and other conversations stay out of the excerpt.
Each turn uses the account’s [provider allowance](#costs-and-limits).
Check [session permissions](#session-permissions) before asking for changes.
With **Full access**, Side Chat can edit the same files the agent is working on.

Ask follow-up questions in the panel or choose **New side chat** for a different topic.
Closing the panel leaves the original turn running.
Reopen the panel in the same conversation and choose **Side chat history** to find earlier exchanges.
Review any permission requests in that side chat.
Closing an empty side chat discards it.
To share an answer, choose **Add to chat** on that reply.
Review the quoted answer in the original draft before sending it.
Press **⌘Z** there to remove the quote and keep your earlier draft.

### Reference another chat

On Home or in a chat, type `@` followed by part of an agent’s name or session title, such as `@Release Notes`.
To search only chats without changing your draft, click **@** next to **+** in the composer.
Choose a chat from this session or an earlier one.
You can reference an earlier chat even in the first message of a new session.
For a chat in this session, you can also drag its avatar from **Threads** into the composer.
Attach up to four other chats per message and use **×** to remove a reference before sending.

Once your message arrives, only the receiving chat gains read-only access to the referenced chat’s visible message text.
That access continues after a [handoff](#hand-off-an-assignment) and includes **later messages**.
The agent can read messages on demand once they’re final, so tell it what to look for.
Drafts, queued messages, unfinished replies, attachments and private provider records stay out of the reference.
A reference doesn’t send the transcript automatically or let the agent message the other chat.

### How agents message each other

Agents can message each other directly within one session, even across projects and providers.
For example, a reviewer can ask the agent writing the tests which case failed.
The reviewer can search by name or assignment and check who’s available.
The test writer can reply without you linking the agents or relaying the question.
Messages identify the sender and share text without granting access to the other conversation.

A message can wake an idle agent.
A busy agent finishes its current turn and handles any earlier queued work before receiving the message.
Extra turns count toward [provider usage](#costs-and-limits).
A message cannot override a pause, approve an action for you, transfer an assignment or reopen completed work.

### Hand off an assignment

To change course or continue after a [usage limit](#costs-and-limits), open a worker’s or sub-orchestrator’s chat on the graph.
Handoff is available for assignments only. The orchestrator and individual threads have no parent assignment to transfer.

1. Choose **Handoff** (**⌃⌘H**) beside the close button.
2. Pick a model from a connected account and set the reasoning effort if available.
   Add a direction if useful, such as “Keep the edits and run the tests before changing anything else.”
3. Confirm with **Handoff** (**⌘↩**) or choose **Cancel** to leave the current turn running.

Multplx verifies that the previous turn stopped before starting a fresh provider session for the same assignment.
The task, checkout, conversation and permissions stay in place.
The new model receives the brief, your direction, answers awaiting a reply and selected excerpts from recent progress, guidance and decisions.
Drafts, attachments and tool approvals stay out of the handoff.
Multplx notifies the agent’s direct parent.
For nested assignments it also notifies the conversation that started that branch, either the orchestrator or an individual thread.

If Handoff is unavailable, wait for any active tools to finish and resolve pending approvals in **Inbox**.
For an unconfirmed handoff, choose **Check status** and review the conversation before trying again.
Review any paused messages before choosing **Resume queue**.

### See a diagram in Chat

Try asking an agent, “Show how a change moves from draft to review as a Mermaid flowchart.”
When the reply is complete, the diagram appears alongside the explanation.
Hover over a visual or focus its controls to reveal the toolbar.
Scroll within an oversized preview to see more.
Choose **Expand preview** to fill the window, **Show source** to inspect the markup or **Copy source** to reuse it.

For a flowchart or sequence diagram, ask for a simple `mermaid` code block.
For a custom chart, ask for static HTML or standalone SVG in an `html-preview` or `visualization` block.
Ordinary `html` and `svg` blocks stay as code.
If a diagram uses unsupported syntax, you can still read its source.
For a saved report, [open its file link](#open-a-local-file).

### View images in a reply

Ask the agent to share a result, such as “Take a screenshot of the chart and show it here.”
PNG, JPEG, WebP and GIF images the agent shares appear in its reply and stay with the saved conversation.
If the images from one turn don’t all fit, scroll sideways or choose **Previous image** and **Next image**.
To see an intermediate capture, expand the relevant tool in the agent’s activity.
Unsaved intermediate captures can expire after seven days or sooner if storage fills up.

Open an image and choose **Actual size** to see it at 100%.
Zoom in and drag to pan, or choose **Fit to window**.
Use **Copy image** to paste it elsewhere or **Download original** to save a new file.
In a writable conversation, choose **Save as artifact** to keep it in the workspace.
With Reduce Motion on, choose **Play animation** to start an animated GIF or WebP.
If an animation is too large to play, the viewer shows its first frame.
**Download original** keeps the full animation.
Choose **Close image**, click outside the image or press Escape to return to Chat.

### Prompt suggestions

Prompt suggestions are on by default in new workspaces. Turn them on or off under **Settings → Chat → Workspace → Prompt suggestions**.
Upgrading keeps your current setting. Older workspaces that have no saved value stay off because earlier versions also omitted the value when you turned suggestions off.
Home and Chat share the orchestrator’s suggestion, even when the latest reply is more than two days old.
Opening an individual thread, worker, sub-orchestrator or Side Chat can show a suggestion for the latest completed reply up to and including 48 hours later.
The window starts when the answer finishes.
Pending work, approvals, uploads and sensitive requests can prevent suggestions.

- **Codex** samples the existing conversation at low effort without starting a new chat turn.
  A first reply can supply a title and a suggestion in one request.
- **Claude Code** sends its own suggestion after the reply.
  If Claude sends none, Multplx leaves the composer empty.
- **Cursor** can supply its own suggestion.
  If it sends no suggestion update, Multplx asks the same model once in a separate read-only session using excerpts of the last exchange.
  Multplx keeps the chat’s effort and speed settings.
  While Cursor replies, Multplx may prepare a connection without sending any text.
  If Cursor returns an upgrade notice, check the model, effort and Fast setting for your plan.
  Multplx never uses that notice as a suggestion.

Press Tab or Right Arrow, or click the Tab key beside a suggestion, to insert an editable draft.
This never sends a message.
Typing hides the suggestion. Clearing the draft or undoing the insertion brings it back.
Use **Command-Z** to undo a draft edit and **Shift-Command-Z** to redo it.
Sending a message clears that composer's undo history.
Escape dismisses it for that reply across both views.

Suggestions are held in memory.
Reopening the app can cause a new request.
Predictions can count toward plan limits or incur charges even if you ignore them.
The **Usage** widget can undercount costs for provider-generated suggestions and on-demand reads.

### Start or revisit a session

Choose **New session → Start new session** on Home to start with just the orchestrator, an empty Chat and a fresh Timeline.
Earlier work can continue and may still need your input.
Settings, connected accounts and registered projects remain available across sessions.

Open **Chat history** (**⇧⌘H**) and choose a session to return to its graph, tasks, Inbox and conversations.
The selected session is marked **Current**.
Switching sessions leaves drafts with their original conversations and does not resend messages.
Use [**Search agents**](#find-an-agent-message-or-decision) (**⌘F**) to reopen a conversation.
To continue, the provider must recognize the saved session in its original workspace and account.
Multplx also checks that the selected model and permissions still fit the assignment.

## Queue, Steer and Stop

Check the recipient and assignment before sending.
Multplx saves drafts, attachments and queued messages locally for their original conversation.
Switching agents or reopening the app preserves saved drafts.
Press Return or choose **Send** to see your message and continue typing immediately.
Its appearance in the conversation doesn't confirm delivery.

- Open a message's details to see whether it is **Queued** for another turn.
- **Guidance rejected** means the provider didn't accept it into that turn.
  Open the message to review it before choosing **Retry message** to send a new request.
- For **Guidance unconfirmed**, review the conversation before sending the same instructions again.
- For **Delivery unconfirmed**, choose **Check delivery** on that message once connected.
  Sending the same text again creates another request.
- For a **Failed** submission, choose **Retry** to queue it, **Edit** to correct it or replace missing attachments, or **Remove** to discard it.
  Retrying a failed Steer queues a new request.

Choose **Settings → Chat → When busy** to set how follow-ups work.
The orchestrator and each worker have separate settings.

| Action | Effect in the selected conversation |
| --- | --- |
| **Queue** (default) | Saves the message for a later turn in arrival order. |
| **Steer** | Guides an active Codex or Claude turn, or cancels the current Cursor request and continues in the same conversation. |
| **Stop turn** | Requests a stop without a replacement and pauses this queue until you resume it. |

Steer keeps the earlier queue intact.
Claude reads guidance between tool rounds or after its current response.
On supported Cursor connections, Steer pauses briefly and cancels the current request.
Only after Cursor confirms cancellation does your guidance start a new turn in the same conversation, ahead of earlier queued messages.
If cancellation is unconfirmed, the queue pauses with your message and attachments saved at the front.
Review the conversation and queue before resuming.
When Steer is unavailable, the composer shows **Queue** and Return queues your message.
If the turn changes before Multplx can accept the request, check the conversation before trying again.
The square **Stop turn** button remains available while you type in an active conversation.
While typing in the Home composer, press **Command-Period** to stop that turn without sending the draft.
After a confirmed stop with no queued messages or outstanding work, choose **Resume chat** on Home or in the orchestrator conversation.
Your draft stays unsent until you choose **Send**.
Open the full conversation to edit or delete queued messages and **Resume queue** when ready.
A held edit keeps its place and blocks later messages.
If recovery replaces the agent, edit any queued message with [chat references](#reference-another-chat) before resuming.
Check which chats you want to share with the replacement, remove any others and choose **Save edit**.
If the assignment changes, open **Review previous drafts** where offered.
Use **Check delivery** before copying unsent text to a new draft.

Stopping or steering a parent leaves its workers running.
To stop several turns, click the coordinator’s name in Chat and choose **Task → Task actions → Stop Team…** where available.
Review the list before confirming.
A saved message can still be waiting for capacity, provider access or a decision.

The Mac app starts Cursor Agent without its background codebase helper so it releases the working folder between turns.
Cursor’s semantic code search and language-server diagnostics are unavailable in these chats.
Starting Cursor outside Multplx still uses your usual settings.

### Concurrent agents

In **Settings → Preferences → Agents**, type or paste a positive whole number in **Concurrent agents** and press Return or choose **Save**.
The workspace keeps your saved number across restarts and upgrades.
The default of 8 now allows eight background agents plus the main orchestrator.
The orchestrator stays available even at 1.
Each active worker, including an individual thread, or delegated coordinator uses one spot across all sessions.
Idle agents, saved chats and queued requests use none.
At 1, an individual thread or delegated coordinator must finish its turn before its child can use the same spot.

Increasing the number lets eligible work start immediately and can increase usage.
Lowering it lets current work finish.
New agents start as soon as the active count falls below the limit.
An unconfirmed stop still occupies a spot.
Check the waiting task for constraints such as dependencies, provider availability or approvals.
This setting is independent of Codex’s native subagent setting, `agents.max_threads`.

## Review work and decisions

To start a task, ask the orchestrator in chat and name the project if needed.
To track it, open the **Tasks** widget or press **⌘3** on Home.
Scroll horizontally to see tasks grouped by status.
Questions, approvals and blockers appear in separate columns.
Look in **Needs review** for reports awaiting acceptance.
**Completed** starts with the ten most recent completions.
Choose **Load more** for older tasks.

Select a task title to see the provider icon and reported model when available.
**Model not reported** means the provider hasn’t confirmed which model handled the task.
Choose **Open chat** (↗) to reach the same conversation and draft as on the graph.
For files across tasks, choose [**Browse artifacts**](#open-a-local-file) in the board toolbar.

In Chat, click the agent’s name for more options.

- **Task** shows the assignment, pending decisions and [available actions](#finish-or-keep-an-assignment).
  Compare **Requested model** with **Actual model** when both appear.
  Choose **Open in Tasks** to find the assignment on the board.
  For a question, select a suggested answer or type your own, then choose **Answer**.
  The question shares its reply draft with Inbox, where the button is called **Reply**.
- **Files** shows the agent’s evidence and **Review work** when available.
- Use **Hide from graph** or **Restore to graph** to change visibility.
  A hidden agent keeps working and its decisions still reach Inbox.

Use the circled check at the top of Home for **Inbox → All events**, newest first.
Search loaded events or filter by **Questions**, **Approvals**, **Updates** or **Results**.
Select a row to expand it in place.
Use its arrow to open the conversation or close Inbox to leave a decision pending.

- **Questions** show an answer field or choices.
  Check the sender and assignment, then choose **Reply**.
- **Approvals** show the requested operation and scope.
  Review both before choosing **Allow** or **Decline**.
  For a [secret request](#review-an-agent-request), check the exact recipient before allowing access.
  A chat reply cannot approve a tool request.
  Check the recorded decision and the agent's activity for the outcome.
- In **Results**, expand a report and use the arrow to jump to the original message when available.
  The agent’s **Timeline** also lists result events.
  Use the **Acknowledge result** checkbox in Inbox to record that you saw the report.
  Review the work separately before accepting it.

For a live Codex input request, review the source and enter only the requested nonsecret value.
The provider receives the answer and can retain it.
Decline requests for secrets and use the service's own login instead.
Saving an answer, sending it and receiving acknowledgement happen separately.
If delivery is uncertain, choose **Check delivery** before responding again.

### Preview a sent attachment

When sending files, you can attach up to eight files totaling 512 KiB.
Use plain text or images supported by your model. For PDFs, choose Claude.
If Multplx can't send a file, remove it from the draft and try again.

Expand your completed message in its original conversation and click **File** or a numbered file.
Files follow the order in which you sent them.
The preview shows plain text, including Markdown source, or the first frame of a PNG, JPEG, GIF or WebP image.
It uses the saved copy and keeps links inactive.
Previews require a live workspace and the account that owns the conversation.
Files from earlier assignments or before a handoff may no longer be available.

### Open a local file

Click a local file link in Chat to read it in a viewer that fills the window.
With the keyboard, focus the file’s **Open** button and press Return or Space.
You can also select a file under **Files** in an agent’s conversation or choose **Browse artifacts** on the task board.
The viewer opens HTML reports, formatted Markdown, text and code, images and PDFs.
For a file with an unusual extension, include its path or use a Markdown link.
This keeps API names such as `workspace.summary` readable as code.

Choose **View source** to inspect the markup or **Preview** to return to the rendered document.
If you follow a file link in Markdown, choose **Go back** to return to the previous document.
HTML previews in files and [inline replies](#see-a-diagram-in-chat) disable links, scripts, downloads and external resources.
To open a linked file, ask the agent for a direct link in Chat.
If a file moved or is too large to preview, ask the agent for an updated link or a smaller copy.
Choose **Close preview** or press Escape to return to your previous view.

### Choose models for new tasks

To choose in chat, name the task, provider and full model name or ID.
Include the reasoning effort if you want a particular level.
When your request matches one available model and supported effort on a connected provider, Multplx skips model confirmation.
You can name the provider first (`Use [provider] for [model]`) or the model first (`Use [model] through [provider]`).
For several workers, say which choice applies to each task.
If several providers qualify and you leave the provider unclear, Multplx asks you to choose even under **Full access**.

Open **Inbox → Questions** if a choice is unclear or unavailable, if you request additional provider controls or if you ask to pick in the app.
Check the provider, model and available options for each pending task.
If the parent is archived, choose **Restore entry** before choosing models.
The open picker keeps compatible choices during a refresh or reconnection.
If a task, account or option changes, review the affected choices again.
Choose **Start task** or **Start tasks** once, then use **Check delivery** if the outcome is uncertain.
**Later** leaves the request in Inbox.
Use **Cancel task** or **Cancel tasks** only to stop the listed assignments.

### Finish or keep an assignment

Check reported commits, tests, limitations and source artifacts before accepting a result.
Implementation, review, publication and merge are separate outcomes.
Only humans merge pull requests.
A template describes stages and decisions.
Its presence in the bundle does not start a workflow.

In Chat, click the agent’s name and choose **Task → Task actions**.
Review the effect of each available action before confirming it.

- **Mark complete** records your acceptance of a verified result.
  For a standalone researcher without a project, an eligible final reply can serve as the report if the parent can still receive it.
- **Cancel assignment** stops remaining work on that task and keeps its history.
  Resolve live permission requests and send or delete queued drafts first.
- **Archive entry** moves an eligible conversation to history.
  Finish outstanding decisions and dependent work first.
  **Restore entry** brings it back without starting a turn.
- **Retire agent** permanently ends follow-ups.
  Multplx can move an unchanged, unused managed checkout to a recovery folder while keeping its files and branch.
  Check **Review work** for the location.

To send a follow-up or resume a queue, restore any archived coordinators above the worker first.
If a coordinator has closed, review the worker’s result and use **Mark complete** or **Cancel assignment** where offered.
Accepting the result keeps it in history without reopening the closed coordinator.
Ask the orchestrator for a new assignment to continue the work.
To clear space while work continues, [hide the agent](#review-work-and-decisions).

## Workspace settings

Open **Settings** on Home for the orchestrator, or press **⌘,** in a conversation and check the recipient under **Chat → Current conversation**.
In Settings, press **⌘K** to search for a page or control.
Use the arrow keys and Return to reveal a match without changing its value.
For example, search for “permissions” to see the current chat and new session defaults separately.
Clear the search to restore the sidebar.
Closing Settings returns you to the workspace.

- **Chat** controls the selected conversation's model, reasoning effort, permissions and busy behavior where available.
  Wait for the current turn and queue to finish before changing the model or [session permissions](#session-permissions).
- **Chat appearance** lets you preview text size, text color and background.
  When the colors have too little contrast, Multplx automatically uses black or white text for readability.
  **Reset colors** restores automatic colors and keeps your text size and conversation width.
- **Personal instructions** lets you [edit Codex personal instructions](#codex-personal-instructions).
- **Widgets** controls the [Home layout](#home-widgets) and manages [custom widgets](#create-a-custom-widget).
- **Secrets** lets you [save credentials and manage who can use them](#secrets).
- **Projects** manages local checkouts.
  Select a row for details or use **Filters** to find a group.
  Changing the selected project leaves previous assignments bound to their original checkout.
- **GitHub** manages [accounts and repository access](#github).
- **Models & accounts** shows provider connections and **Current chat**.
  Saving a choice links that chat to the selected account.
  Existing sessions and workers keep their provider.
  **Current chat** shares the selection in **Chat**.
  Under **Defaults for new sessions**, choose models for **Orchestrator**, **Workers** and **Researchers** separately.
  Multplx checks the package, account, model and plan consent for each role, including coordinators, sub-orchestrators, reviewers and implementers.
  If a usage limit or unfinished upgrade blocks a provider, resolve it before assigning work.
- **Tool library** lets you share reviewed [skills and MCP servers](#skills-and-mcp) across providers.
- In **Skills**, choose **Add skill** to import a trusted skill manually.
  Select `SKILL.md` for instructions alone or its folder to include [scripts and supporting files](#using-a-skill).
  For library skills, return to **Tool library** to edit access.
  Open a skill in **Skills** or **Tool library** to read its `SKILL.md` and any **References** without running it.
  To change an imported copy, choose **Edit skill** and then **Save**.
  To attach a skill, use the skill control next to the file attachment in Chat.
  If you edit a skill already in your draft, remove the old attachment and choose the skill again.
  Turn off the switch to disable a skill in Multplx while keeping its files.
  Providers can still discover skills independently.
  **Remove** archives the imported copy and leaves the original in place.
  Multplx keeps previous versions and removed copies in the private workspace outside the active catalog.
  Only imports that Multplx can verify support editing and removal.
- **MCPs & integrations** lets you [find and manage integrations](#find-and-manage-integrations) or [add a local server](#adding-a-local-server).
- **Usage** shows [token activity and account limits](#costs-and-limits).
- **Preferences** includes [concurrent agents](#concurrent-agents), [worker access](#ask-an-agent-to-change-settings), notifications, menu bar options and [background work](#closing-the-window-and-quitting).
- **Updates & recovery** lets you [check for app updates](#updating-the-app), review component status and recover interrupted work.

Web links you open from chat use your default browser.
Review the destination before sharing files or authorizing third-party access.

### Assign work across providers

Connect each provider you want to use.
In **Models & accounts**, set role defaults for new agents or name the provider and model in your request.
For example, ask a Codex orchestrator to assign research to Claude Code, implementation to Cursor Agent and review to Codex.
Check the model and options available for each role.
Where offered, thinking and reasoning effort are independent choices.
Unrecognized controls can remain at their provider default.

Each agent uses its own provider's account, costs, policies, tools and model options.
A Codex connection to Slack or Google Drive gives no access through Claude or Cursor.
Use an independently authorized connection for the other provider.
If an assignment stalls, check the affected provider and model before changing anything.
Other agents can keep working independently.
If a saved role no longer matches an account, choose an available model in **Inbox** when prompted or save the role default again against the verified connection.
A change of defaults does not transfer existing work to another account.

### Ask an agent to change settings

Ask the orchestrator to show available preferences, preview a change or request an action.
Try “Change my chat font size” or “Show me which skills I can assign to researchers.”
The agent can discover supported operations, including model defaults, project registration, skill imports, MCP servers, widget placement and notifications.
The orchestrator can change ordinary preferences directly.
Sensitive settings and workspace actions require your review.
Some actions open a Mac control for you to finish.
Check the result there.

Open **Inbox → Approvals** for proposed changes to agents, tools and preferences.
Review who requested each sensitive change and its scope before choosing **Allow once** or **Decline**.
If the target or tool details have changed, decline and ask for a fresh proposal.
If a decision is unconfirmed, use **Check decision** before trying again.
Sign-in, credential entry, spending consent and approvals stay with you.

Manage access under **Settings → Preferences → Agents** and inspect **Change history** on the same page.
New workspaces start with **Worker access** on so workers can read and change ordinary preferences.
Upgrades preserve your existing choice.
Sensitive changes still need your review in Inbox.
[Command line access](commands.md#configure-the-running-mac-app) stays off until you enable it and pair the local CLI.
Pairing lets the CLI request changes for your review without granting shell permissions.

**Change history** keeps the latest 64 entries, including declined changes.
A submitted request can still fail, so check the outcome before relying on it.
Use **Undo** where offered for preference values that have not changed since.
This cannot undo external actions.

#### Let workers propose new servers

Turn on **Worker access** before enabling **Worker MCP proposals**.
The second switch defaults to off, including when upgrading with **Worker access** already on.
Turn it on only if you want workers to propose new servers.
It does not grant permission to browse the server inventory, edit existing entries, manage credentials or enable automatic startup.

Review each request in **Inbox → Approvals**.
For a local Tool library command, check the program, arguments and recipients before approving.
Approval lets those recipients use it on demand, and listing tools can start the program.
Turning off either switch cancels pending worker server requests and leaves **Worker MCP proposals** off.
To withdraw access already granted, [manage the server](#find-and-manage-integrations) separately.

### GitHub

Open **Settings → GitHub** to see the accounts detected by GitHub CLI, including enterprise accounts.
Check the hostname and username before choosing **Connect**.
Multplx can reuse a verified active login.
For an inactive account, **Switch…** asks whether to change the account used by other GitHub CLI commands on that host.
Each connected CLI host can read pull requests available to its verified account, including repositories absent from search.
Use the full pull request URL to identify the host.
A connected CLI account can also approve, update and merge pull requests after you confirm each action. GitHub enforces your repository permissions and branch rules.
Access is independent of provider sign-in and local project registration.

- Without a bundled GitHub App registration, Multplx uses the active GitHub CLI account on the selected host.
  If prompted, install GitHub CLI or choose **Continue in browser** after reviewing the permissions.
  This changes the active CLI login.
  GitHub CLI requests repository, organization and gist permissions including write access, and may save credentials in plain text if secure storage fails.
  Disconnecting Multplx leaves the CLI signed in.
- A distribution with a registered GitHub App can use browser device authorization and private Keychain storage.
  Enter the device code only on the indicated GitHub host.
  The App needs device authorization and read access to metadata, checks, commit statuses and pull requests on selected repositories.
- For a missing Enterprise Cloud or Server host, choose **Add another host**, check the HTTPS host and start your organization's SSO session.
  If required, enter the public client ID of an approved GitHub App.
  Never enter a token or client secret.

Choose **Refresh GitHub accounts and access** after sign-in, permission or SSO changes.
GitHub App connections remain limited to the repositories selected for that installation.
Disconnect locally or open **Review GitHub access → Review or revoke on GitHub** to withdraw the grant.
Revoking GitHub CLI access affects other CLI sessions.

### Session permissions

In **Settings → Chat → Permissions**, choose a mode under **New sessions** and click **Save default**.
The default applies to agents and orchestrator sessions created after you save.
Existing conversations keep their permissions, even before their first message.

- **Full access** is the default for all roles, including researchers and reviewers.
  Agents can run commands, change files outside the assigned checkout and use the network without asking first.
  A separate checkout and a role's tool list do not confine file access.
  Your provider, organization and macOS can still restrict operations or require approval.
- **Workspace edit** allows implementers and individual threads to edit their assigned checkout.
  Sessions without a qualifying checkout start with **Read only**.
- **Read only** lets agents inspect files without permission to edit them.

For one conversation, press **⌘,** in that chat and open **Chat → Permissions → Current conversation**.
Choose the access for future turns and click **Save**.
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
The same session permissions apply to provider and shared MCP tools, including calls made through plugins or while following skill instructions.
Delegating again cannot raise access above a saved parent limit.
Review any individual tool requests in **Inbox → Approvals** and answer questions separately under **Questions**.
Claude Code can require a decision when it cannot verify an assigned tool or an additional rule requires review.
Cursor can require confirmation for individual actions even in **Full access**.
With **Read only**, Claude Code and Cursor may ask for one-time access to an external service.
That decision can affect remote data outside local file limits.
Cursor may show only a generic action name without the arguments.
Decline if you cannot verify what the action will do.
Multplx rejects requests marked as destructive or potentially writing data in this mode.
See [Approving server access](#approving-server-access) for review options and permission limits.

With **Full access**, Multplx requests Cursor trust automatically for the exact scratch folder or project checkout assigned to the conversation on first use.
This can enable project settings, including hooks and MCP servers. Cursor can retain this trust across accounts and after disconnecting.
Restricted sessions require review for new folders.
If Cursor needs workspace trust, choose **Review Cursor workspace trust** or open the Cursor Agent account details in **Models & accounts** and look for **Workspace trust**.
Select the conversation, choose **Review folder…** and check the exact assigned worktree or Multplx working directory.
Choose **Trust this folder** only if you trust its contents.
At the next launch Cursor can save trust for that folder, its descendants and possibly folders with similar paths.
Trust can apply to other accounts and persist after disconnect.
Ask Cursor support or your administrator about removing it.
This decision does not approve a tool, send a message or grant plan access.
Alternatively, copy the exact path, navigate there in Terminal and run `cursor-agent` interactively to review Cursor's own trust prompt.
Avoid granting trust to a parent directory.
Return to Multplx and review the queue before resuming.

## Secrets

Use a saved credential by name for an [agent request](#review-an-agent-request) or [private widget feed](#connect-a-private-feed).
Keep the value and any vault passphrase out of chat, shared files and widget code.
Saving a secret or sending its name grants no access.

### Save a secret

In **Settings → Secrets**, choose **Add secret**.
Pick a name safe to share in chat.
For **Custom…**, type one or two lowercase words of 2 to 10 letters each.
Use at least 4 letters in total and join two words with a hyphen.
Enter up to 4096 UTF-8 bytes in the secret field.

- Homebrew and standard development builds use an encrypted vault for this workspace.
  Choose **Set Up Vault…**, enter and confirm a new passphrase, then choose **Create Vault** and **Save**.
  The passphrase must be 20 to 256 UTF-8 bytes, including spaces.
  Multplx cannot recover it.
- On signed releases with a private macOS Keychain group, choose **Save in Keychain**.
- For temporary storage, select **Use until quit** and choose **Save until quit**.
  Temporary secrets start with `temp-` and stay available in memory even when you lock the vault.

Choose **Lock** to close the encrypted vault.
It locks automatically when your Mac sleeps or you switch users.
After a lock or restart, choose **Unlock…**, enter your passphrase and choose **Unlock**.
Reconnect widgets that used the vault.
Saved [agent permissions](#change-agent-permissions) can resume after unlocking.

### Paste a secret

Copy just the credential and focus the composer on Home, in Chat, in Side Chat or in a queued message you’re editing.
Choose the **Paste Secret** shield, use the editor’s context menu or press **⌃⌘V**.
Multplx treats all copied text as one value and leaves the clipboard unchanged.

Set up or unlock the vault if prompted, or select **Use until quit**.
Choose **Save & Attach** to add a generated name to your draft.
Removing the name leaves the secret saved.
If saving fails, check **Settings → Secrets** before retrying.
Review the draft before choosing **Send**.
The chat receives the name, guidance on permitted use and your message.

Ordinary paste can detect some common tokens, authorization headers and assignments.
It can miss credentials and does not check typed text, files or images.
Confirm each detected value separately.
**Stop** keeps earlier saves and attached names.
**Keep other text** skips remaining detected values and pastes the rest.
If you accidentally send a credential, revoke it at its source.

### Review an agent request

Type the saved name or attach it, then explicitly ask the agent to use it.
The agent needs a verified account and an active turn.
Side Chat and **Read only** sessions cannot request access.

Open **Inbox → Approvals** within two minutes.
Choose **Review secret request** and check the agent and secret name.
If the request arrived while Multplx was inactive, you may see **Run if allowed or review** instead.
This button immediately runs a matching **Always allow** action or opens the review.

- **HTTPS GET** requires **Workspace edit** or **Full access**.
  Enter a direct HTTPS address from the service and choose **Review destination**.
  The service receives the [bearer token](#https-requirements) in the authorization header.
- **Local program** requires **Full access**.
  Click **Choose trusted program…**, select a [local executable](#prepare-a-local-program) and click **Review**.
  **The program can read, keep or forward the secret.**

Verify the destination before choosing **Allow once** or **Always allow**.
**Deny** stops the request.
Closing a review cannot cancel an action already sent.

#### Check the outcome

The agent receives only the outcome, without the secret, response body or program output.
In **Inbox → All events** or **Approvals**, **Automatic secret use** shows up to four recent results for up to five minutes.
Entries show the action type, time and status without the secret name or recipient.
Switching away from Multplx clears these entries.

If you see **Failed**, **Unavailable** or **Result unconfirmed**, check the recipient before making another request.
The destination may already have received the secret.

#### HTTPS requirements

Agent actions and private feeds require a valid bearer token of 16 to 4096 ASCII characters.
Use a lowercase public hostname and a plain path without a query, port, fragment or embedded credentials.
Only enter an address you trust to receive the token.

#### Prepare a local program

Choose a signed, standalone 64-bit or universal Mac executable.
You must own the file and its local folder, with write access limited to you.
Use a plain ASCII path without links and keep the original signed filename.
Scripts, shells, interpreters and launchers are unsupported.
Use only a program you trust, including the code and settings it loads.

The program must read the secret as UTF-8 from standard input until end of file.
Multplx adds no newline and starts the program in `/` with no extra arguments or environment variables.
Exit with status zero for success within two minutes.
Review the program again after an update.

#### Change agent permissions

**Always ask** is the default.
**Allow once** can remember the recipient for review next time.
**Always allow** lets the same agent repeat the exact operation while Multplx is active and visible.
This permission can stay enabled even if the action fails.
The secret, recipient, role, access level, project, workspace session and accounts must still match.
Saving a new recipient replaces that agent’s previous choice.
Temporary permissions expire with their secret when you quit.

In **Settings → Secrets**, choose **Permissions** beside the saved name.
Select an operation for the current account and session to review its recipient.

- Choose **Always ask** or **Always allow** to change how Multplx handles the next request.
- Choose **Revoke…** and confirm **Revoke** to forget the recipient.
- Choose **Forget all…** in the permission list to clear this secret’s agent permissions across all accounts and sessions.
  The value and widget connection stay in place.

Each secret can hold 16 agent permissions across accounts and sessions, including **Always ask** entries.
At the limit, use **Allow once** or remove an unused permission.

Clearing cached app data can require fresh approval for secrets in the encrypted vault.
Restoring both the vault and its matching cache from an older backup can bring back earlier permissions.
Review **Permissions** after restoring a backup.
If **Repair…** appears, **Reset permissions** clears agent permissions for every permanent secret in the vault.
It keeps saved values, widget connections and temporary secrets.

### Connect a private feed

Ask for a widget that reads a private JSON feed and describe the fields to display.
Keep the address and token out of chat.
Enable the widget and connect an account for the main chat.

1. Save the bearer token alone, without the word `Bearer` or quotes.
2. In **Settings → Secrets**, choose **Connect** beside the token and select the widget request.
3. Enter the [direct HTTPS address](#https-requirements) from the service and choose **Review**.
   Check the widget version, destination and fields before choosing **Allow**.

While the widget is visible, Multplx can send the bearer token to that address.
The widget receives only the selected fields, up to eight top-level integers or true/false values.
Access applies to that version and request in the current session and account.
If data is missing, check **Settings → Secrets** and confirm the service returns the requested fields.
Choose **Disconnect** to stop future reads and keep the token.
Use **Reconnect** when offered to review the unchanged request.
For other changes, disconnect the inactive entry and choose **Connect** again.

### Replace or delete a secret

To rotate a token, get a new one from the service and choose **Replace** in **Settings → Secrets**.
This keeps the name, disconnects the widget and clears agent permissions across sessions.
**Delete** also removes the saved value.
Neither action can recall an earlier request or revoke the token at its source.

## Skills and MCP

Choose **Browse** after connecting or open **Settings → Tool library**.
A skill gives an agent instructions and supporting files.
A Model Context Protocol (MCP) server supplies tools through a program or service.

1. Search by name or use **Filters** to combine type, provider, source and status.
   Under **Scope**, choose a project to include its tools.
   Provider discovery can contact services and start configured servers.
   Saved results appear while Multplx checks the connected providers.
   Open **About tool discovery** beside the title for details.
   For Codex, choose **Load full directory** there to look beyond installed tools or **Refresh full directory** to check a cached listing.
2. Select a row to inspect its contents and source.
   A check without a checkbox means the tool is already available.
   Use the checkboxes to select individual items or choose **Select all on page**.
   Check the count and choose **Review**.
3. Check destinations and roles, including orchestrator, workers and researchers.
   Choose **Agent** where offered to restrict access to one conversation.
   Workspace assignments can cover all matching chats in this workspace only.
   Selecting a project also shows workspace files.
   Only local definitions from the project are automatically limited to it.
4. Review dependencies, permissions, scripts, commands, service addresses and [credential requests](#signing-in-to-a-service).
   Approve only inputs you trust the server to receive.
   Choose **Apply** to confirm or **Cancel** to keep the selection for later.
   If a batch stops midway, check which changes were saved before retrying.
   To change existing assignments, filter by **Added**, select the items and choose **Review**.

Tool library keeps separate working selections for each project while the app is open.
After a refresh or reconnection, check your selections and wait for access verification before applying changes.
Expand **Review changes** to see why Multplx set an item aside.
Choose **Review latest version** where offered or **Deselect**.
Only reviewed items are saved.

### Native integrations and shared tools

Discovery alone grants no new permission.
A provider may already load tools, skills, hooks and plugins independently.
Check the control shown for each entry.

- **Codex** can report connected apps such as Slack or Google Drive, plugins, servers and skills.
  For supported items, choose **Exclude on future turns for the selected agents** to request an exclusion.
- **Claude Code** can report native connectors, MCP tools and skills.
  Assign supported Claude skills and MCP tools before requesting them.
- **Cursor Agent** reports local commands, plugins and hook names.
  File discovery covers skills and MCP definitions.
  This cannot confirm remote authorization or list every tool the current session will expose.

Multplx saves one assignment per native item at the workspace level and one per project.
Choosing another individual chat replaces the previous choice at that level.
A project exception to a workspace exclusion applies only to matching roles and conversations.
Other chats keep the exclusion.
Removing a project override restores the workspace assignment.
Native selection changes apply to future turns.
If a turn is in progress, stop it and check the provider for completed actions before changing access.

Where the provider controls loading, assignments guide agents and unassigning an item cannot revoke native access.
**Unassign** or remove selected assignments to change Multplx access while retaining the original integration.
Use the provider's controls to withdraw native access.
After reconnecting or upgrading, wait for discovery to recheck saved assignments.
Prefer an existing native integration to registering the same server twice.
Only share a file-based definition across providers when its dependencies, access rules and credentials support that use.

### Where Multplx looks

| Source | Personal skills | Personal servers | Project servers |
| --- | --- | --- | --- |
| Codex | `~/.codex/skills` | `~/.codex/config.toml` | `.codex/config.toml` |
| Claude Code | `~/.claude/skills` | `~/.claude.json` | `.mcp.json` and the project's entry in `~/.claude.json` |
| Cursor Agent | `~/.cursor/skills` | `~/.cursor/mcp.json` | `.cursor/mcp.json` |
| Shared | `~/.agents/skills` | - | - |

Multplx checks these standard locations and the corresponding skill folders at the project root first.
If the app or background service receives `CODEX_HOME`, `CLAUDE_CONFIG_DIR` or `CURSOR_CONFIG_DIR` at launch, it can also scan those directories under your home folder.
Use personal directories outside the selected project.
The local scan also checks supported plugin manifests and their skill and MCP definitions.
Provider-only requirements can restrict an item to its original provider.
A scan stops at 256 items or 16 MiB of content and skips configuration files larger than 2 MiB.
The saved library holds up to 128 entries and 16 MiB across all projects in the workspace.

A provider's `skills` folder or a skill folder directly inside it can link to your own skill directory within the same home or selected project.
Keep targets outside private settings and other checkouts.
Keep the profile root, `SKILL.md` and tool policy file free of links.
A supported direct relative link to a regular reference file within the same skill becomes a copy of the checked file.
Avoid chains, cycles and links to external files inside an imported skill.
For a broken or circular link, point it directly at a readable folder you own, then rescan.
Changing the link target requires a new review.

### Using a skill

Type `/`, `@` or `$` in the composer to search cached suggestions.
When you type `@`, look under **Skills and tools** below [chat references](#reference-another-chat).
Open **Skills and tools** or refresh it to check the current provider, which can contact configured services.
Check the agent and source, then choose a result to update your draft.
Use one native command at the start of a direct message.

- For Codex, start with `$name` or the plugin skill name shown in the picker, such as `$plugin:skill`.
  Multplx sends a skill by name and path only when the CLI reports one matching enabled skill.
- For Claude, start with `/name` for a currently assigned skill and send a text-only message.
  Claude treats forwarded requests and slash commands with attachments as text.
  Choose **Ask with files** to ask the agent to use the skill with your files, or **Undo** to restore the original wording.
  The agent decides whether to use the skill.
- Cursor receives `/name` as text and may not recognize it as a command.
- For a reviewed library skill, use **Add to draft** where offered.
  This attaches one version to one message.
  Replace the attachment after editing the skill.

Agents may also discover and use skills automatically.
Check **Chat** for the sent attachment and **Timeline** for recorded activity.
A selected or mentioned skill does not confirm execution.
Providers may omit skill activity.

Small text-only skills can include supporting text directly in the message.
For a skill with scripts or assets, Multplx prepares a temporary copy when the agent uses it.
Relative paths and executable permissions for the owner are preserved.
The agent can read references such as SQL files or run shell, Python, JavaScript and TypeScript helpers under the conversation's [permissions](#session-permissions) and provider approval rules.
Keep required programs installed on the Mac.

If a script already reads a credential file by path, leave that file outside the bundle.
The script still needs permission to read it when it runs.
Keep secrets out of instructions, examples, assets and command output.
Use placeholders in files such as `.env.example`.
Move embedded credentials to an approved external file or provider-managed reference before reviewing the skill again.

- Use a UTF-8 `SKILL.md` up to 64 KiB with a YAML header containing `name` and `description`, followed by instructions.
  Extra descriptive fields can travel with the skill without changing its behavior.
- Each skill can contain up to 2 MiB of text, 16 MiB total, 512 entries and 16 folder levels.
  Supported non-executable assets include common images, fonts, PDFs and Office documents.
- Keep native binaries, automatic hooks and files writable by other users outside the bundle.
  Use the original provider for skills that forbid user invocation or require specific tool rules, execution contexts or dependencies in `agents/openai.yaml`.

### Find and manage integrations

Open **Settings → MCPs & integrations** and search by integration, provider or tool name.
Use **Filters** to narrow the list.
An integration available from a provider or plugin can appear here without another import.
Select a row to preview the origin and configuration with private values masked.
Different sources can use the same server name.
Check **Access & source** where available for the provider, project and chat before changing an entry.

- **Available natively** means the provider offers the integration through its own account.
  Check the chat's access and any required assignment, then ask the agent to use it by name.
  Native access can work even when a separate import is unavailable.
- **Configured** or **Assigned** alone cannot confirm a connection.
  **Only selected tools assigned** means that chat has assignments for individual tools.
- **Connected at refresh** shows the status when checked.
  Look for **Connected this turn** beside the relevant chat.
  **Last used** records a successful call that Multplx could identify.
  Some providers report only part of the tool list or omit call details.
- **Unverified tools** are provisional results while discovery runs.
  Wait for verification before assigning them.
- **Last known** shows earlier results.
  Refresh to check the provider's installed tools.
  For a workspace server enabled in Codex, refresh during a new Codex turn to check for reported tools.

For a provider, plugin or organization integration, change the original configuration through its owner.
Where offered, use **Manage access…** beside the workspace or project you want to change.
If a provider stops listing an item, check **Tool library** for saved assignments and exclusions.
For a shared server, choose **Manage in Tool library…** to review access, startup and [credentials](#signing-in-to-a-service).

### Edit a server

For a server managed by Multplx, ask the orchestrator to propose an edit and review the replacement in **Inbox → Approvals**.
An approved edit leaves the updated local command disabled or turns off Codex startup for the workspace entry.
Review access separately before enabling it again.
Edit commands that use environment variables directly in Settings.

To edit the server yourself, open **Settings → MCPs & integrations**, select the server and choose **Edit…** where offered.
Keep the name and leave secrets out of URLs and command arguments.

- For a local command added to **Tool library**, check the program, arguments, working directory, variable names, destinations and roles.
  Saving stops the previous command and clears its saved credential links.
  Choose **Enable the updated command** and review startup, or leave it disabled until you're ready.
- For a server added to **Workspace settings**, update the URL or absolute executable path and arguments, then review the selected providers.
  Saving turns off startup for new Codex sessions.
  For Claude Code and Cursor, these settings alone don't start the server.

Choose **Review → Save changes** and supply missing credentials in Tool library if needed.
Use **Enable in Codex…** after reviewing the new configuration or **Disable in Codex…** to stop future startup.
Existing sessions can retain access.
Removing a workspace entry leaves the original CLI configuration in place.

### Adding a local server

1. Open **Settings → MCPs & integrations → Add server**.
   Name the server and choose **Local command → Tool library**.
2. Enter the executable name or choose its absolute path.
   Use **Add argument** once per argument.
   Enter literal values without shell quoting.
   For relative script paths, choose an existing working directory.
   Enter any environment variable names separated by commas.
3. Choose **Destinations** and **Roles**.
   Select **Start now and when Multplx opens** if you want the app to start this program automatically.
4. Choose **Review**, confirm the program, arguments, folder and requested variables, then choose **Add server**.

Open **Tool library** to check startup status and [supply missing credentials](#named-variables).
Choose **Edit access…** to change who can use the server and when it starts.
Automatic startup is off by default for new and previously imported servers.
When you turn it on, the Multplx host starts the program now and on the first app connection after each host restart.
The host waits for required credentials, can reuse a running program and stops it on shutdown.
You do not need to install a separate service.
Closing the window can leave the host running.
Project servers start on demand.
For a loopback URL, start the service separately because an address alone supplies no launch command.

### Approving server access

Once you enable a server, an eligible agent can start its program or contact its service to list tools without asking again.
Use **Open chat** to choose an eligible conversation without sending a request.
Under **Full access**, an agent can call an authorized shared tool without an extra Multplx prompt when the source allows it.
The host checks the service identity, tool list, schema and current assignment again before each shared call.
A shared server’s default automatic mode follows the conversation grant.
Explicit approval rules still apply, including rules that require checking whether a tool changes data.

With **Full access**, Multplx checks each plugin call against the integration’s current registration and the conversation’s permissions.
It can approve a covered operation without another prompt or a wider grant.
If Multplx requests a decision, check the reason, destination and operation in **Inbox → Approvals**.
If Codex offers **Allow for session** under **Full access**, it may reuse that decision for the same tool with different arguments during the current provider session.
Choose **Allow once** to limit consent to the displayed request.
A new provider process can ask again.
Your Mac, provider or organization can still require sign-in, consent or an answer to a form.
If a Claude Code tool needs an interactive approval that Multplx can’t display, open Claude Code to review and retry that request.
Choose **Decline** if you don't recognize the destination or the requested action.

| Session permission | Library server access |
| --- | --- |
| **Read only** | No shared server requests because a server’s read-only hint cannot guarantee it prevents changes |
| **Workspace edit** | Web services only, with approval for each call |
| **Full access** | Web services and local programs |

- Local programs communicate over standard input and output (stdio).
  They run as your Mac account outside the agent's sandbox, with a private home directory and a controlled search path.
  Use an installed executable, a script or a package launcher.
  Multplx runs the configured command, including any wrapper, and leaves extra metadata in the source profile.
  Multplx checks the executable, direct entry script and selected working directory for changes.
  Choose files and folders owned by you or the system without shared write access.
  Wrappers and package launchers can download or run other code that changes independently.
  Inline shell commands and overrides of `PATH` or `HOME` are unsupported.
- Web services can change remote data even when local edits are limited.
  Use public HTTPS or loopback HTTP, including nested paths.
  Imported URLs can include up to 32 static query options such as `read_only=true`.
  Review these options in the source profile and omit credentials, repeated names, encoded values, templates and fragments.
  Browser sign-in is unavailable for URLs with query options.
  Multplx uses Streamable HTTP unless a server specifies `sse` in `type` or `transport` for legacy HTTP with server-sent events.
  Redirects are unsupported and legacy servers must accept requests at the same origin.
- Review custom initialization options in the original file.
  Shared servers accept a small JSON object without credentials or substitutions.
  Source startup and tool timeouts operate within a 30-second limit, with up to 10 seconds for automatic startup.
  Use the original provider for unsupported helpers and authorization settings.
- The library respects `enabled_tools` and `disabled_tools` in Codex and `enabledTools` and `disabledTools` in Claude and Cursor.
  A server can work even if some tools have incompatible inputs or results.
  Supported results include text and structured JSON.

### Signing in to a service

A service login is separate from your provider login.
You can skip one service and continue using the others.
Keep credentials out of chat, URLs and command arguments.

Approve only the inputs you want the server to receive when it starts or connects.

- **Profile settings** stay in the source configuration.
  Multplx reads approved values by reference.
  A Codex server can combine literal `env` entries with local names in `env_vars`.
  If a name repeats, its explicit `env` value takes precedence over `env_vars`, even when the value is empty.
  Use a complete variable reference such as `${NAME}` or `${env:NAME}` without nested substitutions or fallback expressions.
  Custom headers and bearer tokens require HTTPS.
  Use one authorization method per server.
- **Environment files** require separate approval for local programs.
  A relative `envFile` or `env_file` starts in your home folder for personal entries or the project root for project entries.
  Review every variable in the file and approve the displayed path.
  For an external file, use **Choose file to allow access…** to select the exact file.
  Each launch shares the file's values with that server, with explicit `env` settings taking precedence.
  Use a regular file you own, up to 128 KiB, with plain `KEY=value` entries and no shell expansion.
  Avoid links, shared write access and more than 64 variables across the file and server settings.
  Rescan and review after each change.

#### Named variables

Multplx checks the app's environment for approved variable names when you save the server.
An app opened in Finder can have different variables from Terminal.
If any are missing, choose **Enter credentials…** in **Tool library**.
Choose **Enter manually** to override an available app variable.

- **Use for this session** keeps typed values in memory until you forget them or the host stops.
  Enter one nonempty line per value, up to 8,192 bytes.
  Use ASCII for HTTP headers and keep spaces out of bearer tokens.
- To reuse a file, select **Choose file…** beside the variable, then **Link and use**.
  The server receives the file's contents.
  Use a private file you own with no links, aliases or access for other users.
  It must contain just the value on one UTF-8 line, up to 8,192 bytes plus an optional final newline.
  Multplx remembers the path and file identity on this Mac.
  Any other values typed for **Link and use** last for this session.
- **Save in Keychain** also remembers typed values on this Mac in distribution builds with Keychain access.
  Development and Homebrew builds support file links, app variables and session entry.

Saved inputs apply only to the approved server version in its workspace and project scope.
When the app reconnects, it checks saved files and Keychain entries and uses the app environment for remaining names.
Reenter any missing session values.
Automatic startup waits for all required values.
Unlock your Mac and choose **Retry saved inputs** if needed.
To replace credentials already in use, choose **Forget credentials** first.
If a changed file prevents reconnection, use **Enter credentials… → Choose again…** and confirm with **Link and use**.

Forgetting credentials, saving access changes, disabling or removing the server clears saved file links and Keychain entries.
Your original files stay in place.
Disable the server to stop sharing profile settings and environment files.
Revoke a token at its service to withdraw access there.

#### Browser sign-in

- For a supported HTTPS service, choose **Sign in** or **Reconnect** after enabling it.
  Check the issuer and requested access before choosing **Continue in browser**.
  Multplx supports public OAuth clients with a local callback and requires the authorization service to share the server's origin.
  If the service allows it, Multplx can register a public desktop client.
  Otherwise supply a public client ID registered for `http://127.0.0.1:<port>/callback`.
  Never enter a client secret.
  Choose **Skip** to leave the service disconnected or **Retry** after resolving a sign-in problem.
- Browser sign-in lasts until the host quits or the token expires, up to 24 hours.
  Multplx uses a one-hour limit if the service provides no expiry.
  **Disconnect** discards local access and requests revocation when the service offers it.
  Check the service's account settings to withdraw any remaining access.

### If a tool is missing or changes

- Check the provider, role, project and [session permissions](#session-permissions) for the agent doing the work.
  Older Codex conversations can lack library tools.
  Try the task with a new agent that has the appropriate access.
- For native items, check the provider account and any policy notice.
  Install, enable or authorize the integration in its original provider as needed, then choose **Retry verification**.
  If the same service also appears under **MCPs & integrations**, review the workspace entry before adding another connection.
- For **Needs changes**, expand the item and check each destination's explanation.
  Correct the original file, restore any missing working directory or enable the item at its source, then choose **Rescan after changes**.
  A missing, disabled or changed source makes the saved copy unavailable.
  Choose **Review changes** to approve the updated definition.
  If the app cannot confirm a save, rescan before repeating it.
- If a local server stops or fails to start, check the executable, working directory and credentials.
  The next authorized request can restart it.
  To try startup again now, choose **Disable** and then **Enable…**, review access and select automatic startup again.
- **Disable** keeps the library entry and stops any managed program.
  Use the trash button and **Remove** to delete the Multplx entry.
  Original CLI files stay in place.
  Disabling, removing or approving the definition again clears previous credential access.
  These actions cannot erase content already sent or reverse a completed call.
- If a program, service or tool changed, review the new details before approving another request.
  If a call was interrupted, check the program or service for the result before trying again.
  Repeating a call can duplicate an action.

## Closing the window and quitting

Closing the workspace window can leave Multplx running.
Reopen the workspace from the menu bar or Dock.
Keep the app running for foreground work.
For active foreground attempts, review the list before choosing **Quit & Stop** or **Cancel Quit**.
Quit & Stop pauses admission and requests a checkpoint.
An unconfirmed stop needs review.

In **Settings → Preferences**, look for **Keep active work running after Quit**.
Choose **Enable** only when offered by an eligible signed installation.
macOS may ask you to approve the service in Login Items.
Wait for **On** before relying on **Quit** to leave work running.
Permission alone does not verify the active service.
Choose **Turn off** to return to foreground operation when safe.
A development signature, closing the window or a successful foreground test does not demonstrate continuity across Quit, logout, sleep or restart.

## Home widgets

**Tasks** starts at the bottom left.
To show a built-in widget, turn it on in **Settings → Widgets**.
Use the layout button beside the switch to arrange it.
Turning one on never starts an agent or sends a message.

On Home, drag the title to move a widget or drag a corner to resize it.
The grid shows available space and a badge shows the size.
Release to keep the new size or press Escape to cancel.
Use the chevron for a one-line summary or the diagonal arrows for a larger view.
Hover over a control for its name.
With the title focused, use the arrow keys to move, **Shift** and arrows to resize, or **Option** and a horizontal arrow to change sides.

- **Performance** shows CPU and memory together for the app and its private runtime.
  The compact summary shows only the app.
  CPU usage can exceed 100% across multiple cores.
- **Usage** shows activity across chats for each connected provider.
  Choose **1D**, **7D** or **30D** at the top right.
  All three periods include the current UTC day.
  Each row shows input tokens (↑), including cached tokens, and output tokens (↓), with a price when available.
  API cost estimates exclude unpriced activity and can differ from actual charges.
  When a provider reports a quota percentage, a bar below the amounts shows how much of the limit you’ve used.
  Hover over a provider row or use VoiceOver for exact values, the data source and any gaps in history or pricing.
  **Device usage** includes supported local CLI history by default and can span multiple accounts on this Mac.
  History can be partial when older CLI records cannot be matched reliably to workspace activity.
  Missing counts do not mean zero.
  Device and account totals can overlap, so avoid adding them together.
  While Multplx is active, the open widget automatically refreshes stale usage for eligible accounts.
  These checks run separately from local history scans.
  If a check fails, expand the provider and refresh its [account limits](#costs-and-limits).
  Each limit follows its own reset schedule.
- **Questions** lets you select questions and send the same answer to each.
  Check every recipient first.
  Use **Inbox → Approvals** for tool requests.
- **Review Groups** can alert you when all selected results are delivered.
  Enable alerts in **Settings → Preferences → Notifications**.
  The original results stay in Inbox.
- **Git** shows [pull requests from this session](#read-pull-requests-on-home).
  To inspect local edits, choose the branch icon (**Show Git**), select a checkout and open **Changes**.
- **Notes** saves one page locally. **Copy Tray** saves only the text or images you paste into it. Neither sends content to agents.
- **Calendar** needs Full Access from macOS to read events. Choose the calendars to show. Multplx doesn't edit them.

### Create a custom widget

Ask from Home, an individual thread or a chat with a coordinator or worker.
Side Chat cannot create or edit widgets.

Describe what you want the widget to do, where it should appear and what it should save.
Include any controls or data sources you want to use.
Keep the workspace visible while Multplx checks the widget offscreen.
New widgets and updates install automatically after validation.
If the Home board is full, click the page count to view more widgets.
In a small window, open **Widgets** and select your widget.

To revise a widget, give its name and describe the changes in the same conversation or another one in this workspace.
Ask the agent to preserve the widget ID and any saved data you want to keep.

Agents across all sessions and projects in this workspace can read and edit the code of every custom widget.
Widget editing tools do not expose saved documents.
Updated code can read its own widget’s saved data.
Keep secrets out of prompts, widget code and URLs.

#### Saved changes

Each widget automatically gets its own local storage for one document of up to 96 KiB.
Multplx keeps code and saved changes across restarts and app updates.
When you save in one view, other views of that widget can refresh automatically.
**Updated elsewhere** means another view saved a newer copy.
**Save conflict** means the widget tried to save over a newer copy and that edit was rejected.
To keep local edits, resolve them in the widget before closing it.
To replace them with the saved copy, click the notice and confirm **Discard and Reload**.
Visible widgets reload when the workspace reconnects, even after the agent finishes.
Hidden views stop refreshing and can lose unsaved edits.

#### Manage custom widgets

Open **Settings → Widgets** to manage up to 128 custom widgets in this workspace.
The switch turns a widget on or off everywhere and keeps its data.
Use the layout button beside the switch to see the available options.

- **Show in** lets you choose **Home**, **Thread sidebar**, **Chat** or **Composer**.
  Checkmarks show the selected locations.
  On Home, choose **Enlarge** in the widget’s title bar.
- **Open in** offers **Inspector** (an overlay on the right), **Full workspace** and **New window**.
- **Manage** lets you adjust the layout or restore the previous version while keeping your current data.
  When available, **Settings preview** opens a live enlarged view where the widget can save changes.
  Confirming **Remove widget** permanently deletes all versions and saved data.

For conversation widgets, choose the widget by name in the appropriate menu.

- **Thread sidebar** replaces Tasks and Git on the right.
  Choose **Show Tasks and Git** if the panel is hidden, then open **Sidebar widgets**.
  The thread list on the left has no widget slot.
- Open **Chat widgets** above the messages.
- Open **Composer widgets** beside the message editor.

#### Widget data and actions

Widgets cannot browse arbitrary websites, read files or run shell commands.
You decide whether to let a widget open a window, show a notification or create a draft.
A message suggested by the widget needs an empty orchestrator composer.
You choose when to send it.

- Workspace summaries show activity counts.
- Git shows staged change counts for one registered project.
  If needed, use **Manage → Choose project** or **Add a project**.
  Editing the widget from another project keeps the original checkout.
- To use your own public JSON feed, give the agent its HTTPS address and describe which fields the widget should display.
  A widget can fetch up to three fixed HTTPS addresses automatically without sign-in.
  Each site sees your IP address.
  Refreshes are at least five minutes apart.
- For a feed that needs a bearer token, [connect a private feed](#connect-a-private-feed) in **Settings → Secrets**.
  Only describe the fields you need in chat.

#### Get help with missing data

If a source is unavailable or no longer supported, the widget stays installed with its saved data.
**Showing older data** means you’re seeing a previous result.
In **Settings → Widgets**, choose **Get help** where offered to prepare a message to the orchestrator.
The draft contains only the widget ID and a short description of the problem.
Edit the draft and send it when ready, or use **Switch saved drafts** to return to your earlier draft.
Ask the agent to replace an unsupported source, or remove the widget in Settings.

#### Updates and recovery

During offscreen validation and startup, a widget can read its saved data but cannot change it or fetch live data.
If validation fails, the current version stays active.
If a new version fails to start, Multplx restores the last working version when available.
A failed first install stays inactive.
Ask the agent to fix a failed widget by name.
If the list fails to load, check your workspace connection and choose **Refresh widgets**.

When you upgrade, Multplx automatically checks versions that were waiting for review.
Rejected versions stay rejected and disabled widgets stay off.
Updates to disabled widgets wait until you turn them on.
Previously revoked access stays off.
Use **Restore access** where offered and choose a project separately for Git.

### Read pull requests on Home

Turn on **Git** in **Settings → Widgets**.
Connect [GitHub](#github) and enable the repositories you want to check.
The widget gathers pull requests created or linked in this session, including work by child agents.
Each pull request appears once, even if several agents mention it.
You can read these requests without selecting a checkout.

Choose **Open**, **Merged** or **Closed** to filter the list.
If a status is unavailable, the link stays under **Open** without increasing its count.
Select a pull request to open the full viewer. Multplx keeps up to six recent previews in memory for the current session.
Start with **Summary**, read the discussion in **Timeline** or inspect a diff in **Files**.
Use **Approve** with an optional comment, **Update branch** when behind, or **Merge** when ready.
Check the login, destination and revision before confirming. GitHub App connections stay read-only.
Open the pull request on GitHub for missing or shortened patches.
Choose **Close viewer** or press Escape to return to the same filter and widget size.

While the widget is active, Multplx refreshes open and recently changed pull requests about every 15 seconds for small lists.
Older merged and closed requests refresh about every 90 seconds.
Large lists and GitHub rate limits can slow updates.

### Use Stay Awake

Set a duration, then choose **Start** to prevent idle sleep. Select the closed laptop to request closed-lid mode for that duration or the remaining time.
This needs administrator approval and affects the whole Mac. It can block manual Sleep and use extra battery.
Lid behavior varies by Mac. Keep it ventilated and out of bags.

Choose the open laptop to restore normal lid behavior and keep the timer running. Choose **Stop**, hide the widget or turn it off to end the timer.
An interruption can leave sleep disabled across restarts.
If a red **!** appears, click it or open **Settings → Widgets**, even if the widget is hidden.
Check whether another app needs to prevent sleep before choosing **Open lid** to restore sleep for the whole Mac.

## Updates and recovery

A tool check can continue after a timeout while the workspace stays connected.
Refresh the affected view or retry just that provider.

Multplx tries to reconnect automatically after a temporary interruption.
Wait for the current workspace to return, then check the conversation, assignment and draft.
If an open conversation still reports a changed owner or assignment, close that view and reopen the agent from **Search agents**.
For the orchestrator, return to Home and press **⌘1**.
Check [message status](#queue-steer-and-stop) before sending anything again.

If a warning persists, open **Connection details** where offered.
Check the failed operation, elapsed time, connection state and next step.
Use **Copy diagnostics** to save the details without message text, file paths or command arguments.
Review the report before sharing.
Resolve any access, storage or version warning before choosing **Retry**.
Check the conversation, Inbox or affected setting before repeating an unconfirmed action.

If a tool result is too large to display, check the tool’s status before asking the agent for a smaller preview.
A missing preview doesn’t tell you whether the action succeeded.

For a paused queue, check the local messages and the cause in the affected conversation.
Correct the login, network, permissions or spending issue and verify the original account.
Choose **Resume queue** after reviewing pending work.
Avoid sending the same message again.

If a provider stops before confirming a result, inspect any changes before repeating the request.
Multplx can reopen the conversation automatically once it verifies the run ended and no pending work needs review.
If Home shows **Last result unknown · Review conversation**, select it to inspect the previous turn.
If the conversation stays paused, choose **Check delivery** when offered.
Choose **Recover Conversation… → Verify and recover** to check the previous run and leave queued messages paused for review.
Both paths preserve local history and drafts without repeating requests or approving actions.
If the provider cannot reopen the original session, choose **New provider session…** where offered.
Confirm **Use new provider session** to start fresh with the same provider and account.
The graph and local history stay in place without replaying messages.
Review the queue before resuming.
To start a separate graph, use [New session](#start-or-revisit-a-session) on Home.

### Before updating

1. Review active attempts, held edits and outstanding decisions before an update.
   Preserve unpublished work and allow active operations to settle.
2. If a component needs attention, open **Settings → Updates & recovery** and choose **Run checks**.
   Review the affected component and version.
   Use **Later**, **Recover** or **Roll back** only when available for that component.
   A changed CLI can require [session verification](#updating-provider-clis).
3. If another installer changed the app or its private runtime, reopen the workspace and review the connection, account, assignment and pending actions before resuming.
   A missing connection does not prove that a request failed.
   Keep uncertain messages and evidence in place without sending duplicates.
4. If recovery remains unavailable, keep the original files and export diagnostics from **Settings → Updates & recovery → Support** for review.
   Check the report before sharing it.
   Never delete workspace state or launch a second writer to clear a warning.

### Updating the app

Multplx shows an update notice on Home once for each newer build it finds.
Choose **Not now** to keep working.
To reopen the notice, click the update icon beside **New session**.

Update checks are available when Multplx can compare your build with the public Homebrew formula on GitHub.
**Automatic checks** are on by default.
Multplx checks at launch, every six hours while active and when you return if a check is due.
If a check fails, the next attempt is due in 30 minutes.
These checks send no workspace data and install no software.
In **Settings → Updates & recovery**, turn off **Automatic checks** or choose **Check for updates** to check manually.
This preference controls app version checks only.

Before installing, finish active work, resolve queued messages and pending decisions, save edits and close other copies of the app.
If background work is enabled, choose **Turn off** beside **Keep active work running after Quit** in **Settings → Preferences**.

#### Homebrew

Open **Multplx (Homebrew)** from Applications or use `multplx --app`.
Choose **Update** in the notice to upgrade the Multplx formula and reopen the app automatically.
Homebrew updates the app and the Multplx commands together.
Your workspace stays in Application Support.

If the update fails, follow the message before choosing **Retry** or **Reopen** where offered.
If Homebrew is still installing, wait for it to finish before reopening the app.
You can also [upgrade in Terminal](getting-started.md#update-or-remove-a-homebrew-installation).

#### Standalone and development builds

An update notice does not switch you to Homebrew or download a standalone release.
For a development build, rebuild the app from source.

For a standalone release, use **Choose Update…** in **Settings → Updates & recovery** or open the same chooser from the notice when offered.
Select a downloaded copy of Multplx from a verified distribution.
The updater requires a writable standalone release in Applications, the same notarized Developer ID team and product, compatible workspace and host versions, and a newer build.

The standalone updater switches the app and its private runtime together.
If interrupted, reopen the app, review the pending update and select how to continue.
Leave the prior copy and transaction records in place.
A failed launch may allow the app to restore the previous pair before the handoff completes.
After the handoff, recover the current installation instead of opening an older copy against newer data.

### Updating provider CLIs

Let active work finish, then expand Codex, Claude Code or Cursor Agent in **Settings → Models & accounts**.
Review the version and installer, then choose **Update CLI** where offered.
This checks for and installs an available update for that provider alone.
Multplx supports verified Homebrew casks under `/opt/homebrew` and eligible native installations of all three CLIs.
For native Codex updates through Multplx, you need an unmanaged, unpinned installation of version 0.180.0 or later.
If Multplx cannot verify a supported installer, use the original installer and choose **Check again**.

If you update a connected CLI outside Multplx, the app checks for changes when it opens or returns to the foreground.
Once the provider is idle, Multplx can automatically verify a compatible upgrade to the same installation.
It checks saved sessions with the original profile and account and refreshes the model list.
Cursor verification may download the matching public release and can wait for an unrestricted connection.
These checks can run provider hooks or contact tools without sending a prompt.
They never install a CLI, switch accounts, grant permissions or approve spending.
Active turns, unfinished workers, pending decisions and uncertain deliveries can delay recovery.

If the installation is ambiguous, sign-in has changed or new hooks need approval, review the provider in **Models & accounts**.
For a deferred or unconfirmed change, choose **Settings → Updates & recovery → Run checks** and review **Recover** if offered.
Paused messages stay paused.
Review the conversation, model and permissions before choosing **Resume queue**.
Recovery cannot recreate missing provider history or authorize another account.

### Earlier workspaces

The regular app keeps its private workspace in the user's Application Support folder under Multplx/Workspace.
Development builds use Multplx Development/Workspace.
In **Earlier workspaces**, inspection leaves the source unchanged.
Review the report before choosing **Archive history…**.
Use **Check archive** to check the copy and **Undo archive…** only when offered.
An archive preserves historical records without reactivating prior sessions, decisions or queued messages.
Register any current checkouts separately.

See the [Mac verification record](verification/runtime-backends.md#native-mac-app) and [Cursor Agent limitations](verification/cursor-agent-acp.md) for details.
