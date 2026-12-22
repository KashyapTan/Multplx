# Multplx for Mac

The home screen shows the orchestrator and its agents on a graph.
Send a request from Home, open an agent to talk directly or check **Inbox** for decisions and results.
The app includes a private Rust host, Git, instructions, skills and workflow templates.
Agents use the official provider CLIs installed on your Mac.
The [command-line workspace](getting-started.md#prerequisites) keeps its own tasks and sessions.

## Availability and installation

Use macOS 14 or later on Apple silicon.
With [Homebrew](getting-started.md#install-with-homebrew), install the formula and open the app.

```sh
brew install kashyaptan/multplx/multplx
multplx --app
```

This trusts the named formula and installs both the app and the Multplx commands.
The Homebrew app uses an ad hoc signature without Apple notarization.
If your organization requires a local build, see the [source build and Finder shortcut](getting-started.md#install-with-homebrew).
For a separate development workspace, follow [Native Mac builds](../CONTRIBUTING.md#native-mac-builds) and open `macos/dist/Multplx.app`.
If macOS rejects the signature or Multplx reports a changed component, preserve the workspace and get an intact build your administrator permits.
Keep macOS security checks enabled.

## First conversation

1. Open setup or **Workspace settings → Models & accounts** and choose a provider.
   **Set up later** lets you explore first.
2. [Verify the CLI and connect](#packages-and-sign-in).
   Confirm the account, organization and [billing terms](#costs-and-limits) before proceeding.
3. If prompted, choose a model under **Current chat**.
   Review [session permissions](#session-permissions) before sending a request.
   **Full access** is the default.
4. Choose **Skip** when offered or **Browse** to [review tools](#skills-and-mcp).
   For repository work, add a local checkout with a commit under **Workspace settings → Projects**.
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
  Review **Other installations** or use **More options** to choose the original executable instead of a launcher script.
- If the CLI is missing, choose **Install** when offered to install a Homebrew cask available in Terminal.
  Otherwise follow the provider's installation instructions or update the CLI through its original installer, then choose **Check again**.
  Review Cursor's installer before running it because it may replace `agent` and `cursor-agent` links used by another vendor's CLI.
  If several tools share those names, select the verified Cursor Agent executable using **Other installations**.
  The Mac app supports only the three providers listed above.
- If already signed in, review the detected account and **Which profile settings apply?** before choosing **Connect**.
  On first launch, use **Also connect** to select additional verified accounts.
  Extras start unchecked.
  Confirm the selected accounts together and review each result.
  Finish any incomplete connections in **Models & accounts**.
  Migration, sign-in and Cursor spending approval remain separate.
- If signed out, choose **Sign in** for the official CLI login and follow any browser or SSO prompts.
  Cancelling a check does not close an open browser or undo a completed login.
  Keep credentials out of chat.

### Sharing a CLI profile

Connecting allows agents to use that CLI's account, settings and integrations under the provider's policies.
The CLI can refresh credentials, record new chats in its history and run trusted or mandatory hooks, plugins and servers.
Even checks that send no prompt can run provider code or contact services.
Only connect installations and profiles you trust.
To see old CLI chats here, [import read-only copies](#imported-chats) separately.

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

Expand **Provider diagnostics** in **Models & accounts**.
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
  If you cannot restore the session, review [New session](#updates-and-recovery) where offered.
- For an installation change, choose **Recheck installation** if offered.
  Review the component and version before confirming **Recover installation** or **Recover Multplx**.
  Recovery checks saved work with the original account and leaves messages paused for [review](#updates-and-recovery).
- For a Cursor runtime marker error, let active work finish, close Cursor Agent and recheck the installation.
  If package verification still fails, repair the installation through its original installer.
- For a usage limit, check the provider's terms and choose **Refresh usage** after the limit changes.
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
Open **Workspace settings → User Preferences → Edit instructions** to review the file.
**Saving changes the same file used by Codex outside Multplx.**
Wait for active Codex work to finish before saving.
Saving empty text clears the contents and leaves the file in place.
If the file or account changed, copy edits you want to keep, cancel and reopen the file.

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

**Usage** shows available readings and their age.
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

The compact composer on Home always addresses the orchestrator.
Select the orchestrator or press **⌘1** to open the full conversation.
Select a worker on the graph to read its assignment and send a direct message.

Home counts workers and coordinators with current work, even when they are waiting for a decision or parent acceptance.
Once you or the parent accept a result and nothing is pending, the agent leaves the default graph.
By default, a coordinator stays visible while a child still has work.
Results stay in **Inbox**.

Use **Find Agent** (**⌘F**) to search by name, task or role, or **Recenter** to reset the view.
Open **Previous agents** to browse earlier work or turn on **Show history on graph** to see it alongside current work.
An accepted follow-up brings a completed agent back to the active graph unless you hid it.

Choose **Hide from graph** in an agent's toolbar or task details to hide only that agent, even in history.
Work continues, the assignment stays in **Tasks** and decisions still reach **Inbox**.
Use **Find Agent → Hidden from graph** to open it and choose **Restore to graph**.
Restoring follows the usual history filter and leaves the assignment unchanged.

Open **Navigate → Conversation history** to search saved chats without starting a turn.
Choose **Open conversation** to return to a chat.
To continue, the provider must recognize the saved session in its original workspace and account.
Multplx also checks that the selected model and permissions still fit the assignment.

## Queue, Steer and Stop

Check the recipient and assignment before sending.
Multplx saves drafts, attachments and queued messages locally for their original conversation.
Switching agents or reopening the app preserves saved drafts.
Press Return or choose **Send** to see the message while Multplx submits it.

- **Pending** or **Sending…** means Multplx is still submitting the message.
- **Queued** means it is waiting for a turn.
  **Accepted** confirms the workspace received the message, even if the provider hasn't started yet.
- For **Delivery unconfirmed**, choose **Check delivery** on that message once connected.
  Sending the same text again creates another request.
- For a **Failed** submission, choose **Retry** to queue it, **Edit** to correct it or replace missing attachments, or **Remove** to discard it.
  Retrying a failed Steer queues a follow-up so it can't interrupt a different turn.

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
If the assignment changes, open **Review previous drafts** where offered.
Use **Check delivery** before copying unsent text to a new draft.

Stopping or steering a parent leaves its workers running.
To stop several turns, choose **Stop Team…** and review the list before confirming.
A saved message can still be waiting for capacity, provider access or a decision.

### Simultaneous turns

Codex's `agents.max_threads` applies only to its native subagents.
Multplx launches separate sessions for its workers and sets its own limit on concurrent turns.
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
Choose a category or search loaded items, then open a row to review it above the list.
Press Escape to close the review without responding.
After you submit an answer or decision, you can continue with the list in place.
If submission fails, the review stays open with the reason.

Check the sender and current assignment before using **Answer**, **Allow** or **Decline**.
A chat reply cannot approve a tool request.
A recorded approval shows what you allowed.
Check the agent's activity for the outcome.
For a live Codex input request, review the source and enter only the requested nonsecret value.
The provider receives the answer and can retain it.
Decline requests for secrets and use the service's own login instead.
Saving an answer, sending it and receiving acknowledgement happen separately.
If delivery is uncertain, choose **Check delivery** before responding again.

### Choose models for new tasks

To choose in chat, name the task, provider and full model name or ID.
Include the reasoning effort if you want a particular level.
When your request matches one available model and supported effort on a connected provider, Multplx skips model confirmation.
For several workers, say which choice applies to each task.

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

In the agent's details, review the effect before confirming an action.

- **Mark complete** records your acceptance of a verified result.
  **Inbox → Results** distinguishes **Accepted by you** from **Accepted by parent**.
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
If a coordinator has closed, review the worker's result in **Tasks** and use **Mark complete** or **Cancel assignment** where offered.
Accepting the result keeps it in history without reopening the closed coordinator.
Ask the orchestrator for a new assignment to continue the work.
To clear space while work continues, [hide the agent](#home-and-direct-conversations).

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
- **Tool library** lets you share reviewed [skills and MCP servers](#skills-and-mcp) across providers.
- In **Skills**, choose **Add skill** to import a trusted skill manually.
  Select `SKILL.md` for instructions alone or its folder to include [scripts and supporting files](#using-a-skill).
  For library skills, return to **Tool library** to edit access.
  Open the imported skill to **Edit** its instructions, then choose **Save**.
  **Use in main chat** attaches the current version to your draft without sending it.
  If you edit a skill already in your draft, remove the old attachment and choose the skill again.
  Turn off the switch to disable a skill in Multplx while keeping its files.
  Providers can still discover skills independently.
  **Remove** archives the imported copy and leaves the original in place.
  Multplx keeps previous versions and removed copies in the private workspace outside the active catalog.
  Only imports that Multplx can verify support editing and removal.
- **MCP** lets you [find and manage integrations](#find-and-manage-integrations) or [add a local server](#adding-a-local-server).
- **Usage** shows available observations.
  Confirm billing with the provider.
- **Updates & recovery** shows component status and any available recovery actions.

Personal browser, GitHub and shell tools are optional.
They do not control agent sessions or establish ownership.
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

Manage access and inspect past changes in **Workspace settings → User Preferences → Agent changes**.
**Worker access** is off by default and lets workers read and change supported preferences when enabled.
[Command line access](commands.md#configure-the-running-mac-app) is a separate choice.

**Change history** keeps the latest 64 entries, including declined changes.
A submitted request can still fail, so check the outcome before relying on it.
Use **Undo** where offered for preference values that have not changed since.
This cannot undo external actions.

#### Let workers propose new servers

Turn on **Worker access** to reveal **Worker MCP proposals**.
The second switch defaults to off, including when upgrading with **Worker access** already on.
Turn it on only if you want workers to propose new servers.
It does not grant permission to browse the server inventory, edit existing entries, manage credentials or enable automatic startup.

Review each request in **Inbox → Approvals**.
For a local Tool library command, check the program, arguments and recipients before approving.
Approval lets those recipients use it on demand, and listing tools can start the program.
Turning off either switch cancels pending worker server requests and leaves **Worker MCP proposals** off.
To withdraw access already granted, [manage the server](#find-and-manage-integrations) separately.

### GitHub

Open **Workspace settings → GitHub → Sign in with GitHub**.
Review the host and account before choosing **Connect**.
The reader can show pull requests and checks.
It cannot publish or merge.
Access is independent of provider sign-in and local project registration.

- Without a bundled GitHub App registration, Multplx uses the active GitHub CLI account on the selected host.
  Choose repositories to read for this connection.
  If prompted, install GitHub CLI or choose **Continue in browser** after reviewing the permissions.
  This changes the active CLI login.
  GitHub CLI requests repository, organization and gist permissions including write access, and may save credentials in plain text if secure storage fails.
  Multplx uses read requests and leaves the CLI signed in when you disconnect.
- A distribution with a registered GitHub App can use browser device authorization and private Keychain storage.
  Enter the device code only on the indicated GitHub host.
  The App needs device authorization and read access to metadata, checks, commit statuses and pull requests on selected repositories.
- For Enterprise Cloud or Server, use **Advanced**, check the HTTPS host and start your organization's SSO session.
  If required, enter the public client ID of an approved GitHub App.
  Never enter a token or client secret.

Choose **Refresh access** after changes to permissions or SSO.
Large repository lists can be incomplete.
Disconnect locally or use **Review or revoke on GitHub** to withdraw the grant.
Revoking GitHub CLI access affects other CLI sessions.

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
The same session permissions apply to MCP tools, including calls made while following skill instructions.
Delegating again cannot raise access above a saved parent limit.
Review any individual tool requests in **Inbox → Approvals** and answer questions separately under **Questions**.
Claude Code can require a decision for a server-wide assignment or an extra policy check.
Cursor can require confirmation for individual actions even in **Full access**.
With **Read only**, Claude Code and Cursor may ask for one-time access to an external service.
That decision can affect remote data outside local file limits.
Cursor may show only a generic action name without the arguments.
Decline if you cannot verify what the action will do.
Multplx rejects requests marked as destructive or potentially writing data in this mode.
See [Approving server access](#approving-server-access) for review options and permission limits.

If Cursor needs workspace trust, choose **Review Cursor workspace trust** or open **Models & accounts → Cursor → Workspace trust**.
Select the conversation, choose **Review folder…** and check the exact assigned worktree or Multplx working directory.
Choose **Trust this folder** only if you trust its contents.
At the next launch Cursor can save trust for that folder, its descendants and possibly folders with similar paths.
Trust can apply to other accounts and persist after disconnect.
Ask Cursor support or your administrator about removing it.
This decision does not approve a tool, send a message or grant plan access.
Alternatively, copy the exact path, navigate there in Terminal and run `cursor-agent` interactively to review Cursor's own trust prompt.
Avoid granting trust to a parent directory.
Return to Multplx and review the queue before resuming.

## Skills and MCP

Choose **Browse** after connecting or open **Workspace settings → Tool library**.
A skill gives an agent instructions and supporting files.
A Model Context Protocol (MCP) server supplies tools through a program or service.

1. Search or filter by provider, source, type, access, authentication or compatibility.
   Use **Include project** to see project items.
   Refresh to check connected providers and local files.
   Codex checks installed tools first so you can send messages without waiting for its full app directory.
   Choose **Load full directory** to include the other Codex listings.
   A cached listing is for reference until you choose **Refresh full directory** to check current access.
   Provider discovery can contact services and start configured servers.
   Results appear as providers respond.
   Use **Provider discovery and retry** to refresh one provider if a check stalls or fails.
2. Expand a result to check its source, status and permissions.
   For a native item, choose **Assign…** or **Review…** where offered.
   For a local definition, choose **Add…**.
   To review a batch, select items or **Select all compatible**, then choose **Review**.
3. Check destinations and roles, including orchestrator, workers and researchers.
   Choose **Agent** where offered to restrict access to one conversation.
   Workspace assignments can cover all matching chats in this workspace only.
   Selecting a project also shows workspace files.
   Only local definitions from the project are automatically limited to it.
4. Review dependencies, permissions, scripts, commands, service addresses and [credential requests](#signing-in-to-a-service).
   Approve only inputs you trust the server to receive.
   Choose **Add** or **Apply**.
   Return to **Edit access…** to change an assignment.
   If a batch stops midway, refresh to see which changes were saved before retrying.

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
After reconnecting or upgrading, refresh discovery to recheck saved assignments.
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
**History** shows recorded activity in the chat, including attachments, reported tool calls and errors.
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

Open **Workspace settings → MCP** and search by integration, provider or tool name.
This includes servers added through chat and integrations reported by connected providers.
**Config file** shows a definition found on disk.
**CLI** shows what a provider reported.
Both may appear under the same name, and unrelated servers can also share a name.
Expand **Access & source** to check the provider, project and chat before changing an entry.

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

To edit the server yourself, open **Workspace settings → MCP**, expand the server and choose **Edit…** where offered.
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

1. Open **Workspace settings → MCP → Add server**.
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
A source rule can still require approval, including when Multplx cannot verify whether a tool changes data.
Check **Inbox → Approvals** for the reason, destination and requested operation.
If Codex offers **Allow for session** under **Full access**, it may reuse that decision for the same tool with different arguments during the current provider session.
Choose **Allow once** to limit consent to the displayed request.
A new provider process can ask again.
Sign-in, provider and organization decisions and forms that require an answer remain separate.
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
  If the same service also appears under **MCP**, review the workspace entry before adding another connection.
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

## Imported chats

Open **Workspace settings → Tool library → Imported chats…** to save read-only copies separately from [conversation history](#home-and-direct-conversations).
If the button is hidden, finish or clear your tool selection first.
Choose a provider, click **Choose files…**, select up to 16 local `.jsonl` transcripts and click **Review**.
Check the source, project and visible messages, select the chats you want and choose **Import selected**.
Keep files with private information out of the import even if some values appear masked.

Multplx reads supported user and assistant messages from Codex, Claude Code and Cursor Agent.
For Cursor, choose a compatible chat file or a saved `stream-json` transcript.
The importer cannot read Cursor's databases.
Choose files up to 16 MiB with at most 4 MiB per line.
Each copy can hold up to 4,096 messages and 512 KiB of data.
The workspace holds up to 128 imported chats.
A copy does not sync, resume a provider session, execute tool records or become an agent's instructions.
In **Imported chats…**, enter a project name or message text and press **Return** to search.
Choose **Remove… → Remove copy** to delete it from Multplx and leave the source intact.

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
- **Git & Pull Requests** uses your selected checkout.
  Connect [GitHub](#github) separately for pull requests.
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

A tool check can continue after a timeout while the workspace stays connected.
Refresh the affected view or retry just that provider.

Multplx tries to reconnect automatically after a temporary interruption.
Wait for the current workspace to return, then check the conversation, assignment and draft.
If an open conversation still reports a changed owner or assignment, close that view and reopen the agent from **Find Agent**.
For the orchestrator, return to Home and press **⌘1**.
Check [message status](#queue-steer-and-stop) before sending anything again.

If a warning persists, open **Connection details** where offered.
Check the failed operation, elapsed time, connection state and next step.
Use **Copy diagnostics** to save the details without message text, file paths or command arguments.
Review the report before sharing.
Resolve any access, storage or version warning before choosing **Retry**.
Check the conversation, Inbox or affected setting before repeating an unconfirmed action.

For a paused queue, check the local messages and the cause in the affected conversation.
Correct the login, network, permissions or spending issue and verify the original account.
Choose **Resume queue** after reviewing pending work.
Avoid sending the same message again.

If a turn or stop is unconfirmed, choose **Check delivery** when offered.
Inspect changes already made before retrying any action.
**Recover conversation… → Verify and recover** checks that the prior run ended before closing its session.
Recovery leaves drafts saved and the queue paused without replaying requests.
If the provider cannot load the original session, **New session…** where available replaces it with a fresh session for the same provider and account.
History stays on this Mac without being replayed.
Review the queue before resuming.

### Before updating

1. Review active attempts, held edits and outstanding decisions before an update.
   Preserve unpublished work and allow active operations to settle.
2. Open **Workspace settings → Updates & recovery** and choose **Check again**.
   Review the affected component and version.
   Use **Later**, **Recover** or **Roll back** only when available for that component.
   A changed CLI can require [session verification](#updating-provider-clis).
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

For Homebrew installations, finish active work and quit the app before running `brew update` and `brew upgrade multplx`.
Reopen with `multplx --app` so you use the current installation.
The workspace stays in Application Support outside the Homebrew installation.
If an update cannot be verified, preserve that workspace and check the selected installation.

### Updating provider CLIs

Update the CLI through its usual installer after active work settles.
Check the detected path and version in **Models & accounts** and verify the new executable if requested.
Use **Updates & recovery → Check again** to review changes.
Choose **Recover** where offered to check compatible saved work with the original account.
This can run provider hooks or connect to tools without sending a prompt.
Review the conversation, model, permissions and paused messages before resuming.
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
