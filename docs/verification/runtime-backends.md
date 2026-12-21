# Runtime backend verification

## Native Mac app

[Multplx for Mac](../mac-app.md) describes the private host and supported user actions.
The [contributor guide](../../CONTRIBUTING.md#native-mac-builds) lists the developer checks.
The app owns its workspace separately from the compatibility CLI.
Treat the following as evidence for specific boundaries.

| Check | What it establishes | What remains outside its scope |
| --- | --- | --- |
| `cargo test --locked -p multplx-host --test native_guidance` | Role inventory, library argument names and types, first-turn context, stale revision and read-only refusal, private catalog and workflow parsing | Provider instruction delivery and automatic workflow execution |
| `cargo test --locked -p multplx-host --test host_transport` | Slow pipe readers, lease contention, truncated input and closed output | Installed background service and real sleep or wake |
| `cargo test --locked -p multplx-host --lib host::delivery::` | Message identity, late sends and restart reconciliation | Provider acceptance or external side effects |
| `cargo test --locked -p multplx-host --lib host::native::` | Partial inventories, changed scope and stale pages | Live tool access and organization policy |
| `cargo test --locked -p multplx-host --test host_shutdown` | Old clients, replaced generations and newly arrived work prevent a stale shutdown | Signed updates and system service registration |
| `cargo test --locked -p multplx-host --lib host::lifecycle::` | Session identity, selected-chat pause, parent transfer, lease recovery and refusal of unresolved work | Live provider continuation |
| `bash crates/multplx-host/tests/host_e2e.sh` | Controlled provider exchanges over private pipes | Live accounts, billing and production provider permissions |
| `./macos/build.sh` followed by `./macos/test-bundle.sh` | Development bundle, local signatures, copied resources and helper integrity | Developer ID distribution, notarization, Finder quarantine and installed service continuity |

For the [Mac recovery tests](../../macos/Tests/MultplxTests/HostRecoveryTests.swift), set `MX_TEST_PRIVATE_HOST` to the absolute path of the current checkout's built `multplx-host` executable.
Run `./macos/test.sh --jobs 2 --force-resolved-versions --filter 'HostRecoveryTests|PipeIsolationTests|ConversationRecoveryTests'`.
The lease test starts two host clients against one temporary workspace.
Scripted peers exercise delayed replies, interrupted connections and wake handling without requiring the Mac to sleep.
The [conversation tests](../../macos/Tests/MultplxTests/ConversationRecoveryTests.swift) check draft continuity in open views and rejection of mismatched assignments.
Verify recovery separately in a running app with a temporary workspace and check for duplicate messages after reconnecting.

At the December 2026 Mac integration checkpoint, the Xcode build passed with Swift 6.4.4.
Seven host unit checks and two shutdown pipe checks passed at `c71f974`.
Five selected lifecycle tests and an incremental Xcode build passed at `49d2ab6`.
The earlier controlled packaging probes used a verification executable in place of the GUI.
The later `c71f974` UI test bundle passed `macos/test-bundle.sh` with the real GUI binary, host and controlled provider fixture.
That check verified copied resources and tamper refusal without starting a provider session.
A test bundle cannot establish the full Finder journey.
The isolated app-updater tests exercise two local generations and conditional shutdown.
The production signing, notarization and Launch Services handoff still require separate verification.
The three focused guidance checks used synthetic assignments and a disposable private catalog.
Any later combined release needs its own checks at the actual candidate revision.

Account verification requires the selected provider build, current account and negotiated model.
The production registry gates Claude and Cursor separately from controlled test adapters.
No protocol fixture verifies a real subscription, cost, permission to redistribute, sustained capacity or work continuing across Quit.
An ad hoc signature cannot establish the protected distribution or authenticated background-service path.

The library checks below record earlier adapter behavior, including private sign-ins and restricted startup flags.
See [current native profiles](../mac-app.md#sharing-a-cli-profile) and [tool access](../mac-app.md#native-integrations-and-shared-tools) for connection and permission details.

### Controlled library checks

Run `bash crates/multplx-host/tests/host_e2e.sh` to include the [library cases](../../crates/multplx-host/tests/host_e2e/controlled/library.rs).
The providers are scripted peers.
The [local MCP server](../../crates/multplx-host/tests/fixtures/library_server.py) is a separate process.
Each origin supplies a skill, a supporting reference and a lookup server.
The [peer](../../crates/multplx-host/examples/host_e2e/library.rs) must read the reference and use its value in an authorized lookup to produce the expected answer.

On macOS the December 19 suite paired each of the three origins with private Codex, Claude Code and Cursor Agent destinations and shared Codex and Claude Code profiles.
The main chat and a delegated researcher each ran before and after host restart.
The server log distinguishes a start or list from a tool call.
Separate cases checked denial, changed and disabled sources, removal, role and project boundaries and read-only access.
On December 19, 2026 all eight focused `controlled::library::` cases passed on macOS.
The five provider and profile combinations produced 60 approved lookups across the three origins and four turns.
These fixtures cannot establish real account access, browser authorization or model selection of an appropriate tool.

### Library checks with signed-out providers

The December 19, 2026 probes used stock Apple silicon CLIs in isolated temporary homes with synthetic skills, hooks and local server commands.
The sandbox denied network access.
These checks exercised the CLI protocols directly.
They did not send model prompts or prove authenticated tool calls, account policy or resume.

- Codex 0.179.0 left server markers untouched during initialization, account, skill, hook and configuration reads.
  `mcpServerStatus/list` started enabled servers even with `toolsAndAuthOnly`.
  A process override disabling one server kept that server idle while another enabled server started.
- Claude Code 2.1.352 in safe mode reported the four library tool names through a synthetic Multplx SDK server in both private and shared profile layouts.
  The personal and project hook and server fixtures remained idle.
  An initial empty SDK inventory can precede discovery.
- [Cursor Agent](cursor-agent-acp.md) ran a personal command during `mcp list`.
  The signed-out ACP checks reached initialization only.

These observations distinguish [local library discovery](../mac-app.md#skills-and-mcp) from querying a running provider or server for its tools.

### Library calls with local model responses

Separate December 19 tests ran signed Apple silicon CLIs against scripted inference responses over loopback.
A test dispatcher exposed the four library tools and handled approvals independently of the Multplx host.
A new process resumed each session.
Codex 0.179.0 passed with direct function calls and code mode.
Claude Code 2.1.352 passed with its SDK MCP server under `--bare --safe-mode`.
Each path read a bundled reference and returned a result from a local stdio server on both turns.
Declined requests produced no matching server call.
These tests used no live account, paid inference, app UI or production approval path.

Both [opt-in Claude adapter tests](../../crates/multplx-host/tests/claude.rs) passed separately on 2.1.352.
The loopback test supplied the account, usage report and model responses.
It verified the reviewer inventory and returned `mx_list_capabilities` results on the first turn and after interruption and resume.
The signed-out probe rejected a stale account and observed a change to the disposable profile even without a prompt.

On Codex 0.174.0, 0.177.4 and 0.179.0, disabling instruction inclusion alone did not prevent explicit skill mentions from expanding.
With per-path skill exclusions, fresh and resumed requests retained the literal fixture mentions without the associated personal or project instructions.
The [opt-in Codex adapter tests](../../crates/multplx-host/tests/codex_local.rs) passed on all three versions with disposable shared and private profiles.
Shared CLI servers stayed idle.
The separately approved native server in the private profile listed tools once per turn.
See the [Codex session adapter](../../crates/multplx-host/src/providers/codex/session.rs) for the inventory and refusal checks.

## CLI and historical results

The sections below describe the CLI and version-specific observations made before the standalone Mac cutover.
Historical test names, tool versions, commands and counts refer to the recorded revisions.
Use the [current lane map](../mx-test-portable-shards.md) and [installation guide](../getting-started.md) for supported paths.
The CLI supports [tmux](../tmux-backend.md) and experimental [cmux](../cmux-backend.md).

## Viz and vplan Rust services

Rust-port Portion 12 verification ran on 2026-08-12 with `mx 0.1.0` on macOS 26.5.2 arm64.
The stable `bin/mx-viz.sh` and `bin/mx-vplan.sh` entry points use the Rust `multplx-services` boundary before lifecycle state access.

```sh
cargo build --workspace --release --locked
cargo test --workspace --locked
cargo clippy --workspace --all-targets --all-features -- -D warnings
cargo llvm-cov --workspace --all-targets \
  --ignore-filename-regex 'herdr_(cleanup|presentation|tools)\.rs' \
  --fail-under-lines 93
MX_RUST_BIN="$PWD/target/release/mx" tests/mx-viz.test.sh
MX_RUST_BIN="$PWD/target/release/mx" tests/mx-vplan.test.sh
bin/mx-test-run.sh --check-coverage
```

The focused Cargo integration suite covered both service lifecycles, route and method boundaries, cache and conditional requests, token and content-type refusal, port exhaustion, stale-record recovery, identity-bound stop, artifact containment, encoded traversal, symlink escape, output and timeout bounds, review round trips, and every atomic publication fault seam.
The workspace coverage gate passed at 93.02 percent lines without excluding the new service code.
The complete portable behavior run passed all 115 selected scripts in 342.743 seconds, with nine declared environment-gated skips and no failure.
The unfiltered 125-script run passed every portable script; its ten real-Herdr scripts could not provision their required isolated Herdr lab on this host and were the only failures.

The in-app browser loaded the Rust dashboard from a foreground release service and rendered the maintainer-to-broker tree, system state, structured backlog, and read-only artifact panel with no console warning or error.
It then loaded the unchanged Portion 12 artifact through the Rust vplan service, observed exactly one injected base and one injected SDK script, rendered the review panel and zero-comment confirm action, and reported no console warning or error.
No confirmation was submitted, so the reviewed artifact was not mutated.

The frozen browser assets retained these SHA-256 digests:

```text
9cfbdce58b58444e3e90bf2325d90f5b0eff7fdc0d96a41f68d61233d6c9ef2c  share/viz/app.css
3ea2a9b8f4aec0c1171c1a4d3833e1d2172583e3bb769d9203b0f94f4d06712e  share/viz/app.js
cd54d12672e19fce1bf4500500f2e8af43bd532027eb459913a7689c0e1a17ea  share/viz/index.html
ca7d639537dd0d650c61151385b045b392aa5ebca3654770c755f21b501d02d5  share/vplan/manifest.json
07fb9c98a9718885cb4b68c29bdfdbd1e96bc6e731f5387cdc70ce8aadd4b2a6  share/vplan/mermaid.min.js
222e335a33a9f8e411277eff5146035f837feee2237d389efeeccf42ad8dfd06  share/vplan/sdk.css
9969d8ebeb2847efe2422d167c8b82898da026f3a9c96b11f464f5ecc7abefe9  share/vplan/sdk.js
c5f91527fda4355a2543393c855b047f0f0f8a0b04c48119dbc93f9c281d72b9  share/vplan/template.html
```

Release-path focused-suite timing used the same release binary and local APFS workspace with all safety checks enabled.
`tests/mx-viz.test.sh` took 3.62 seconds through legacy and 3.14 seconds through Rust, a 13.3 percent reduction.
`tests/mx-vplan.test.sh` took 3.78 seconds through legacy and 2.65 seconds through Rust, a 29.9 percent reduction.
No request, identity, path, token, timeout, publication, or cleanup bound was disabled.

## Recorded-backend state regression

The native release entry points were verified on 2026-09-10 with Rust 1.97.1 on macOS arm64 using isolated homes and fake tmux, Herdr, and cmux transports.
The source copy and fixture temporary directory were siblings, and validation children had actor routing removed.

```sh
target/release/mx test-run --jobs 2 tests/mx-actor-state.test.sh tests/mx-doctor.test.sh tests/mx-launcher.test.sh
```

```text
ok - recorded Herdr/cmux actor-state, doctor and snapshot paths preserve live, absent and unreadable observations
ok - clean fixture reports every check OK and exits zero
ok - native installer honors explicit root and home from a non-repository directory
MX_TEST_SUMMARY total=3 failed=0 skipped_gate=0 duration_ms=44679
```

The state fixtures cover backend selection from metadata, daemon liveness projection, unsupported metadata, missing endpoints, transport failures, and malformed cmux inventories.
The doctor fixture prevents Git discovery from escaping its synthetic non-repository root into the surrounding development checkout.
These deterministic checks do not constitute a new live Herdr or cmux verification; the version-scoped live evidence below remains separate.

Passive observation and replacement cmux surface checks were verified on 2026-09-10 with the same isolated fake transports and Rust 1.97.1:

```sh
target/release/mx test-run --jobs 2 tests/mx-actor-state.test.sh tests/mx-headroom.test.sh
```

```text
MX_TEST_SUMMARY total=2 failed=0 skipped_gate=0 duration_ms=4195
```

The historical fixture rejected server starts and covered stopped-server diagnostics, capture fallback, daemon liveness and snapshot capacity reads.
The cmux fixture replaces the recorded surface and requires actor-state, doctor, and snapshot to resolve the same task workspace.

## tmux

### Confirmed upgrade stopping

Upgrade stopping was verified on 2026-10-09 with tmux 3.7c and Rust 1.97.1 on macOS arm64.

```sh
target/release/mx test-run tests/mx-release-package.test.sh tests/mx-source-install.test.sh
```

The acceptance fixture uses a private tmux socket, empty configuration and inert processes, without operational homes or user sessions.
It verifies one aggregated confirmation, No and EOF preservation, exact window stopping, recycled-label identity refusal, failed-stop refusal, child stale-launch reconciliation and receipt-only retired executions.
Original metadata, launch history, home leases, dirty files and an unrelated sentinel window survive.
Real process probes also verify registered-primary stopping and exact launch-reservation reconciliation while retaining connection history.
The tmux proof uses printable field separators because `LC_ALL=C` converts control separators to underscores.

The earlier installer suite also used a response-shaped Herdr mock to verify stable terminal identity, `pane process-info` shell ownership, private execution-home scope and allocation-null research records.
That fixture is historical and does not establish current stop support.

### Rust Portion 04 shadow-period evidence

The Rust shadow adapter was verified on 2026-08-11 with tmux 3.7b on macOS 26.5.2 arm64.
Legacy remained the default during this verification.
The native path is selected once per command and uses no fallback after backend execution begins.

```sh
cargo test --locked -p multplx-backend -p multplx-cli
MX_RUST_BIN="$PWD/target/release/mx" tests/mx-backend.test.sh
MX_RUST_BIN="$PWD/target/release/mx" tests/mx-backend-tmux-smoke.test.sh
MX_RUST_BIN="$PWD/target/release/mx" tests/mx-actor-state.test.sh
MX_RUST_BIN="$PWD/target/release/mx" tests/mx-composer-ghost.test.sh
MX_RUST_BIN="$PWD/target/release/mx" tests/mx-tmux-submit-busy.test.sh
MX_RUST_BIN="$PWD/target/release/mx" tests/mx-daemon-liveness.test.sh
```

The real tmux smoke created a stable window id, pinned its name, verified target readiness and the requested current path, sent literal and submitted text, captured bounded history, resolved a bare name from exact inventory, killed the task window, and classified its absence authoritatively.
The differential Rust test exercised every hidden facade command against an argument-recording fake and compared exact `mx-peek.sh` and `mx-actor-state.sh` status, stdout, stderr, and tmux argument observations with legacy.
The timeout test spawned a descendant process and verified that the bounded runner killed the owned process group without leaving the descendant alive.
The Linux portable-serial CI lane now repeats the same focused suite against the production Rust tmux implementation.

Release-path timing used the same local APFS workspace, one real tmux session, one task metadata fixture, 100 warm interleaved iterations per implementation, Perl `Time::HiRes`, and nearest-rank p95.

| Command | Legacy median | Rust median | Legacy p95 | Rust p95 |
| --- | ---: | ---: | ---: | ---: |
| `mx-peek.sh perf 4` | 35.039 ms | 35.541 ms | 38.813 ms | 37.792 ms |
| `mx-actor-state.sh perf` | 44.972 ms | 31.359 ms | 47.089 ms | 32.297 ms |

The Rust release path improved p95 for both commands and improved actor-state median by 13.613 ms.
Peek median added 0.502 ms, or 1.4 percent, while its p95 improved by 1.021 ms; that startup-scale tradeoff retains typed selector validation, bounded output, process-group cleanup, and no-fallback execution.
No safety bound was disabled for the comparison.

Foreground-process behavior was verified on 2026-07-07 with tmux 3.6a on macOS.

```sh
tmux new-session -d -s fmtest -n testwin
tmux display-message -p -t fmtest:testwin '#{pane_current_command}'
tmux send-keys -t fmtest:testwin 'sleep 30' Enter
tmux display-message -p -t fmtest:testwin '#{pane_current_command}'
tmux send-keys -t fmtest:testwin C-c
tmux display-message -p -t fmtest:testwin '#{pane_current_command}'
```

Observed output:

```text
zsh
sleep
zsh
```

A persistent parent shell waiting for a child remained reported as the parent process, while a shell that directly execed a simple command changed identity with the process itself.
Claude and Codex were observed under their own process names.
Pi remained a generic `node` process and is intentionally inconclusive.

The busy-queue behavior and the tmux fallback are pinned by:

```sh
tests/mx-tmux-submit-busy.test.sh
```

Expected matrix: pending plus busy is accepted as queued; pending plus idle remains pending; a cleared composer succeeds in either state.

## Retired backend evidence

Herdr support, installer, lab, automatic detection and dedicated test lane were retired together.
An existing record from that backend confers no authority to attach, send, retry, stop or delete through another backend.
Preserve the original work and reconcile ownership before replacing the execution.
The implementation history retains the original versions, probes and incident evidence in the pre-retirement tree at `49d2ab6` under `docs/herdr-backend.md` and this page.
The [managed-workload record](../../debug/work-mac-startup/results/2026-12-01-direct-provider-launch.md) documents the earlier Codex terminal experiment.
It establishes neither private-host support nor current throughput.

## cmux

### Rust Portion 06 default adapter

The cmux fake-CLI contract was reverified on 2026-08-11 against both implementations during the bounded shadow period.
The suite covered the 0.64 minimum, missing and stale clients, fresh password reads, authentication classification, no-launch auth refusals, scoped identity, collision refusal, stale-target recovery, marker-delimited cwd, bounded capture, composer and submit behavior, window membership, last-workspace cleanup, best-effort kill, and home-filtered inventory.

```sh
cargo build --workspace --release --locked
target/release/mx test-run tests/mx-backend-cmux.test.sh
target/release/mx test-run tests/mx-backend-cmux-smoke.test.sh
```

The deterministic suite passed under both implementations.
The real smoke explicitly reported `skip: cmux CLI not found on PATH or at the bundle path` in this verification environment, so Portion 06 makes no new live-cmux claim and retains the earlier version-scoped live evidence below.
The Rust-default cross-backend run also passed the real tmux contract; the local real-Herdr autodetect smoke stopped at its pre-existing default-session isolation tripwire, while the completed Portion 05 required Herdr family above remains the active Rust evidence.

The current compatibility floor is cmux 0.64, and the active live evidence uses 0.64.17 build 97 on macOS aarch64.
Real tests use only exact `mx-test-` workspaces guarded by `tests/cmux-test-safety.sh` and never quit or relaunch the maintainer's app.

```sh
cmux version
cmux ping
```

Observed version:

```text
cmux 0.64.17 (97) [9ed29d81a]
```

Source and live checks established the five control modes:

- `off` starts no listener.
- `cmuxOnly` rejects an external Multplx process by ancestry.
- `automation` uses an owner-only 0600 socket with no handshake.
- `password` uses the same 0600 socket plus `auth <password>`.
- `allowAll` uses a 0666 socket with no authentication.

The live default rejection was `Access denied - only processes started inside cmux can connect`.
The live password challenge was `Authentication required - send auth <password> first`.
The app configuration writer did not retain a hand-added socket password, which is why the operator guide requires Settings and a local Multplx password source.

Current active CLI findings:

| Guarantee | Command shape | Result |
| --- | --- | --- |
| Create | `new-workspace --name <title> --cwd <dir> --focus false --id-format uuids` | Created one workspace with one surface without focusing it. |
| Fresh readiness | `list-panes --workspace <id> --json --id-format uuids` | Found a brand-new surface before content existed. |
| Fresh read counterexample | `read-screen` before any write | Returned `internal_error: Failed to read terminal text`. |
| Literal send | `send --workspace <id> --surface <id> -- <text>` | Left text unsubmitted. |
| Keys | `send-key ... enter|escape|ctrl-c` | All shared key operations worked. |
| Nested cwd | `current_directory` plus foreground subshell | Structured cwd froze; the marker-delimited `pwd` probe found the live cwd. |
| Last surface | `close-surface` on the only surface | Refused with `invalid_state: Cannot close the last surface`. |
| Last workspace | `close-workspace` on the only workspace in a window | Printed success but left the workspace present. |

The last-workspace workaround was reverified on 2026-07-10 in Automation mode.
After creating one unfocused unnamed sibling in the same window, `close-workspace` removed the exact task workspace and left only cmux's default sibling.
A selected non-last workspace closed directly, proving that window cardinality rather than selection is the trigger.

Source inspection confirmed each workspace constructor creates a new UUID with no restored-id input.
Recovery therefore remains title-based.
The bundled Claude wrapper was observed stripping `CMUX_*` variables on its failed socket-probe path while retaining the app bundle id, supporting the macOS-only bundle-id and ancestry fallbacks.

```sh
tests/mx-backend-cmux.test.sh
tests/mx-backend-cmux-smoke.test.sh
```

The real smoke proves socket access, fresh readiness, current-path probing, send and keys, bounded capture, title identity, and guarded exact cleanup.

## Harness and dispatch cutover

The Rust-default harness launch and dispatch layer was verified on 2026-08-11.
Codex and Cursor were present and executed their real version commands through the validated child-root launcher during the shadow-period comparison.
Claude and Pi were not installed in this verification environment, so their new empirical launch checks are explicitly blocked here rather than inferred; the retained adapter evidence in `harness-adapters` remains the version-scoped source for those two adapters.

```sh
MX_LAUNCHER_LIVE_E2E=1 tests/mx-launcher-live-e2e.test.sh
tests/mx-launcher.test.sh
tests/mx-headroom.test.sh
tests/mx-dispatch-queue.test.sh
```

Observed real versions:

```text
codex-cli 0.147.0-alpha.6.5
Cursor CLI 2026.08.04-aaa8809
Treehouse v2.0.1 with get --lease (historical pre-Phase-03 measurement)
Claude unavailable
Pi unavailable
```

The focused contracts covered environment-first and bounded-ancestry detection, actor and daemon fallback tokens, literal launcher argv and environment, child-only cwd, lock refusal, recursive-shim refusal, Cursor sandbox refusal, malformed candidate refusal, candidate deduplication independent of array order, configured global and per-harness budgets, queue contention, FIFO, at-limit persistence, cancellation, failed-launch recovery, private record modes, and ignored unpublished temporary records.
The pinned Treehouse Rust module additionally exercised the four supported platform assets, wrong-platform refusal, exact checksum acceptance and mismatch, stale-version refusal, missing-lease refusal, and the installed real `v2.0.1` lease surface.

The historical portable run excluded the separate backend lane and used the Rust release binary with the Plan 06 defaults.

Observed summary:

```text
MX_TEST_SUMMARY total=115 failed=0 skipped_gate=9 duration_ms=340048
```

The nine declared skips were optional live-tool or opt-in harness gates.
The separate ten-test real-Herdr family was attempted without mutation and stopped at its system-state tripwire because the host did not have exactly one running default session.
That result describes the test environment at the time.

Release-path timing used 100 warm interleaved iterations with deterministic inputs on the same local checkout.

| Command | Legacy median | Rust median | Legacy p95 | Rust p95 |
| --- | ---: | ---: | ---: | ---: |
| `mx-harness.sh actor` | 11.411 ms | 13.031 ms | 14.202 ms | 15.865 ms |
| `mx-headroom.sh --json` | 24.942 ms | 11.522 ms | 29.773 ms | 14.454 ms |

Harness resolution adds 1.620 ms median and 1.663 ms p95 for typed parsing and process startup.
Headroom improves median by 13.420 ms and p95 by 15.319 ms while adding locked queue mutation and strict malformed-profile refusal.

## Codex App host tools

A reusable Desktop host-tool smoke ran on 2026-07-06 against Codex Desktop bundle version 26.623.101652, build 4674, bundle id `com.openai.codex`.
Local paths and task-specific ids are intentionally not retained here.

The host-tool sequence was:

1. list a saved project;
2. create a Desktop-owned worktree thread;
3. recover and read the thread while active and after completion;
4. verify the thread appended a Multplx status line and wrote its report;
5. send a follow-up to the same thread;
6. read the completed follow-up;
7. archive the exact thread;
8. read the archived transcript with state `notLoaded`.

Observed guarantee: a Desktop-owned thread can write Multplx lifecycle files when the prompt provides an authorized absolute path, and create, send, read, and archive work at the Desktop host-tool layer.
The missing guarantee remains a supported shell-callable bridge that lets Multplx perform those operations against the same visible Desktop endpoint.
App-server partial methods and raw socket experiments do not satisfy that bridge contract.

## Lean Phase 03 supersession

The installer and external worktree dependency described in earlier measurements above are retired.
The [Phase 03 implementation evidence](../../plans/lean_redesign/phase03-implementation.md) records replacement checks and their current validation status.

## Historical backend selection

The October 2026 nested-terminal trials used a backend that has since been removed.
Their original results remain in this page's history at `49d2ab6`.
For present behavior use [CLI runtime selection](../configuration.md#runtime-backend-configbackend--mx_backend).

## Codex shared hook consent verification - 2026-10-08

Real Codex CLI `0.160.1` was exercised through an isolated temporary `CODEX_HOME`, synthetic API credential and temporary runtime copies; no model request, user session, private operational home or global installation was used.
The primary launch argument capture came from the real Rust `launch-harness` command with a synthetic provider executable.
The actual native Codex startup UI then displayed four new shared hooks and persisted approval through its native review flow.
Native `hooks/list` reported the same four session-flag keys and hashes as trusted at the primary directory and two different worker directories.
A second native TUI reached the worker directory's idle composer without shared-hook review.
These observations establish native trust reuse, not worker assignment acceptance, model execution or backend readiness.

Disabling PreToolUse through native `/hooks` remained disabled at all three directories.
An unrelated hook file in a separately native-trusted fixture project retained its own untrusted project-source hook; the worker TUI asked to review exactly that one new hook, and it was left unapproved.
Changing the owned observer script bytes changed every shared native hash to modified; changing the selected hook executable bytes did the same.
Restoring the original bundle restored trusted status and preserved the native disabled choice.
No trust-store writes, hook-trust bypass flags, fabricated managed policy or automatic product consent were added.
All owned test TUI and app-server processes were stopped.

Deterministic Rust fixtures separately verify exact primary/worker hook argument equality for byte-identical public `multplx` and packaged `mx` executable copies without inherited routing variables, genuine override separation, script/executable fingerprint invalidation, CLI override collision diagnostics, and one observer/merge invocation per event when owned project and CLI sources coexist.
The tracked primary idle and session-start handlers continue through their existing primary-scope predicate: ordinary task workers are excluded, while marked standing homes retain their own supervision.
The exact-argument worker fixture uses a synthetic cmux endpoint and inert readiness adapter; the launcher terminal suite uses a real isolated tmux server with a synthetic provider.
Neither fixture claims a paid worker turn or provider authentication.

Claude and Pi executables were unavailable for this verification, so their adapter flags and extension loading were not changed; launch/setup diagnostics preserve their native project or extension consent and foreground readiness fallback.
Installed Cursor `2026.10.01-e373342` help/source confirmed that its existing worker `--trust` is broader persistent workspace permission; it was not expanded to primary launches, and no new authenticated Cursor trial is claimed.
Historical worker hook files, fresh Multplx worktree project hooks and unrelated user hooks retain independent native review; shared CLI approval does not transfer those approvals.

### Packaged Codex hook identity on 0.174.0

The six actual session-flag definitions from an installed macOS root were listed by an isolated Codex CLI 0.174.0 app-server.
Their native hashes matched all six saved approvals after review, with the original user configuration read only.
The earlier bundle inserted the whole multicall executable's SHA-256 into every hook definition, so even an unrelated executable rebuild changed all six native hashes at once.

The revised runtime generated matching definitions from the public launcher and packaged executable through the real launch owner, with an inert provider-command capture.
In separate temporary Codex homes, the native terminal opened its six-hook review, accepted the fixture hooks through its ordinary UI and reached the idle composer.
Two optimized binaries differing in startup digest code had different executable SHA-256 values and identical six-hook definitions.
The rebuilt version reached the idle composer under the original fixture approvals, and `hooks/list` confirmed trusted entries in two distinct working directories.
Changing a deployed observer adapter changed all six native hashes and the terminal reopened its startup review.
The changed bundle was left unapproved.
The compiled build script kept its identity after an isolated edit to startup digest source and changed it after edits to the Codex idle handler and shared supervision sources.
Rust fixtures verify that an updated covered Rust source identity changes the bundle and that a different selected executable retains byte-based invalidation.
The tests used synthetic credentials and made no model request or write to the user's provider configuration.

Hosted macOS CI exposed an acknowledgement/deadline fixture race: its 20 ms total window could expire before the asynchronous test server acknowledgement was scheduled, correctly producing an acknowledgement timeout instead of the intended post-ack clean end.
The post-ack fixture now advances a private test clock only after the real socket acknowledgement is parsed and emitted, and holds the server socket through a channel until the deadline result is asserted.
Public transport callers continue to use the real monotonic clock with unchanged acknowledgement and overall deadlines.
Separate tests retain the real 20 ms missing-ack timeout and real 20 ms clean frame deadline without peer close or cancellation; no assertion or production timeout was relaxed.

## Parent relay continuity and Codex queue cancellation - 2026-10-15

The retained links completion discrepancy was reproduced in a fresh deterministic fixture before changing runtime behavior.
A bounded relay snapshot can deliver a same-home outbox into a newly created inbox without consuming that new inbox in the same pass.
The canonical report independently publishes its wake before relay consumption.
After the model acknowledges that wake and the final assignment becomes completed, the old supervision predicate stopped requiring a watcher because it did not include retained parent inbox/outbox entries.
The original links health projection records this exact intermediate state: one pending inbox, no pending outbox, and no relay error at the last observation.
The shared predicate now keeps the owning background relay eligible for retained channel entries, including malformed or unreadable entries; it neither validates their contents nor consumes another home's queue.
The normal watcher cadence remains unchanged.
A separate same-state worker/coordinator fixture exposed an outbox receipt collision across relay hops; forwarded hops now use distinct bounded derived names while preserving the original message identity.
Deterministic coverage includes root and coordinator ordering, restarted observation after disposition/acknowledgement, no regenerated acknowledged root wake, retained invalid queues, and existing crash/retry and frozen-route tests.

Installed Codex `0.162.1` exposes `thread/queue/delete` through its experimental app-server protocol even though `codex queue --help` exposes only enqueue.
Fresh isolated native control-socket probes confirmed that the submission UUID returned by `codex queue` identifies the same item returned by `thread/queue/list`.
An exact delete returned `deleted: true`, a repeated delete returned `deleted: false`, and an unprivileged connection without `experimentalApi` was rejected while the item remained queued.
A further native probe completed the first local mocked model response and observed the queued input start a second native turn; deletion then returned false and did not interrupt that turn.
These probes use the real installed CLI and queue, with a local synthetic Responses server and disposable provider homes; they do not qualify authenticated provider inference or a paid Herdr workload.
The raw native API evidence is retained in `/tmp/multplx-parent-delivery-evidence/native-control-delete-permission.json` and `/tmp/multplx-parent-delivery-evidence/native-already-started-queue.json`.

The bridge now retains the exact native submission UUID beside its submitted wake group.
Once that group's canonical wakes are acknowledged, it cancels only that thread's exact queued submission before allowing another group.
The same-home native control exchange uses the installed executable's `app-server proxy`, a standard WebSocket client, an initialized canonical `codexHome` check, bounded frames/messages, and a new three-second total local exchange deadline.
The proxy forwards raw socket bytes and requires the WebSocket handshake; it does not translate newline JSON into WebSocket messages.
Cancellation failure preserves the native receipt and durable wake state for explicit recovery, while ambiguous enqueue acceptance still retains its existing uncertainty journal.
When replacing an ended owner, the binding owner reconciles only the prior validated native item before writing the new target; a failed cancellation preserves the prior binding and canonical wake for retry.
Successful identity mismatch or a strict kernel no-process result establishes the ended lifetime; observation errors, permission errors, or a live prior identity cannot authorize deletion.
A no-follow bounded receipt read rejects malformed, symlinked, oversized, or foreign cancellation authority.
Older output that does not expose an exact submission UUID retains the existing coalescing behavior without attempting cancellation.
An input already started as a native turn can still incur an empty handling turn; the bridge does not interrupt it or fabricate acknowledgement.

The changed production bridge was separately exercised against the real native control socket with a local mocked model and an instrumented fixture owner.
Actual `mx wake claim`, disposition, and acknowledgement caused the bridge to remove a staged native input before another model request.
A second case allowed the input to start first, then confirmed receipt reconciliation without interrupting the active local model request.
The evidence retains exact native item IDs, canonical event IDs, command results, protocol responses and owner identity at `/private/tmp/mx-qproof-ARwkQ0/proof.json`; the original driver is `/tmp/multplx-parent-delivery-evidence/codex.js`.
No private operational state, historical lab queue, provider credentials, or global runtime was changed.
Native notification text now labels its sequence/revision keys as internal and directs callers to `mx wake list --unfinished` for stable `event_id` arguments, preserving the legacy drain row format.

## Retired Mac frontend evidence

The December 9–13, 2026 frontend trials inspected a launcher-owned Codex server, provider consoles, Pi controls and terminal-specific transcript handling.
The old frontend used different provider profiles, startup and delivery mechanisms.
Those observations do not qualify the new app for provider access, permission routing, terminal-based controls or recovery.
Historical methods, fixture names, local MCP probes and limitations remain in the pre-cutover version of this record at `49d2ab6`.
Use the [native checks](#native-mac-app) above for the replacement.
