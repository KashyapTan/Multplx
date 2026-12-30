# Getting started

For the standalone app, start with [Multplx for Mac](mac-app.md).
It has its own workspace and uses [installed provider CLIs](mac-app.md#packages-and-sign-in).
Homebrew installs the app and the separate compatibility CLI together.

Install the CLI runtime once, register a repository and start one orchestrator conversation.
You do not need a prebuilt release archive.
[Documentation index](README.md) · [Human command reference](commands.md) · [User guide](user-guide.md).

## Install with Homebrew

Use current Homebrew 7 and Apple Command Line Tools on macOS 14 or later.
For a new or existing installation, run this command to install both the formula and its Applications launcher.
Quit Multplx and finish active sessions before updating an existing installation.

```sh
brew install --appdir="$HOME/Applications" kashyaptan/multplx/multplx kashyaptan/multplx/multplx-app
```

Open **Multplx (Homebrew)** in your home folder’s Applications folder.
Search for it in Spotlight once macOS finishes indexing.
The launcher opens the formula’s current app and exits.
It stays separate from any standalone or development copy named **Multplx.app**.
If another item already occupies the launcher path, review it before retrying and avoid forcing an overwrite.

The two names [trust only these packages](https://docs.brew.sh/Tap-Trust) from [our tap](https://github.com/KashyapTan/homebrew-multplx).
The cask builds a small launcher locally from checksummed Swift source.
A formula upgrade alone cannot install a cask or write to your Applications folder.
If you already use the formula, the command above adds the launcher once and keeps your existing workspace.

Homebrew downloads a checksummed [bottle](https://docs.brew.sh/Bottles) on Apple silicon Macs compatible with the build runner’s macOS version and Homebrew prefix.
It installs Git, GitHub CLI, `jq` and `tmux` as needed.
The bottle includes the compiled workspace app and commands.
The prebuilt app uses an ad hoc signature and has no Apple notarization.
If local security policy requires building the formula on your Mac, add `--build-from-source` to the install command.
On other supported Macs, Homebrew falls back to the source build.
Source builds need Xcode or Command Line Tools with Swift 6.2 or newer and take several minutes.
Homebrew supplies Rust and Cargo as build dependencies.
The formula does not include agent CLIs.
Follow [Your first task](mac-getting-started.md) to get started.

### Switch from another installation

Before switching, check `type -a multplx mx` for older installations.
If the unrelated Homebrew `mx` formula is linked, resolve that name conflict before proceeding.
Avoid forcing an overwrite.
Commands in `~/.local/bin` may take precedence over the Homebrew links.
If you configured a custom operational home, keep your existing installation until you have planned its migration.
For a previous default Multplx installation, verify the paths, quit the app and finish active sessions before removing the old launchers.

```sh
"$HOME/.local/bin/multplx" paths
"$HOME/.local/bin/multplx" launcher-install --uninstall
```

This preserves the operational home and repositories.
Use [the original installation options](#uninstall) for custom paths.
Start a fresh shell after switching and check `type -a multplx mx` again.
A Homebrew installation uses the default home under `~/.local/share/multplx/home` or the corresponding `XDG_DATA_HOME` location.
The native Mac workspace uses Application Support and does not read this CLI home.

### Use the short command

If you only want the formula, use `brew install kashyaptan/multplx/multplx`.
Once you have [trusted the formula](https://docs.brew.sh/Tap-Trust), you can use `brew install multplx`.
The formula keeps the native app in Homebrew’s prefix.
Running `multplx` asks macOS to register the installed bundle without creating a Finder shortcut.
Use `multplx --app` to open the native app with either installation method.
Run `multplx` for the terminal workspace or `mx --help` to explore the coordination commands.

### Update or remove a Homebrew installation

To update from the Mac app, finish managed sessions and choose **Update** in the [update notice](mac-app.md#updating-the-app).
To update in Terminal, finish managed sessions and quit the app first.

```sh
brew update
brew upgrade multplx multplx-app
```

For a formula-only installation, use `brew upgrade multplx`.
The Applications launcher follows the current formula even when the Mac app upgrades it independently.
The formula tracks successful builds of `main`.
The compatibility launcher checks the packaged command-line assets after a change.
It refuses to adopt a different installation or run mismatched assets.
Review compatibility launcher upgrade prompts in the terminal.
Homebrew owns both public commands and the bundle.
Per-user executables live under the data directory in `multplx/brew-bin` and do not need to be added to your shell path.

To remove the per-user CLI runtime too, run `mx launcher-install --uninstall` before removing the formula.
If you installed the Applications launcher, remove it first with `brew uninstall --cask multplx-app`.
If you moved or replaced the launcher, Homebrew may refuse to remove the replacement.
Keep the replacement safe and restore the original launcher to its original path before retrying.
Then run `brew uninstall multplx`.
Homebrew leaves your workspace and any manually created shortcuts in place.

## Prerequisites

Use macOS or Linux with Bash, Git and current stable Rust/Cargo for the source build.
The runtime's [toolchain](configuration.md#toolchain) includes Git, `gh` and `jq`; use `tmux` for the reference backend and `lsof` for safe worktree cleanup.
Install and authenticate at least one harness: Codex CLI (`codex`), Claude Code (`claude`), Cursor CLI (`agent` or `cursor-agent`) or Pi (`pi`).
The Multplx installer does not install an agent CLI or sign you into a provider.

On macOS with Homebrew:

```sh
brew install rust git gh jq tmux
```

macOS normally supplies `lsof`.
If the compiler reports missing developer tools, run `xcode-select --install`, finish that installation and retry.

On Ubuntu/Debian:

```sh
sudo apt-get update
sudo apt-get install -y build-essential git curl gh jq tmux lsof
```

Install current stable Rust using [rustup](https://rustup.rs/) if `cargo --version` is unavailable or the distribution's Rust is too old.
An older compiler may not support this repository's Rust 2024 edition or locked dependencies.
After installing Rust, open a new terminal so Cargo is on `PATH`.
For other Linux distributions, install the same tools with the system's package manager.

Check the build tools before starting:

```sh
git --version
cargo --version
```

## Install from a clone

```sh
git clone https://github.com/KashyapTan/Multplx.git
cd Multplx
./install.sh
export PATH="$HOME/.local/bin:$PATH"
multplx paths
```

If you already have this checkout, start at `cd /path/to/Multplx` and run `./install.sh`.
Do not clone a second copy just to install it.
The command builds the locked release binary, assembles matching assets and runs the transactional installer.
It installs the command, operating contract, harness integration, skills, workflows and dashboard together.
The clone is not used as the operational home, and no agent is launched during installation.
The first compile may take several minutes.

Defaults are:

| Item | Default location |
| --- | --- |
| Command | `~/.local/bin/multplx` |
| Installation records | `~/.config/multplx` |
| Runtime assets | `~/.local/share/multplx/runtime` |
| Operational home | `~/.local/share/multplx/home` |

The corresponding XDG environment variables can change these defaults.
The installer prints the actual paths; `multplx paths` confirms them.
For future zsh terminals, add this line once to `~/.zshrc` (or `~/.bashrc` for Bash):

```sh
export PATH="$HOME/.local/bin:$PATH"
```

If you used a custom binary directory, add that printed directory instead.
For example, an entirely separate installation is:

```sh
./install.sh --bin-dir "$HOME/.local/multplx-test/bin" \
  --config-dir "$HOME/.local/multplx-test/config" \
  --data-dir "$HOME/.local/multplx-test/data"
```

A verified retired private home can retain an unsubmitted replacement reservation from an interrupted retry.
It can also retain the exact submitted first-launch intent when startup failed before the Running receipt was recorded.
That case requires a matching retained private-home archive and unchanged initial launch binding; it still requires fresh endpoint and process checks before upgrade.
Upgrades include that exact reservation in the same safe-cleanup preview and quarantine it only after successful installation and consent.
Declining or failing installation preserves it.
Unknown ownership, an occupied old home, a changed lease, a partial retirement or a progressed successor launch remains refused.

For an administrative recovery before installing, use a verified runtime that supports the narrow owner:

```sh
mx upgrade-cleanup retired-intent inspect --root /absolute/runtime --home /absolute/home --task TASK_ID
mx upgrade-cleanup retired-intent apply --root /absolute/runtime --home /absolute/home --task TASK_ID
```

Inspect is read-only.
Apply requires all runtime users to be quiescent and never starts or stops sessions.
It retains the exact intent bytes, retired-home lease and launch receipts in `state/.retired-spawn-intents/`; repeating it recovers an interrupted quarantine without creating another launch.
Task records, private archives, project worktrees and completion facts survive.
This command handles a proven retired task's exact unsubmitted successor or submitted first-launch intent.
It does not perform general launch retries or home migration.

Use `./install.sh --help` for supported options.
Keep the source checkout for future `git pull` and upgrades, or use the download bootstrap below.

## Download and install from anywhere

The published bootstrap installs from the public `main` branch:

```sh
curl -fsSL https://raw.githubusercontent.com/KashyapTan/Multplx/main/install-from-github.sh | bash
```

The bootstrap downloads a temporary clone of `main`, runs the same installer and removes its temporary checkout afterward.
It needs the same prerequisites and builds from source; it is not a prebuilt binary download.
To inspect the script before executing it, download it to a file, read it and run it with Bash.

## Register your first project

Use an existing Git checkout with at least one commit:

```sh
multplx projects register ~/dev/my-app --alias my-app
multplx projects list
```

Replace `~/dev/my-app` with your repository's actual path.
Registration leaves its files and branch alone.
A project can be remote-free for local work.
Uncommitted files are preserved but are not automatically included in the task's committed starting revision.

## Start the orchestrator

With your chosen harness installed and authenticated:

```sh
multplx chat codex
```

Alternatives are `multplx chat claude`, `multplx chat cursor` and `multplx chat pi`.
The launcher remembers the selection; later use `multplx chat`.
Complete the harness's own authentication or trust prompt if it appears.
An existing live conversation remains authoritative; the launcher connects through a supported route or tells you where that conversation is.
It does not create a second orchestrator to bypass an attachment limit.
[Launcher verification](verification/launcher.md) records tested provider boundaries.

Ask in the chat:

```text
Fix the login issue in my-app. Run the relevant tests and open a PR.
```

For a local-only outcome, say so instead of asking for a PR.
GitHub publication needs ordinary authentication, such as `gh auth login`; only the human merges PRs.

## Follow the work

In another terminal:

```sh
multplx
```

Use arrows to browse, `Tab` to change sections, `c` to enter chat and `v` to open MX Viz.
The terminal workspace is a dashboard for the same orchestrator, not another AI chat.
MX Viz is the browser dashboard, with a detailed Tasks view and a searchable, collapsible Agents graph.
Closing the workspace or browser does not stop independent tasks.
For a plain terminal summary or command-line request:

```sh
multplx workspace --plain
multplx task --project my-app "Investigate the flaky test"
```

The request receipt means accepted, not started or completed.
See the [command reference](commands.md) for discovery, dependencies, scoped coordinators, workflows and recovery.

## Upgrade

From your source checkout, after stopping or reconciling active runtime users:

```sh
git pull --ff-only
./install.sh --upgrade
```

If you installed through the download bootstrap, rerun it with `--upgrade` once that script is published:

```sh
curl -fsSL https://raw.githubusercontent.com/KashyapTan/Multplx/main/install-from-github.sh | bash -s -- --upgrade
```

Use the same custom path options if you selected non-default installation directories.
Upgrade preserves operational data and repositories; live or uncertain runtime users can prevent it.
If it finds a verified stale workspace launch reservation for a previous process lifetime, it asks before removing that reservation.
Stale-launch recovery alone never authorizes stopping a live process.
An uncertain launch owner remains refused.
Stopped standing workers require confirmation after the installer verifies their canonical ownership, exact endpoint absence and leased private home, including recorded child routes.
One default-No prompt previews exact owned task endpoints, primary sessions, stopped records, any verified stale launcher reservation and safely repairable historical state.
The preview warns that stopping live sessions interrupts active work.
Yes stops only the verified approved executions through their owners, checks quiescence again, then replaces the runtime.
No or EOF leaves live sessions and durable task state untouched.
With cleanup consent, upgrade archives canonical completed idle private homes through the lifecycle owner and retains their original task metadata as typed retirement evidence.
It preserves private bytes and every separately allocated project worktree, including uncommitted work.
Current dependencies, unanswered decisions, incomplete attempts, children, foreign parent routes, undelivered private outcomes and uncertain ownership remain visible with a retention reason.
Malformed, linked, unreadable or unknown pending-reply records retain task authority rather than being treated as an empty queue.
An absent endpoint or prose describing a later successful job never proves completion or answers a question.
Historical same-home root outcomes are delivered only when exact accepted envelopes and canonical completed task facts prove that they are settled; delivery and archive receipts preserve their original identities.
Obsolete wakes retain their stable event, durable superseded disposition and acknowledgement; pending waiting continuations remain untouched.
Retired task wakes can also be repaired independently using committed retirement evidence.
Dangling PR poll artifacts are quarantined without executing checks or querying the forge, even when an earlier migration scan marker exists.
A queued backlog item for a completed retired task is held through the backlog owner so it cannot redispatch accidentally; a manual backlog instead shows the required action.
The installer writes a private snapshot backup under `state/.upgrade-cleanup/` before cleanup and stores revision-bound retirement evidence under `state/.upgrade-retirements/`.
Interrupted retirement resumes its exact lifecycle journal after fresh consent, excluding live or unknown session owners and preserving any changed task revision.
If runtime installation fails, cleanup does not run.
If cleanup fails after installation, the command reports that the runtime was upgraded, retains recovery evidence and asks you to rerun the same upgrade.
Items that appear after preview remain for a later upgrade; cleanup does not broaden the approved selection.
A clean upgrade adds no cleanup confirmation.
Upgrade never marks unfinished work complete or manufactures a human decision.
Exact retired-home receipts and unsubmitted successor reservations can be retained as stopped historical ownership only when their predecessor, route, lease and fresh endpoint checks agree.
A preallocation Reserved successor also requires its exact owner intent, frozen replacement operation and matching root admission, a proven absent creator process lifetime, and no matching live task in backend inventory.
The preview identifies this as an unsubmitted successor preserved for explicit spawn recovery; upgrade neither deletes its retry boundary nor launches it.
Custom launch request names are matched by typed task and attempt identity, rather than filename prefixes.
A historical endpoint reused by another task is recognized only when that task has a current canonical record in the same root portfolio and passes the backend's exact physical execution proof in a different directory.
The preview lists stopping under the current owner's identity; the historical task never grants stop authority over the reused pane.
For an unfinished historical task, automatic interruption additionally requires its unique exact released root admission, absent creator lifetime, and no retained execution or replacement intent.
Consent records a failed interruption, detaches the obsolete endpoint, preserves pending decisions, work, allocations and historical receipts, and leaves explicit recovery pending instead of marking the task complete.
A task with an unanswered decision continues waiting for that decision.
The lifecycle owner stores the original metadata and status bytes in a recoverable filesystem transition, with a task-bound reconciliation receipt; an interrupted transition can resume after fresh proof and consent on the next upgrade.
Repeated upgrades recognize the exact reconciled launch as historical, and bootstrap skips its detached endpoint rather than reusing or relaunching it.
Malformed or unmatched intents and orphan launch receipts require explicit owner reconciliation; upgrade never deletes these records.
Uncertain inventory, malformed or foreign ownership, transferred authority and unknown native executions remain refused with exact inspection guidance.
Herdr has been retired.
An unsupported recorded endpoint requires manual reconciliation.
Retain its original assignment, pending decisions, workspace and unlanded work.
Never substitute a new endpoint for an unresolved one.
Extra tmux panes, a changed execution directory, or missing stable backend ownership evidence also remain refused.
Use `MX_HOME=/exact/owner/home multplx task-model inspect TASK_ID` to inspect a refused record, then reconcile through that home's lifecycle owner.
For a noninteractive upgrade, pass `--recover-stale-launch` and/or `--allow-stopped-agents` with `--upgrade` to confirm the corresponding verified cases.
These flags never authorize stopping live sessions.
Add `--stop-managed-sessions` to explicitly authorize verified live stops in noninteractive use.
Add `--cleanup-stale-state` to explicitly consent to the previewed cleanup during a noninteractive upgrade.
It does not authorize live stops or remove ambiguous work.
Each flag confirms only its named case; none overrides uncertain or foreign ownership.
A partial or uncertain stop leaves the runtime unchanged and retains task records and stop receipts; rerun the same upgrade to review remaining users.
Keep the listed terminal windows unchanged until upgrade finishes; backend UI replacement cannot be serialized by Multplx lifecycle locks.
The installer rechecks immutable terminal identities and process lifetimes immediately before stopping each endpoint.
Finish spawn/replacement commands before upgrade and do not start new ones until it completes, particularly commands using an older installed binary.
The installer holds the existing lifecycle locks for recorded tasks, and current spawn rechecks the installed binary and asset generation under its task lock.
Uninstall still requires explicit retirement and refuses retained task records, including stopped workers.
`./install.sh` runs the newly built package's installer, so an older installed binary does not determine these upgrade checks.
For package-mode installs created by this installer, use this upgrade command rather than `multplx update`, which owns legacy source-mode updates.
For an old installation that points directly at a source checkout, uninstall its registered application first and make a fresh full installation.
Before reusing a legacy operational home, follow [home migration](state-migration.md); a new default home does not import old task state automatically.

## Uninstall

```sh
multplx launcher-install --uninstall
```

Supply the same `--bin-dir`, `--config-dir` and `--data-dir` options for a custom installation.
Uninstall removes owned application files and installation records while preserving operational data and repositories.
It refuses unrecognized binaries and active or uncertain packaged runtime users.
An older launcher without this subcommand can be removed from a built checkout using `target/release/mx launcher-install --uninstall` with its installation directory options.
Do not delete your source checkout or operational home to uninstall the command.

## If something fails

| Symptom | What to do |
| --- | --- |
| `cargo` missing or compiler too old | Install/update stable Rust, reopen the terminal and rerun `./install.sh`. |
| `multplx: command not found` | Add the installer's printed binary directory to `PATH`, then run `multplx paths`. |
| Existing installation refused | Use `./install.sh --upgrade` for the same full installation; uninstall an old source-mode installation before switching modes. |
| Harness missing or unauthenticated | Install and sign into the selected provider CLI, then retry `multplx chat NAME`. |
| Project unavailable | Check `multplx projects list`; repair a moved checkout as described in the command reference. |
| Upgrade/uninstall says runtime is in use | Stop or reconcile the named owner; do not delete its lock to force replacement. |
| Runtime trouble after setup | Run `multplx doctor` and follow its specific findings. |

## Advanced: prebuilt packages

If a release distributor supplies a platform archive and matching checksum, verify and extract that archive, then run its bundled `bin/mx launcher-install --package /path/to/extracted-package`.
The normal source installation above does this packaging automatically.
The package includes its matching Rust executable inside the runtime assets so helper scripts can run even when a child process receives a filtered environment.
Installed `mx` commands read the installer's root and home records when no explicit `MX_*` path is supplied, including custom homes.
Do not guess archive names or assume a public prebuilt release exists.
