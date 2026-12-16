# Your first task in Multplx for Mac

Start on **Home** and tell Multplx what you'd like to get done.
Your main agent, the **Orchestrator**, assigns work to other agents and brings their results back to you.
You can try it without a project or any terminal setup.

## Sign in

1. Open **Multplx.app** in Finder on an Apple silicon Mac running macOS 14 or later.
   See [availability and installation](mac-app.md#availability-and-installation) if you need a build.
2. Choose a [supported provider](mac-app.md#packages-and-sign-in) and follow the sign-in prompts.
   A private sign-in keeps your app profile separate.
   To explore first, choose **Set up later** and return through **Workspace settings → Models & accounts**.
3. Check your account and [plan limits](mac-app.md#costs-and-limits).
   If prompted, choose a model for **Current chat**.

New sessions request **Full access** by default.
Agents can run commands, edit files outside a project and use the network without asking first, subject to provider and macOS restrictions.
To choose a narrower [permission](mac-app.md#session-permissions), open **Workspace settings → Chat → Permissions for new sessions** and select **Save default**.

## Send a first message

Try this in the message box at the bottom of Home.

> I'm building a Mac notes app that works offline.
> Should I save notes as text files or use SQLite?
> Compare the trade-offs and give me a short recommendation.

Choose **Send** and watch the graph as agents join the work.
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

## Set up Home widgets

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

## Before you leave

Check the changes, tests and any remaining questions.
If you have a pull request, the final merge is yours.
Keep Multplx running during active work unless **Workspace settings → Workspace** confirms that background work is on.

Explore **Browser** and **Terminal** on Home or visit [Workspace settings](mac-app.md#workspace-settings) for skills, usage and other tools.
For an interrupted session, see [updates and recovery](mac-app.md#updates-and-recovery).
