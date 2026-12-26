# Cursor Agent in the native host

The native host uses the Cursor Agent CLI on Apple silicon.
See [Packages and sign-in](../mac-app.md#packages-and-sign-in) for current compatibility and installation options.

The December 14, 2026 checks used a static review of **Cursor Agent 2026.10.01-e373342** and synthetic peers.
Those checks made no login, account inspection or inference request against a real provider.

On December 18, 2026, the [2026.12.15-99da7c2 release](https://downloads.cursor.com/lab/2026.12.15-99da7c2/darwin/arm64/agent-cli-package.tar.gz) ran offline with a temporary home and file credential store.
`status --format json` reported an unauthenticated user.
With `--sandbox enabled acp`, the `initialize` response advertised protocol version 1 and `cursor_login`.
On December 19, the same version initialized with a disposable signed-out profile and rejected both `session/new` and `session/load` with code `-32000` before the test MCP command ran.
In a separate check, `mcp list` did run a personal server command.
The [Cursor inventory](../../crates/multplx-host/src/providers/cursor/agent/inventory.rs) checks local names without running `mcp list`.
Other providers can start servers during [discovery](../mac-app.md#skills-and-mcp).
Live subscription access and production tool discovery remain unverified.

## Native login and credential safety

Only an explicit connection can start the Cursor CLI browser login.
The host checks the CLI's status again before starting ACP.
Missing account metadata blocks identity verification without initiating sign-in.
Disconnect leaves the CLI login and history in place.
See [costs and limits](../mac-app.md#costs-and-limits) for the separate Cursor spending decision.

The [2026.10.01-e373342 release archive](https://downloads.cursor.com/lab/2026.10.01-e373342/darwin/arm64/agent-cli-package.tar.gz) has SHA-256 `629e51de43a0b7fb3b86f5ebc7e579f7df7df941b39f29e82945cde750145afc`.
The executable names `agent` and `cursor-agent` can point to the same installation.
The package identity matters because newer CLIs may use the same names.

The [runtime marker check](../../crates/multplx-host/src/providers/registry/package/runtime.rs) handles Cursor's temporary `.running/<pid>` files separately from the verified package contents.
Only the package root can contain this marker directory.
The check requires safe permissions, current-user ownership and regular files with one link and a positive decimal process ID as the name.
It accepts an empty file, the initial `executableName|` or a populated `executableName|processStartTime` with a C-locale process start time.
Each read is capped at 512 bytes plus an overflow check.
The host opens the file relative to the checked directory without following links and rechecks a replacement if the opened file was unlinked.
A marker can outlive its process and grants no authority.
Run `cargo test --locked -p multplx-host --lib cursor_` for the [concurrent package checks](../../crates/multplx-host/src/providers/registry/package/disk/linked/tests.rs), including invalid markers, changed scripts and redirected aliases.

On December 25, 2026, the signed December 15 public package passed the pinned package tree check and ran `--version` with a disposable home, file credential store and network access denied.
The observed marker contained `node|`, had mode 0644 and a single link, and disappeared at exit.
The sandbox prevented the bundled code from invoking the system `ps` for its second write.
The [controlled host test](../../crates/multplx-host/tests/host_e2e/controlled/workflow.rs) exercises two concurrent workers with populated markers and a synthetic model.

On December 20, 2026, both 2026.10.01-e373342 and the SHA-256 verified 2026.12.15-99da7c2 download ran on macOS with network access denied.
Each run used a disposable HOME, an isolated CURSOR_CONFIG_DIR and the file credential store.
With an empty profile and with a synthetic API key alone, `status --format json` returned the same `unauthenticated` result.
With a synthetic access token alone, it returned `partially-authenticated` and reported no refresh token.
Starting `--sandbox enabled acp` with the synthetic API key and sending only `initialize` deleted that profile’s dummy authentication file on both versions.
The response offered only `cursor_login`.
A status check therefore cannot establish that starting ACP will preserve an existing external login.
These checks used no real accounts, browser authentication, model calls or tools.

- In this release, `3351.index.js` runs the CLI login check at ACP startup, even before the client sends `authenticate`.
  The login check in `index.js` can clear saved authentication when an API key is present.
- The supported `status --format json` and `about --format json` commands in `8657.index.js` and `1390.index.js` omit the credential source.
  Neither can rule out that mutation.
- In 2026.12.15-99da7c2, `6661.index.js` still checks login at startup and `index.js` can still clear authentication.
  The status command in `3023.index.js` omits the credential source.

Offline comparisons with synthetic OAuth token pairs left the file unchanged on both releases.
A mixed store containing an API key and a pair was cleared on 2026.10.01-e373342.
A successful OAuth status is insufficient evidence of safety.

The [credential check](../../crates/multplx-host/src/providers/cursor/agent/credentials.rs) runs before each native status, login and ACP launch.
It checks Keychain metadata without requesting a password or uses file type queries against the selected file store.
A stored API key or uncertain result blocks the launch.
Cursor owns the credentials.
These checks cannot prevent concurrent external changes to the store.
A different vendor's CLI reached through an `agent` alias cannot establish a Cursor login.

## Verification and recovery

1. The driver verifies the profile directory, user and optional team.
   It rechecks identity before starting or loading a session.
   Restore the original account after a change and review spending approval before resuming.
2. The authenticated Cursor extension `cursor/list_available_models` returns the catalog.
   Setup opens no conversation and sends no prompt.
   Before work, the adapter verifies the [negotiated mode, model and requested effort](https://agentclientprotocol.com/protocol/v1/session-config-options).
   Auto may be selected if offered.
   A missing named model never falls back to Auto.
3. Each process runs at most one prompt.
   On restart, `session/list` checks the exact session ID and checkout before [loading the session](https://agentclientprotocol.com/protocol/v1/session-setup).
   History replay cannot generate fresh actions.
   Missing or ambiguous matches block recovery.
   A no-turn check cannot change the saved model or mode.
4. Full access can disable the CLI sandbox.
   Restricted sessions use the sandbox and read-only assignments request Ask mode.
   Native hooks and settings remain subject to provider policy.
   An explicit [workspace trust decision](../mac-app.md#session-permissions) can authorize `--trust` for the reviewed directory.
   The CLI can persist trust across accounts and apply it to descendants and similarly normalized folder paths.
   This flag does not provide blanket tool approval.
5. Main and worker assignments use the host's role-scoped MCP bridge.
   Cursor task notices are progress observations only.
   A Cursor question becomes a durable `mx_ask` when that action is available.
   The immediate response reports deferral.
   The human answer arrives through the host in a later turn and does not approve a tool.
6. An [ACP prompt](https://agentclientprotocol.com/protocol/v1/prompt-turn) is correlated by private pipe, session and RPC ID.
   The adapter binds approvals to one pending request.
   Interrupt requests must identify the active turn.
   Replacement work waits for the cancelled prompt, tool settlement and execution cleanup.
   Uncertain completion blocks automatic replay.

Run the focused offline checks with `CARGO_BUILD_JOBS=2 cargo test --offline --locked -p multplx-host --test cursor --test cursor_agent --test cursor_stdio`.
The synthetic stdio peer verifies isolated process settings, a single guided login, identity rechecking, exact resume across process restarts, permission denial, interruption, clean shutdown and a changed-user refusal.
It never calls the vendor.
