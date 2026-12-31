# Global launcher verification

This maintained record holds current empirical evidence for the global bootstrap, activated shell, and primary-harness launch path.
`multplx --help` and `multplx launcher-install --help` expose the command grammar and exit statuses owned by `multplx-cli::launcher`.
The public `bin/mx-launcher.sh` and `bin/mx-launcher-install.sh` filenames are transport-only adapters.
The Rust launcher owns verified binary publication, root and home records, update, rollback recovery, and uninstall.

## Managed Codex owner

The isolated macOS probe used installed Codex CLI 0.174.0, a disposable launcher package and Codex home, and a local synthetic Responses model.
It exercised fresh native startup, native hook trust refusal, live-owner refusal, exclusive Chat and Console routing, startup approval replay, a subsequent declined approval, and exact thread and workspace validation.
The startup shell approval remained pending before the Chat-equivalent client connected and the startup digest ran after explicit acceptance.
Declining the later tool request left the proposed file absent.
Closing the terminal frontend preserved the managed owner and conversation.
A separate embedded terminal exited, the launcher adopted its exact saved thread with a new owner and socket, and the existing wake bridge delivered one pending Multplx wake.
The synthetic model issued the normal durable disposition and acknowledgement and the test found no duplicate turn or unsettled receipt after idle stop.

```sh
cargo build --release --workspace --locked
node tests/fixtures/codex-managed-owner-live.mjs "$PWD" "$(command -v codex)"
node tests/fixtures/codex-managed-owner-live.mjs "$PWD" "$(command -v codex)" "$PWD/target/release/mx" --source-upgrade
cargo test --locked -p multplx-cli --test codex_managed_runtime
```

