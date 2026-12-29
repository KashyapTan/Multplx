# Your first task in Multplx for Mac

Start on **Home** and tell Multplx what you'd like to get done.
The graph shows the team, and the composer at the bottom addresses the orchestrator.
Your main agent, the **Orchestrator**, assigns work to other agents and brings their results back to you.
You can try it without adding a project.

## Sign in

1. Open **Multplx.app** on an Apple silicon Mac running macOS 14 or later.
   For a [Homebrew installation](mac-app.md#availability-and-installation), open **Multplx (Homebrew)** from Applications or use `multplx --app`.
2. If you see **Choose a provider**, select Codex, Claude Code or Cursor Agent.
   Review the [detected CLI](mac-app.md#packages-and-sign-in) and verify it if prompted.
   If it is missing, approve installation when offered or follow the official instructions and choose **Check again**.
3. Read the access notices and [billing terms](mac-app.md#costs-and-limits).
   Check the active account and organization in the provider’s CLI if you’re unsure which profile you’ll connect.
   The CLI can refresh your login, save chats and run hooks and servers.
   If signed out, choose **Sign in** and follow the provider's prompts.
   If already signed in, review any extra accounts under **Also connect** before choosing **Connect**.
   For Cursor, choose **Use my Cursor plan** only if you accept possible charges.
   If prompted, use **Choose model** to set the model for **Current chat**.
4. If offered, choose **Skip** to start chatting or **Browse** to [review skills and MCP servers](mac-app.md#skills-and-mcp).
   Use **Settings → MCPs & integrations** to [check existing integrations](mac-app.md#find-and-manage-integrations) before adding a server.
   You can review assignments later in **Settings → Tool library**.
   Earlier CLI chats stay with the provider.

To explore first, choose **Set up later** and return through **Settings → Models & accounts**.

New sessions request **Full access** by default.
Agents can run commands, edit files outside a project, use the network and call [authorized tools](mac-app.md#approving-server-access) without asking first.
Provider, organization, tool and macOS restrictions still apply.
In **Settings → Chat → Permissions**, review **Current conversation** before sending your first message.
To set a narrower [permission](mac-app.md#session-permissions) for future sessions, change **New sessions** and choose **Save default**.
Existing conversations keep their permissions.

## Send a first message

Try this in the message box at the bottom of Home.

> I'm building a Mac notes app that works offline.
> Should I save notes as text files or use SQLite?
> Compare the trade-offs and give me a short recommendation.

Choose **Send** and watch the graph as agents join the work.
Messages, including **Steer** follow-ups, appear immediately while delivery continues in the background.
Hover over an agent or focus it with the keyboard to see its name.
Select an agent to open **Chat** or switch to **Timeline** for recent activity.
Home shows recent replies.
Press **⌘1** there for the full conversation with the orchestrator.
Closing Chat leaves the turn running.

| What you want to do | Where to look |
| --- | --- |
| Check progress | Press **⌘3** on Home to open **Tasks**, select a title and use the arrow to open the agent’s chat. |
| Answer a question | Open **Inbox → Questions**, expand the row, check the sender and choose **Reply** after entering your answer. |
| Choose models for workers | Name the provider, model and optional effort in chat or [review pending choices](mac-app.md#choose-models-for-new-tasks) in **Inbox → Questions**. |
| Review tool requests and proposed changes | In **Inbox → Approvals**, check the requester, action and scope before deciding. |
| Talk to one agent | Click the agent on the graph or find a hidden agent with **Search agents** (**⌘F**). |
| Review the outcome | In **Inbox → Results**, expand a row and use the arrow to open the conversation. |

The circled check at the top of Home opens **Inbox** with **All events** selected.
A chat reply can't approve a tool request.

## Try a project

Open **Settings → Projects → Add project**.
Use **Browse…** to choose a local Git repository with at least one commit, then click **Register**.
Name the project in your next Home message.

> In Notes, find where we save a note and show me the relevant files without changing anything.

For an implementation task in a registered project, Multplx prepares a separate checkout for the agent.
In the worker’s chat, click the agent’s name and choose **Files → Review work** when available to preview the changes.

## Follow up or pause

In **Settings → Chat → When busy**, **Queue** saves follow-ups for later by default.
**Steer** adds guidance to a running Codex or Claude turn.
On Cursor, Steer pauses briefly and cancels the current request.
Once Cursor confirms cancellation, your guidance starts a new turn in the same conversation.
Check the composer before pressing Return.
It shows **Queue** when this turn can't receive live guidance.
**Stop turn** pauses this chat's queue and leaves other agents running.

If a message shows **Delivery unconfirmed**, use **Check delivery** once connected.
Open the conversation and [check the message status](mac-app.md#queue-steer-and-stop) before retrying.
Review saved messages before choosing **Resume queue**.
If a worker can't receive replies, [check the assignment and its coordinator](mac-app.md#finish-or-keep-an-assignment).

## Start a separate conversation

Choose **New session → Start new session** on Home for a fresh graph and orchestrator chat.
Earlier work can continue while you work in the new session.
Choose **Chat history** (**⇧⌘H**) to return to the earlier graph, messages and Inbox.

## Before you leave

Check the changes, tests and remaining questions.
Leave the final merge to a human reviewer.
Keep Multplx running during active work unless **Settings → Preferences** confirms that [background work](mac-app.md#closing-the-window-and-quitting) is on.

See [Multplx for Mac](mac-app.md) for [Home widgets](mac-app.md#home-widgets), account options and recovery.
