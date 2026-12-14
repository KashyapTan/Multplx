# Multplx for Mac

Use **Chat** for the main conversation, **Agents** to follow delegated work and **Tasks** to review questions and results.
The standalone app carries its own private Rust host, Git, instructions, skills and workflow templates.
App workflows require no public command, terminal setup, global provider hooks, PATH changes or Homebrew.
The [command-line workspace](getting-started.md#prerequisites) has separate installation, accounts and state.

## Availability and installation

This checkout contains a release candidate.
A successful development build does not establish a public download, Apple notarization or approval to redistribute a provider.
The deployment target is macOS 14 or later.
The private Codex package currently targets Apple silicon.
A working provider also requires a supported build, account, model and service access.

When a verified distribution build is available, copy **Multplx.app** to **Applications** and open it from Finder.
If macOS rejects the signature or Multplx reports a missing or changed component, keep your existing workspace and obtain an intact compatible build.
Avoid replacing individual helpers or turning off macOS security checks.
Contributors can follow the [local build and validation steps](../CONTRIBUTING.md#native-mac-builds).

## First conversation

1. Open **Chat** and draft a request.
   Starting the app checks the workspace without sending a setup prompt or signing you in.
2. Choose **Connect Codex** and review the consent dialog.
   **Download and Connect** obtains the pinned Apple silicon package from OpenAI's GitHub release.
   **Choose Existing…** lets you select a supported official archive or the executable inside its original package.
   Multplx verifies the package before storing its private copy.
   Cancel if you do not want the download or connection.
3. Complete sign-in in your browser if prompted.
   Use an eligible ChatGPT account and wait for the account check and available model list.
   Provider usage limits and charges apply.
   Do not paste credentials into Chat.
4. For repository work, open **Workspace settings → Projects** and add the existing local checkout.
   Use a repository with a committed starting revision.
   Project-free research needs no checkout.
5. Send the request in Chat.
   For example, ask “Investigate why the export test fails in Atlas and report the cause before making changes.”
   The first actual turn receives its role, current assignment, outstanding decisions and recent results privately.

A listed provider or stored package alone does not establish a connection.
The production registry at this revision keeps Claude unavailable pending verified sign-in and subscription support.
Cursor remains unavailable pending account and billing verification.
Pi belongs to the separate CLI.
Controlled test peers establish protocol behavior only.
A provider's own app, subscription or existing command-line login does not guarantee access through Multplx.

## Queue, Steer and Stop

Check the conversation title and selected assignment before sending.
Drafts, attachments and queued messages belong to their original recipient.

| Action | Effect in the selected conversation |
| --- | --- |
| **Queue** | Saves the message for a later turn in the order it arrived. |
| **Steer** | Immediately interrupts the whole turn and starts a replacement in the same conversation only after the host verifies the stop. |
| **Stop** | Requests a stop without a replacement and pauses the queue until you resume it. |

Queue is the default.
A message held for editing keeps its place and blocks later items from passing it.
Steer preserves the earlier queue.
It never inserts text into a running turn or interrupts another agent.
Stopping a parent conversation leaves its workers separate.
Use task cancellation only when you intend to cancel the selected assignment.
If the app cannot verify a stop or submission, review the affected conversation before taking another action.
A saved message can still be waiting for admission, provider access or a decision.

### Simultaneous turns

In **Workspace settings → Workspace → Advanced**, set **Simultaneous turns** from 1 to 20.
The default is 8, with one slot reserved for main Chat and up to seven shared by workers and scoped coordinators.
At any limit of 2 or more, one slot stays available for main Chat even when its queue is empty.
At 2, a coordinator must finish its turn before a child can use the same background slot.
At 1, Chat and background work take turns when both are ready.
Lowering the limit lets existing turns finish.
Unconfirmed stops still count, so a new turn may have to wait while the workspace returns to the new limit.
Increasing the limit can increase usage, and provider limits still apply.

## Review work and decisions

Use **Agents** to inspect ownership and message the intended worker.
Use **Tasks** to check the current assignment, its revision, open questions and available evidence.
Answer a question through its decision control.
A chat reply does not grant a provider permission.
After a revision, check that a decision still concerns the accepted work.
A saved answer, submission to the provider and acknowledgement by the worker happen separately.

Check reported commits, tests, limitations and source artifacts before accepting a result.
Implementation, review, publication and merge are separate outcomes.
Only humans merge pull requests.
A template describes stages and decisions.
Its presence in the bundle does not start a workflow.

## Workspace settings

- **Workspace** shows connection state, the busy-message default and available background controls.
- **Models** lists provider status and model choices.
  An unavailable choice needs a verified connection before it can be used.
- **Projects** manages local checkouts.
  Changing the selected project leaves previous assignments bound to their original checkout.
- **Skills** and **MCP** manage workspace settings.
  Built-in guidance and imported content have different trust boundaries.
  Only add MCP servers you trust.
  A configured server can require separate authorization and access to your files.
  Check its connection before relying on a tool.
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

## Updates and recovery

1. Review active attempts, held edits and outstanding decisions before an update.
   Preserve unpublished work and allow active operations to settle.
2. Open **Workspace settings → Updates & recovery** and choose **Check again**.
   Review the affected component and version.
   Use **Later**, **Recover** or **Roll back** only when available for that component.
   Replacing a provider can require renewed verification of saved sessions.
3. If another installer changed the app, host or provider, reopen the workspace and review the connection, account, assignment and pending actions before resuming.
   A missing connection does not prove that a request failed.
   Keep uncertain messages and evidence in place without sending duplicates.
4. If recovery remains unavailable, keep the original files and export diagnostics from **Workspace settings** for review.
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

For the pinned Codex upgrade from 0.174.0 to 0.177.4, choose **Update Codex…** in **Models** when available.
Review the new version and confirm the private package replacement.
Let affected conversations reach a verified idle state first.
Reconnect and verify the same account, project and saved conversation before continuing.
A failed check or lost reply can leave the old conversation blocked.
Rollback requires a retained previous version and an unused candidate.
It cannot undo provider requests or restore permission for a different account.

### Earlier workspaces

The regular app keeps its private workspace in the user's Application Support folder under Multplx/Workspace.
Development builds use Multplx Development/Workspace.
In **Earlier workspaces**, inspection leaves the source unchanged.
Review the report before choosing **Archive history…**.
Use **Check archive** to check the copy and **Undo archive…** only when offered.
An archive preserves historical records without reactivating prior sessions, decisions or queued messages.
Register any current checkouts separately.

See the [verification record](verification/runtime-backends.md#native-mac-app) for the tested boundaries.
