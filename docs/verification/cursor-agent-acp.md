# Cursor Agent in the native host

The native host uses the Cursor Agent CLI on Apple silicon.
See [Packages and sign-in](../mac-app.md#packages-and-sign-in) for current compatibility and download options.

The December 14, 2026 checks used a static review of **Cursor Agent 2026.10.01-e373342** and synthetic peers.
Those checks made no login, account inspection or inference request against a real provider.

On December 18, 2026, the [2026.12.15-99da7c2 release](https://downloads.cursor.com/lab/2026.12.15-99da7c2/darwin/arm64/agent-cli-package.tar.gz) ran offline with a temporary home and file credential store.
`status --format json` reported an unauthenticated user.
With `--sandbox enabled acp`, the `initialize` response advertised protocol version 1 and `cursor_login`.
On December 19, the same version initialized with a disposable signed-out profile and rejected both `session/new` and `session/load` with code `-32000` before the test MCP command ran.
In a separate check, `mcp list` did run a personal server command.
Use [local library discovery](../mac-app.md#skills-and-mcp) to inspect definitions without starting a server.
Live subscription access and production tool discovery remain unverified.

## Choosing a connection

Choose **Continue with Cursor** to reuse a workspace login.
If the profile is signed out or has an access token without a refresh token, the explicit connection can open Cursor’s browser sign-in once.
A failed status check or missing user details cannot start a browser login.
Cursor manages and can refresh this login and save preferences and conversation history in its own persistent app profile.
Later executions reuse the profile.
Disconnecting removes the Multplx connection and leaves the vendor login and history in place.
Cancelling an in-progress login stops the local execution.
This ACP version cannot confirm cancellation in the browser.

Do not assume that signing in or seeing a model establishes included usage.
Cursor may charge for work.
The host must require explicit approval of possible charges for the verified account and source before dispatch.
Keep dispatch blocked when policy requires guaranteed no-charge operation.
The adapter supplies no usage allowance, account plan, or spending-cap receipt.

### Why the external login is unavailable

The [2026.10.01-e373342 release archive](https://downloads.cursor.com/lab/2026.10.01-e373342/darwin/arm64/agent-cli-package.tar.gz) has SHA-256 `629e51de43a0b7fb3b86f5ebc7e579f7df7df941b39f29e82945cde750145afc`.
The executable names `agent` and `cursor-agent` can point to the same installation.
The package identity matters because newer CLIs may use the same names.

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
  The adapter refuses borrowed profiles before launching a child and never reads their credential stores.
- The private process uses the package's Node entrypoint with an isolated HOME, CURSOR_CONFIG_DIR, and file credential store.
  It receives no inherited API keys or auth tokens.
  Cursor writes its own credential files.
  A display label derives from a masked email only.
- Discovery can follow an `agent` alias to a `cursor-agent` installation, but the alias alone cannot establish the package identity.
  The alternative SDK uses a different authentication contract, so its login cannot establish the required Cursor identity.
  A unified 2.x cached-token probe cannot qualify a Cursor account.
  The adapter never switches to SDK billing, API keys or cloud execution on failure.

## Verification and recovery

1. The guarded driver checks `status --format json` before every launch and again after successful explicit `cursor_login`.
   It requires a verified user identifier.
   The account binding includes the private profile path, user ID and optional team ID.
   Partial authentication, missing user details and an unexpected binding block work.
   An identity failure during a turn revokes plan approval and requires verification of the original account.
   If the login expired, disconnect and reconnect with the original account and team.
   A new approval is required before dispatch.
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
4. The CLI runs with its sandbox enabled.
   Read-only assignments require Ask mode.
   Workspace edits use Agent mode under host control.
   The adapter accepts empty native hook and MCP maps and rejects known ambient project hook, plugin and MCP launch sources.
   It sends no blanket trust or automatic approval option.
   This check does not constitute an independent OS sandbox.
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
