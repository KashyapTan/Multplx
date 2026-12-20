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
   Choose **Skip** when offered to start without importing anything, or [bring your tools](#skills-and-mcp) now.
5. For repository work, open **Workspace settings → Projects** and add a local checkout with a committed revision.
   Project-free research needs no checkout.
6. Send a request from Home, such as “Investigate why the export test fails in Atlas and report the cause before making changes.”

## Packages and sign-in

When Multplx finds a CLI profile, choose **Use Codex profile** or **Use Claude profile** to check and reuse its login.
Finding a profile does not confirm that you’re signed in.
**The provider can refresh your CLI login and write new chats to its history.**
Signing in does not import existing chats.
You can [import read-only copies](#imported-chats) separately.
Choose **Use a separate account** to keep the login and chat history separate.
Without a profile, choose **Sign in to Codex** or **Sign in to Claude**.
For Codex, review how [hooks](#codex-hooks) and [personal instructions](#codex-personal-instructions) apply before connecting.

Choose **Continue with Cursor** to use Cursor Agent.
Cursor reuses this workspace's private sign-in or opens your browser if needed.
This connection requires the Cursor Agent CLI.
Other tools that use the `agent` command cannot share their login with Cursor Agent.

If Multplx can't find a compatible installation, review the offered download and its size.
With a detected profile, choose **Download and use profile** or **Download and sign in privately**.
Otherwise choose **Download and Connect**.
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
To select a package yourself, open **More options** and choose **Choose Existing…** or the chooser for your sign-in method.
Select `bin/codex` from an extracted Codex package, the native Claude executable or `cursor-agent` from its dated release folder.
For Codex 0.174.0, 0.177.4 and 0.179.0 you can also select the official Apple silicon package archive directly.
For a standalone Claude executable, Multplx can confirm the version after you select it and the app verifies its signature.
If a copy fails verification, check the reason and review another detected version or use the offered download.

### Sharing a CLI profile

Use your standard `~/.codex` or `~/.claude` directory with compatible settings and permissions.
Signing in leaves your configuration in place.
If you already use a private account, [disconnect or sign out](#disconnect-or-sign-out) before selecting a shared profile for new work.
Choose [skills and MCP servers](#skills-and-mcp) separately in **Tool library**.

For Codex, expand **Which profile settings apply?** before connecting.
Check your active ChatGPT workspace, policies and plan limits.

- Codex supports `file`, `auto` and `keyring` credential storage when verification succeeds.
- Multplx disables optional CLI extensions, configured CLI servers and native subagents for its Codex process and suppresses automatic CLI skill instructions.
  Your `[agents]` settings stay in place for CLI use.
  See [Simultaneous turns](#simultaneous-turns) to adjust how many Multplx agents can work at once.
- Multplx preserves supported `shell_environment_policy` filters and skips custom `set` values in command environments.
  Sharing is unavailable if `experimental_use_profile` loads shell startup files or if custom `set` values conflict with host settings or the `filters` map.
  If the app cannot verify a profile or keep its servers inactive, choose a separate account for new work.
- A managed skill or an incomplete list of Codex skills can still block a turn.
  Keep managed settings in place and ask your administrator about compatibility.

Claude must confirm your account and organization, and local policy must allow the connection.
Claude Team and Enterprise plans remain unavailable because the host cannot confirm their included usage and required policy before launch.
If a private Claude sign-in fails because of the plan and Multplx offers **Use a different Claude account**, choose it to sign in with an eligible account for this workspace.
Your CLI profile stays separate.

Custom profile paths, external Cursor logins, API-key setup and Pi are unavailable in this app.
Multplx never switches profiles automatically.
Stopping setup leaves any open sign-in window and completed browser sign-in in place.

### If sign-in fails

- For an expired shared login, run `codex login` or `claude auth login` in Terminal with your original CLI profile, account and workspace or organization.
  Choose **Check Codex CLI profile** or **Check Claude CLI profile** in setup, or **Verify** for an existing connection when offered.
  **Sign in privately** keeps new work separate.
- For a private login, choose **Verify** when offered.
  If you need a fresh login, [disconnect or sign out](#disconnect-or-sign-out) and reconnect with the same account to continue saved chats.
  For Cursor, confirm the original team and review [plan charges](#costs-and-limits) before choosing **Use my Cursor plan** again.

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
- **MCP** lets you [add a local server](#adding-a-local-server) to **Tool library** or manage separate private profile settings.
  **Enable in new Codex sessions** lets private Codex sessions start an approved server.
  Refresh during a turn to see available private tools.
  The list clears on refresh after the turn ends.
  Private entries for Claude or Cursor remain inactive.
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

## Skills and MCP

Choose **Browse** after connecting or open **Workspace settings → Tool library** at any time.
A skill gives an agent instructions and supporting files.
A Model Context Protocol (MCP) server lets it request tools from a local program or a service.
You can use either with a private sign-in or a compatible shared profile.

1. Check the source and select a registered project to include its files.
   Scanning starts no provider, script or server and makes no network requests.
   You can also [add a local server](#adding-a-local-server) without a CLI configuration.
2. Choose **Add…** beside one item.
   For a batch, check several items and choose **Review**.
   **Select all compatible** selects matching new items and leaves disabled items off.
3. Check **Destinations** and **Roles** under each item, expanding **Change access** for a batch.
   New items default to all compatible providers and roles.
   Personal items can apply across the workspace.
   Project items stay with that project's assignments.
4. Review skill files and executable helpers, server commands or addresses and tool restrictions.
   For each server requesting [settings or credentials](#signing-in-to-a-service), check **Allow** only if you trust it to receive those inputs.
   Leave **Start now and when Multplx opens** off to start a local program on demand.
5. Choose **Add** for new items or **Apply** if your selection includes changes.
   **Cancel** or **Back** leaves saved settings unchanged.
   Original CLI files stay in place.

Eligible agents can request new items on their next turn.
Native slash commands, plugins, hooks and permission grants do not transfer.
Cursor Agent can still load project skills and organization policies, including team hooks, independently.

### Where Multplx looks

| Source | Personal skills | Personal servers | Project servers |
| --- | --- | --- | --- |
| Codex | `~/.codex/skills` | `~/.codex/config.toml` | `.codex/config.toml` |
| Claude Code | `~/.claude/skills` | `~/.claude.json` | `.mcp.json` and the project's entry in `~/.claude.json` |
| Cursor Agent | `~/.cursor/skills` | `~/.cursor/mcp.json` | `.cursor/mcp.json` |
| Shared | `~/.agents/skills` | - | - |

Multplx checks these standard locations and the corresponding skill folders at the project root first.
If the app or background service receives `CODEX_HOME`, `CLAUDE_CONFIG_DIR` or `CURSOR_CONFIG_DIR` at launch, it can also scan those directories under your home folder.
Custom scan locations do not change the [profiles available for sign-in](#sharing-a-cli-profile).
Use private directories outside the selected project for personal items.
Plugin caches and account services are outside this scan.
A scan stops at 256 items or 16 MiB of content and skips configuration files larger than 2 MiB.
The saved library holds up to 128 entries and 16 MiB across all projects in the workspace.

A provider's `skills` folder or a skill folder directly inside it can link to your own skill directory within the same home or selected project.
Keep targets outside private settings and other checkouts.
Keep the profile root, `SKILL.md` and files inside the skill free of links.
For a broken or circular link, point it directly at a readable folder you own, then rescan.
Changing the link target requires a new review.

### Using a skill

Ask an eligible agent to use a skill by name.
For a manual skill, select **Add to draft**, choose an eligible conversation and review the message before sending it.
A selection applies to one message and your provider can retain the text.
If you change the copy, remove the older attachment and add it again.

Small text-only skills can include supporting text directly in the message.
For a skill with scripts or assets, Multplx prepares a temporary copy when the agent uses it.
Relative paths and executable permissions for the owner are preserved.
The agent can read references such as SQL files or run shell and Python helpers under the conversation's [permissions](#session-permissions) and provider approval rules.
Keep required programs installed on the Mac.

If a script already reads a credential file by path, leave that file outside the bundle.
The script still needs permission to read it when it runs.
Keep secrets out of instructions, examples, assets and command output.
Use placeholders in files such as `.env.example`.

- Use a UTF-8 `SKILL.md` up to 64 KiB with a YAML header containing `name` and `description`, followed by instructions.
  Extra descriptive fields can travel with the skill without changing its behavior.
- Each skill can contain up to 2 MiB of text, 16 MiB total, 512 entries and 16 folder levels.
  Supported non-executable assets include common images, fonts, PDFs and Office documents.
- Keep native binaries, automatic hooks and files writable by other users outside the bundle.
  Use the original provider for skills that forbid user invocation or require specific tool rules, execution contexts or dependencies in `agents/openai.yaml`.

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
Each tool call requires a separate decision in **Inbox → Approvals**, even under **Full access**.
Check the program or address, tool name and arguments before you choose **Allow**.
Choose **Decline** if you don't recognize the destination or the requested action.

| Session permission | Library server access |
| --- | --- |
| **Read only** | No server requests |
| **Workspace edit** | Web services only |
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
  Multplx uses Streamable HTTP unless a Claude or Cursor server explicitly selects `"type": "sse"` for legacy HTTP with server-sent events.
  Redirects are unsupported and legacy servers must accept requests at the same origin.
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
- **Cursor environment files** require separate approval for local programs.
  A relative `envFile` starts in your home folder for personal entries or the project root for project entries.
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
Disable the server to stop sharing profile settings and Cursor environment files.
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
- A server approved through **MCP** for private Codex use can conflict with a second copy in the library.
  Keep a single entry for Codex.
- Cursor Agent can refuse a project with its own server, plugin or hook configuration.
  Multplx also checks older Cursor server definitions in its private profile and moves verified app entries out of the launch profile.
  If it reports an unexpected file, preserve it for review before reconnecting.
- For **Needs changes**, expand the item and check each destination's explanation.
  Correct the original file, restore any missing working directory or enable the item at its source, then choose **Rescan after changes**.
  A missing, disabled or changed source makes the saved copy unavailable.
  After a source change, use the refresh button to **Rescan local tools** and choose **Review changes**.
  If the app cannot confirm a save, rescan before repeating it.
- If a local server stops or fails to start, check the executable, working directory and credentials.
  The next approved request can restart it.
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
