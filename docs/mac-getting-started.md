# Your first task in Multplx for Mac

Start on **Home** and tell Multplx what you'd like to get done.
The graph shows the team, and the composer at the bottom addresses the orchestrator.
Your main agent, the **Orchestrator**, assigns work to other agents and brings their results back to you.
You can try it without adding a project.

## Sign in

1. Open **Multplx.app** on an Apple silicon Mac running macOS 14 or later.
   For a [Homebrew installation](mac-app.md#availability-and-installation), use `multplx --app`.
2. Choose Codex, Claude Code or Cursor Agent.
   Review the [detected CLI](mac-app.md#packages-and-sign-in) and verify it if prompted.
   If it is missing, approve installation when offered or follow the official instructions and choose **Check again**.
3. Check the account and organization.
   On first launch, **Also connect** lets you select other verified accounts to connect together.
   Review each one before choosing **Connect**.
   If signed out, choose **Sign in** and follow the provider's prompts.
   The CLI can refresh your login, save chats and run hooks and servers.
   Your current [billing terms](mac-app.md#costs-and-limits) apply.
   For Cursor, choose **Use my Cursor plan** only if you accept possible charges.
   If prompted, choose a model for **Current chat**.
4. If offered, choose **Skip** to start chatting or **Browse** to [review skills and MCP servers](mac-app.md#skills-and-mcp).
   Use **Workspace settings → MCP** to [check existing integrations](mac-app.md#find-and-manage-integrations) before adding a server.
   You can review assignments later in **Workspace settings → Tool library**.
   Sign-in leaves your old CLI chats where they are.
   [Import read-only copies](mac-app.md#imported-chats) separately if you want them.

To explore first, choose **Set up later** and return through **Workspace settings → Models & accounts**.

New sessions request **Full access** by default.
Agents can run commands, edit files outside a project, use the network and call [authorized tools](mac-app.md#approving-server-access) without asking first.
Provider, organization, tool and macOS restrictions still apply.
To choose a narrower [permission](mac-app.md#session-permissions), open **Workspace settings → Chat → Permissions for new sessions** and select **Save default**.

## Send a first message

Try this in the message box at the bottom of Home.

> I'm building a Mac notes app that works offline.
> Should I save notes as text files or use SQLite?
> Compare the trade-offs and give me a short recommendation.

Choose **Send** and watch the graph as agents join the work.
Select an agent to inspect its assignment or open its conversation.
Home shows recent replies.
Press **⌘1** there for the full conversation.

| What you want to do | Where to look |
| --- | --- |
| Check progress | Open **Tasks** with **⌘3** from Home. |
| Answer a question | Open **Inbox** at the top, select **Questions**, check the sender and reply with **Answer**. |
| Choose models for workers | Name the provider, model and optional effort in chat. If prompted, [review the choices](mac-app.md#choose-models-for-new-tasks) in **Inbox → Questions**. |
| Review tool requests and proposed changes | In **Inbox → Approvals**, check the requester, action and scope before deciding. |
| Talk to one agent | Click the agent on the graph or use **Find Agent** (**⌘F**). |
| Review the outcome | Check **Inbox → Results** and open the agent's **Results** or **Files** for details. |

In an agent's window, check **Task** for its assignment and open **Transcript** to reply directly when available.
A chat reply can't approve a tool request.

## Try a project

Open **Workspace settings → Projects → Add project**.
Use **Browse…** to choose a local Git repository with at least one commit, then click **Register**.
Name the project in your next Home message.

> In Notes, find where we save a note and show me the relevant files without changing anything.

For an implementation task in a registered project, Multplx prepares a separate checkout for the agent.
Open that agent's **Files → Review work** when available to preview the changes.

## Follow up or pause

In **Agent settings → Chat → When busy**, **Queue** saves follow-ups for later by default.
**Steer** asks this agent to stop its current turn before starting your new request.
**Stop turn** pauses this chat's queue and leaves other agents running.

If a message shows **Delivery unconfirmed**, use **Check delivery** once connected.
Open the conversation and [check the message status](mac-app.md#queue-steer-and-stop) before retrying.
Review saved messages before choosing **Resume queue**.
If a worker can't receive replies, [check the assignment and its coordinator](mac-app.md#finish-or-keep-an-assignment).

## Before you leave

Check the changes, tests and remaining questions.
Leave the final merge to a human reviewer.
Keep Multplx running during active work unless **Workspace settings → Workspace** confirms that background work is on.

See [Multplx for Mac](mac-app.md) for [Home widgets](mac-app.md#home-widgets), account options and recovery.