The instrumented Rust test uses an isolated Unix app-server fixture to cover startup failures, cold starts and resumes that exceed the ordinary control-call timeout, paginated loaded-thread verification, the frontend lease, exact socket queue delivery and cancellation, and denial of idle stop while a wake receipt remains outstanding. Each cold launch has one bounded response window while Codex opens the live thread. Unrelated notifications, late replies, and provider requests do not satisfy a control call.
The real CLI probe uses a simulated model, a disposable Codex home, and a local provider with no login requirement.
The source upgrade variant moves the contract, skills and Codex settings in a temporary checkout.
It resumes the original thread after the move, changes a hook and confirms that no model request leaves while native review is pending.
After approval in the disposable profile it resumes the same thread again and starts a fresh one.
At each step it checks that the simulated model receives the operating contract and excludes contributor guidance.
The former Swift launcher probe covered a retired frontend.
See the [private-host verification record](runtime-backends.md#native-mac-app) for Mac app coverage.

## Coverage measurement toolchain

The measurement job uses Rust 1.99.1 with its matching LLVM tools and `cargo-llvm-cov` 0.8.7; product build, test, lint and release jobs continue to test latest stable Rust.
The 93 percent floor, file exclusions, test selection and timeout remain unchanged.

[PR #83's original coverage job](https://github.com/KashyapTan/Multplx/actions/runs/44680801514/job/136103549784) passed with 83,150 of 89,258 measured lines covered (93.16 percent).
That job did not print its compiler version.
Its runner image was `20261111.82.6`; the [Ubuntu product job on the same image](https://github.com/KashyapTan/Multplx/actions/runs/44680801514/job/136103550250) explicitly logged upgrading the preinstalled Rust 1.99.1 to 1.100.0, while the coverage job only added a component to the preinstalled toolchain.
The historical coverage compiler is therefore inferred from the runner image and command sequence, rather than directly logged by the coverage job.

[The subsequent coverage job at `35c07c4`](https://github.com/KashyapTan/Multplx/actions/runs/45081550974/job/137390614234) ran on image `20261116.202.1` and recorded Rust 1.100.0 with LLVM 23.1.5 in its preserved failure manifest.
All its tests passed, but it measured 81,154 of 87,903 lines covered (92.32 percent), below the unchanged floor.
Mapped regions also changed globally from 152,989 to 102,546, including unchanged source modules, so the two measurements do not use the same coverage mapping.
The [failure artifact](https://github.com/KashyapTan/Multplx/actions/runs/45081550974/artifacts/14778725485) retains the profiles, tool versions and exported coverage; that measured result remains part of the evidence.

The measurement follow-up preserves the measured product source and behavior test selection at `35c07c4`.
The runner also retains `RUSTUP_TOOLCHAIN` when coverage is active so recursive fixture builds use the selected measurement compiler; ordinary runs still discard that ambient selector.
Its result is retained with the current checks on [PR #83](https://github.com/KashyapTan/Multplx/pull/83).
The coverage job now installs and logs its explicit measurement toolchain instead of inheriting the runner image's moving default.

## Terminal workspace rendering repair

The previous workspace used `stty raw` and printed a newline-delimited full screen every 100 ms into the shell's main screen buffer.
Raw-mode line feeds did not return to column zero, and the final line feed scrolled the screen; repeated clears did not prevent scrollback growth or text overflow.
It also left a detached stdin-reading thread alive when handing control to chat.

The replacement uses Ratatui with Crossterm, an alternate screen, bounded widgets and differential drawing.
One event loop handles keyboard, mouse and resize events, and terminal cleanup runs before returning a launcher action.
The canonical project/task projections, durable task intake and chat connection owner remain unchanged.
The noninteractive `multplx workspace --plain` path remains available.

Validation on macOS, based on `2f57d21` plus the local terminal repair:

- `cargo build --release --workspace --locked`: passed.
- `cargo test --locked -p multplx-cli workspace_tui::tests`: 16 passed, no failures.
- `cargo fmt --all -- --check`: passed.
- `cargo clippy --locked --workspace --all-targets --all-features -- -D warnings`: passed.
- `target/release/mx test-run tests/mx-launcher.test.sh tests/mx-launcher-shell.test.sh tests/mx-workspace-discovery.test.sh`: three passed, no failures or gates (17.349 seconds).
- `target/release/mx test-run tests/mx-launcher-connection.test.sh`: passed, no failures or gates (7.779 seconds).
  This uses real PTYs and tmux with a synthetic harness; it covers resize, bounded idle output, Unicode task intake, navigation, existing-chat attachment and terminal restoration on quit and signals.
- `/bin/bash -n tests/mx-launcher-connection.test.sh tests/mx-launcher.test.sh`: passed.
- An isolated real tmux session displayed the workspace at 80x24 and resized to 40x12; inspection led to prioritizing connection/freshness and shortening the footer.
- A separate real tmux session exited cleanly after three view changes and `q`.
- Real tmux sessions with `remain-on-exit` confirmed process exit for keyboard `Ctrl+C` (130), externally delivered `SIGINT` (130) and `SIGTERM` (143).
- `target/release/mx doc-audience-check`: passed, 94 surfaces and 504 local links.
- `git diff --check`: passed.

These checks do not start model sessions or establish live provider behavior.
The PTY assertions now reconstruct changed terminal cells and handle partial frames and EOF, rather than requiring full-screen text in each output chunk.
The launcher adapter assertion accepts the existing explicit-dispatch assignment before `exec` while retaining the required process handoff.
The repair was not installed into the user's global runtime during validation.
The checks above ran locally on macOS; hosted Linux/macOS and coverage results are tracked on [PR #49](https://github.com/KashyapTan/Multplx/pull/49).

## Simple source installer verification

The root `install.sh` builds the locked release, packages matching runtime assets and delegates installation to the existing transactional package installer.
It supports separate installation directories and explicit upgrade; it does not install system dependencies or launch a model.
`install-from-github.sh` clones public `main` into a disposable directory and forwards the same installation options.
The public curl URL requires these new scripts to be published; local-only validation does not establish that the URL is available.

On macOS, actual `./install.sh` and `./install.sh --upgrade` runs with explicit temporary bin/config/data directories both succeed.
The installed command reports version `0.1.0`, a runtime under `data/runtime` and a separate home under `data/home`.
The installed runtime includes `docs/commands.md`.

The new source-install test covers help, deterministic missing-Cargo refusal and a local Git bootstrap fixture with argument forwarding and temporary-clone cleanup; its bootstrap target is a test script, not a live public download.
The source-install and existing release-package behavior suites pass without failures or gates.
Strict Clippy, formatting, shell syntax, documentation links/classification and the complete 134-script coverage inventory pass.

Verification also exposed an installed-wrapper dispatch bug when `MX_RUST_BIN` names the global `multplx` binary and `MX_MULTICALL_EXPLICIT` is absent.
The workflow, deep-review, timeline, headroom, backlog, system-view and system-snapshot transports now set the explicit dispatch marker only for their own exec.
A package regression invokes their help commands against the installed binary with that marker deliberately absent in the caller.
A rebuilt isolated installation passes those checks plus Viz/vplan help, while normal global help, project help and path resolution still work.
No replacement was installed in the user's default global directories during these tests.

## Packaged runtime with filtered child environments

Validation date: 2026-10-05, macOS.

The recorded failure showed `mx-session-start.sh` unable to find `runtime/target/release/mx`, while later project commands used a runtime-only registry instead of the configured home.
The transcript does not establish which process boundary removed the launch variables.
Release packages now include the exact installer binary at that adapter fallback, and the transaction writes a runtime companion pointer to the existing config directory.
Direct installed `mx` reads the same root and home records as the public launcher when no explicit path override is present.
The native session-start owner forwards its resolved root, home, data, config, and state paths to shell-owned lock and guard helpers.
Malformed or conflicting installed bindings fail closed; source-checkout binaries without an installed binding keep their existing environment and working-directory behavior.

Focused validation on this worktree:

- `cargo fmt --all -- --check`: passed.
- `cargo test -p multplx-cli launcher::tests --lib`: 4 passed.
- `cargo test -p multplx-cli --test session_runtime installed_runtime_binding_reaches_session_lock_and_explicit_paths_win`: passed.
- `cargo clippy --workspace --all-targets --all-features --locked -- -D warnings`: passed.
- `cargo build --release --workspace --locked`: passed.
- `bash tests/mx-release-package.test.sh`: passed, including filtered-environment package adapters, direct global project registration/listing, custom home paths containing spaces, session-start path forwarding, and transactional pointer rollback/removal.

These fixture checks do not prove that a particular provider or Codex subprocess strips environment variables, and they do not exercise a live model session.
During these focused checks, no installed user runtime, private provider configuration, operational home, or project registry was modified.

The subsequent repository validation also passed `cargo test --locked --workspace` with 837 tests and no failures.
The full behavior runner reported 134 scripts, 0 failures, 8 gated skips, and 452111 ms elapsed; its inventory matched all 134 scripts.
The shadow check reported ready, shell syntax and `git diff --check` passed, and the documentation check reported 102 surfaces and 592 local links.

The guarded `./install.sh --upgrade` then succeeded on the user's macOS installation with the configured runtime and home paths, without stale-reservation cleanup or force recovery.
Read-only probes from an unrelated directory with all `MX_*` variables removed confirmed the installed package and global binaries match the tested release binary, the runtime fallback is selected, and `mx-report --list-states` plus `mx-codex-idle.sh --help` work.
Direct `mx project resolve/list` results matched the public `multplx projects` route, including the registered NBA-Terminal alias.
Hashes for the operational home record, project registry, and backlog remained unchanged across the validation.
No live model session or operational startup digest was run.

## CI follow-up for packaged runtime and workspace launch tests

Validation date: 2026-10-06.

The original packaged-runtime report concerned filtered child environments losing launcher path bindings; it was reproduced with those variables explicitly removed and fixed by a package-local runtime binary plus a validated install binding.
The hosted Rust coverage failure was separately confirmed as the PTY upgrade child missing the helper's existing 20-second prompt deadline plus five-second exit wait after confirmation.
With identical Rust instrumentation, package fixtures, and 63 MB binaries, reusing the verified `bin/multplx` digest only after byte equality against `bin/mx` and `runtime/target/release/mx` reduced the local PTY upgrade from 16.868 seconds to 12.204 seconds, moving the prompt from 7.19 seconds to 2.55 seconds.
The optimized binary emitted a 2.4 MB profile that `llvm-profdata merge` and `llvm-cov report` accepted; hosted validation after this change remains pending.

The separate Ubuntu behavior failure was `mx-viz.test.sh` observing a third snapshot reader while expecting exactly two.
Its fixture used a 0.2-second refresh cooldown with a 0.5-second command timeout, allowing a later stale caller to start another reader after the first timed out.
The fixture now uses a 1.2-second refresh interval and observes cache age at 1200 ms, while retaining the 0.5-second reader/client bounds, exact reader count, and recovery retry assertions.
Four complete focused `mx-viz.test.sh` runs passed with that aligned interval.

## Phase 11 workspace entry

[Phase 11 implementation evidence](../../plans/lean_redesign/phase11-implementation.md) owns the current workspace, discovery, intake, package and connection validation ledger.
The older measurements below establish only their dated shell/bootstrap behavior; they do not establish the new terminal workspace or reconnection guarantees.
The global launcher now separates workspace entry, explicit shell activation and chat connection.
Package validation uses isolated runtime assets and operational homes, and provider version probes remain distinct from a live conversation trial.

## Verification environment

- Date: 2026-08-02.
- Operating system: macOS Darwin arm64.
- Bash: GNU bash 3.2.57.
- Zsh: zsh 5.9.
- Available verified primary harness: Codex CLI 0.146.0.
- Claude Code and Pi were not installed on this host, so their real-binary rows remain opt-in rather than being represented as live proof.

## Deterministic launcher and shell matrix

Command:

```sh
target/release/mx test-run \
  tests/mx-launcher.test.sh \
  tests/mx-launcher-shell.test.sh \
  tests/mx-launcher-live-e2e.test.sh
```

Result:

```text
MX_TEST_SUMMARY total=3 failed=0 skipped_gate=1
```

The deterministic suites use isolated plain checkouts, homes, managed clones, fake harness binaries, and controlled Bash/Zsh startup files.
They cover spaces, Unicode, shell metacharacters, extra lines and NUL bytes in path records, collision refusal, idempotent reinstall, data-preserving uninstall, independently selected adopted roots and homes, linked-worktree refusal, dirty-managed-runtime refusal, exact argv bytes, ambient backend variables, explicit and automatic backend selection, known-live and stale locks, child-only cwd changes, operator delegation, nested activation, user prompt/alias/option/PATH preservation, one-shot Zsh adapter cleanup, and alternate-screen/color/Unicode byte passthrough.

## Available real-harness smoke

Command:

```sh
MX_LAUNCHER_LIVE_E2E=1 \
  target/release/mx test-run tests/mx-launcher-live-e2e.test.sh
```

Result:

```text
ok - live codex launcher smoke: codex-cli 0.146.0
MX_TEST_SUMMARY total=1 failed=0 skipped_gate=0
```

This smoke executes the installed Codex binary through `mx-launch-harness.sh` from an isolated plain Multplx root and home.
It does not claim interactive trust-dialog, hook-delivery, or terminal-backend proof for unavailable Claude or Pi installations.
Run the same opt-in suite on a host with each verified binary installed before updating their live evidence here.

## Static presentation boundary

The Bash adapter appends one left-prompt marker and the Zsh adapter appends one right-prompt marker after sourcing the user's ordinary rc file exactly once.
Both adapters use shell-native prompt escapes and a constant `multplx` title only on supported interactive terminals.
The suites assert that neither adapter registers a per-prompt hook, calls Git, reads state, invokes a Multplx view, or adds more than one shim directory.
The launcher and harness adapter both use `exec`, so no Multplx proxy remains between the terminal, shell, and selected harness.

## Warm-path performance

The local benchmark used 50 measured warm runs after five warmups on macOS 26.5.2 arm64 with the fixture on the local APFS-backed temporary directory.
It paired an interactive Bash `exit` baseline with the same shell entered through `mx-launcher.sh`, and paired a zero-work fake Codex binary with the same binary entered through the already-validated harness adapter.

Results:

- Incremental activation median: 17.828 ms.
- Incremental activation warm p95: 18.521 ms.
- Incremental harness-shim median: 8.752 ms.
- Incremental harness-shim warm p95: 9.176 ms.

Both paths meet Plan 17's 30 ms median and 75 ms p95 activation targets and its 15 ms median and 30 ms p95 harness-shim targets.
The exact commands, summaries, and 50 paired raw samples are stored in [`launcher-performance.json`](launcher-performance.json).
