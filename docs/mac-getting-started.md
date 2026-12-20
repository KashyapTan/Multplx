# Your first task in Multplx for Mac

Start on **Home** and tell Multplx what you'd like to get done.
The graph shows the team, and the composer at the bottom addresses the orchestrator.
Your main agent, the **Orchestrator**, assigns work to other agents and brings their results back to you.
You can try it without a project or any terminal setup.

## Sign in

1. Open **Multplx.app** in Finder on an Apple silicon Mac running macOS 14 or later.
   See [availability and installation](mac-app.md#availability-and-installation) if you need a build.
2. Choose a [provider](mac-app.md#packages-and-sign-in) and review what it will share.
   - If Multplx finds a CLI profile, choose **Use Codex profile** or **Use Claude profile** to check and reuse its login.
     The provider can refresh that login and save chats in your CLI history.
     Choose **Use a separate account** to keep your login and history separate.
   - Without a profile, choose **Sign in to Codex** or **Sign in to Claude**.
   - Choose **Continue with Cursor** to use this workspace's private Cursor sign-in.
   - If Multplx can't find a local installation, use the download offered for your sign-in method.
     Multplx verifies the package and keeps a private copy.
3. Complete any browser prompts and check your account and [plan limits](mac-app.md#costs-and-limits).
   For Cursor, choose **Use my Cursor plan** only if you accept possible charges.
   If prompted, choose a model for **Current chat**.
4. If offered, choose **Skip** to start chatting or **Browse** to [review skills and MCP servers](mac-app.md#skills-and-mcp).
   You can do this later in **Workspace settings → Tool library** or [add a local server](mac-app.md#adding-a-local-server) yourself.
   Sign-in leaves your old CLI chats where they are.
   [Import read-only copies](mac-app.md#imported-chats) separately if you want them.

To explore first, choose **Set up later** and return through **Workspace settings → Models & accounts**.

New sessions request **Full access** by default.
Agents can run commands, edit files outside a project and use the network without asking first, subject to provider and macOS restrictions.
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
| Grant or deny permission | In **Inbox → Approvals**, review the action and choose **Allow** or **Decline**. |
| Talk to one agent | Click the agent on the graph or use **Find Agent** (**⌘F**). |
| Review the outcome | Check **Inbox → Results** and open the agent's **Results** or **Files** for details. |

In an agent's window, check **Task** for its assignment and open **Transcript** to reply directly when available.
A chat reply can't approve a tool request.

## Try a project

Open **Workspace settings → Projects → Add project**.
Use **Browse…** to choose a local Git repository with at least one commit, then click **Register**.
Name the project in your next Home message.

> In Notes, find where we save a note and show me the relevant files without changing anything.

When you ask for a change, Multplx automatically gives the agent making it a separate checkout.
Open that agent's **Files → Review work** when available to preview the changes.

## Follow up or pause

In **Agent settings → Chat → When busy**, **Queue** saves follow-ups for later by default.
**Steer** asks this agent to stop its current turn before starting your new request.
**Stop turn** pauses this chat's queue and leaves other agents running.

If a message seems missing, open the conversation and look under **Queued** before sending again.
Use **Check delivery** when offered.
Review saved messages before choosing **Resume queue**.
If a worker can't receive replies, ask the orchestrator about the existing task.

## Before you leave

Check the changes, tests and remaining questions.
Leave the final merge to a human reviewer.
Keep Multplx running during active work unless **Workspace settings → Workspace** confirms that background work is on.

See [Multplx for Mac](mac-app.md) for [Home widgets](mac-app.md#home-widgets), account options and recovery.
