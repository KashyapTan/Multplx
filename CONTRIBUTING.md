# Contributing

Read the [contributor guide](AGENTS.md) and [product vision](VISION.md) before editing.
The [documentation index](docs/README.md) maps the Mac app, CLI and verification guides.

## Workflow

1. Start a branch from the latest `main` in a development checkout.
   Keep the PR focused on one outcome and its related fixes.
2. Trace affected callers, entry points and dependencies.
   Add meaningful unit, integration and regression coverage and update expectations for intentional behavior changes.
3. Preview the selection with `./ci/preflight fast --plan` and run `./ci/preflight fast`.
   Exercise affected paths the plan missed, including unchanged callers.
4. Push the branch and open a draft PR against `main`.
   Document the behavior, tests, limitations and any remaining risks.
   For visible changes include matching before and after screenshots.
   Record end-to-end flows on video, or explain why recording is impractical and show the key steps in screenshots.
5. Post [native Mac verification](#native-verification) for the current revision.
   Keep the PR in draft until Linux CI passes, the Mac report is current and all affected behavior has been checked.

PRs should be ready to release when merged.
Deep-review is optional and humans decide when to merge.

## Repo conventions

- The root [AGENTS.md](AGENTS.md) and its `CLAUDE.md` alias guide contributors.
  The [Mac runtime](macos/Runtime/AGENTS.md) owns app instructions and the [CLI runtime](cli/Runtime/AGENTS.md) owns command-line instructions.
  Keep operating rules, provider hooks and internal skills in their runtime directories.
  See [instruction ownership](docs/architecture.md#instruction-ownership).
- `cli/Runtime/.agents/skills/` holds internal skills for operational homes.
  Keep `metadata.internal: true` and the relative `.claude/skills` alias.
  Public `skills/` holds standalone, installer-facing skills without a Multplx dependency.
  Everything personal to one maintainer's system (`.env`, `data/`, `state/`, `config/`, `projects/`) is gitignored; never commit it.
  The in-repo backlog library owns `data/backlog.md`, its parser, retention defaults, and routine mutations as documented in [`docs/configuration.md`](docs/configuration.md) ("Backlog backend").
  A local `config/backlog-backend=manual` opt-out forces the orchestrator's routine backlog updates to hand-editing and stays gitignored; validated persistent sub-agent handoffs still route through the owned atomic move.
  A local `config/backend` file explicitly overrides runtime auto-detection for new task endpoints and stays gitignored.
  The CLI supports `tmux` and experimental `cmux`.
  The [Codex App boundary](docs/codex-app-backend.md) describes why that host cannot serve as a CLI backend.
  It does not make `data/` tracked.
- Public helper entry points in `bin/` are compatibility transports to the release Rust binary where a script pathname is part of the public contract.
  Each starts with a usage header comment; keep it accurate when you change behavior.
  The compatibility CLI builds the `mx` multicall binary, and transferred backend, harness, lifecycle, supervision, session, authority, and workflow operations select it by default after their numbered portion.
  Test scripts and helpers in `tests/` remain plain Bash, with Rust-native fixtures and self-tests in the Rust workspace.
- Changes to harness adapters (detection in the Rust harness layer, launch and hook mechanics in the Rust lifecycle layer, busy signatures in `bin/mx-watch.sh` and the Rust backend facade, cleanup in the Rust teardown lifecycle, and facts in `cli/Runtime/.agents/skills/harness-adapters/SKILL.md`) must be verified empirically against the real harness, never written from documentation alone.
- Changes to runtime session backends (`bin/mx-backend.sh`, `bin/backends/`, and the scripts that dispatch through them) keep current setup and limits in the relevant backend guide and active empirical evidence in [`docs/verification/runtime-backends.md`](docs/verification/runtime-backends.md).
- [`docs/documentation-audiences.md`](docs/documentation-audiences.md) and its machine-consumed inventory own prose classification; run `bin/mx-doc-audience-check.sh` after documentation changes.
- In Markdown, put each full sentence on its own line.
- `README.md` stays a concise overview plus pointers: it never carries a wall of inline detail.
  Route detail to the most specific `docs/` file (architecture, configuration, or a backend guide) and link to it instead.

## Development

Keep responsibilities and lifecycle in the appropriate runtime contract, command mechanics in help and project-specific facts in their own documentation.
Do not run operational session start from this development checkout or use private operational homes as test fixtures.
Use one authoritative owner for each contract; other surfaces link to it.
Review affected callers and supported harness/backend integrations when changing shared behavior.
Preserve private state and unrelated changes; never add an agent co-author to commits.
Put one sentence per Markdown line and use plain dashes.
Build the release runtime before behavior tests so adapters exercise the changed implementation.
Distinguish deterministic fixtures from live harness, forge and backend evidence.
The optional deep-review test step remains intent-targeted; CI owns broad regression.

### Local preflight

Use fast preflight for the edit loop and `./ci/preflight full` on a clean commit when you need broader coverage.
Run `./ci/preflight` or append `--plan` to preview commands, dependencies and platform gaps without building.
Use `--stage NAME` to replay a failed stage with its prerequisites.
Stages run one at a time, with `--jobs 2` by default for Cargo, Rust tests, SwiftPM and the behavior scheduler.
The host and signed Mac scripts set their own two-job build limits per compiler.
On GitHub-hosted Macs and in Homebrew source builds with at least three logical CPUs, Swift and the runtime can build together, with up to two jobs each.
Development and protected distribution builds on a local Mac stay serial across compilers.

Fast compares both sides of the merge base with local `origin/main`, plus staged, unstaged and untracked paths.
It never fetches, so check the reported base commit or use `--base REF` (`--base HEAD` for uncommitted work).
Missing or empty comparisons select broader Rust and Swift checks.
Fast checks repository invariants and shell syntax, then selects crate lint, library units and changed integration targets, Swift compilation and guards, or directly edited behavior scripts as applicable.
Changes to CI helpers and workflows also run the repository naming check.
Changes to behavior scripts, including deletions, and to the runner, resource manifest or timing baseline also run the inventory guard.
Behavior tests require a current release build, which can take several minutes the first time.
Use the full run for cross-crate regressions, the complete behavior partition, packaging and coverage.

Use a trusted development checkout with Git, Bash, Python 3.9+, Ruby with Psych, stable Rust with rustfmt and Clippy, rg, jq, lsof, tmux and zsh.
Full also requires cargo-audit 0.22.2, and Linux requires binutils (including `readelf`) and the pinned coverage tools below.
On macOS use Xcode and Swift.
Cargo may download dependencies and cargo-audit may refresh the advisory database.
The driver reuses the checkout's Cargo and SwiftPM build caches and isolates host and instrumented builds under `target/`.
Each run prints a private temporary directory containing logs and `report.json` with its exact source snapshot, commands, outcomes and replay commands.
Remove that directory after diagnosis, especially after collecting UI results.

Exit 0 means the selected local checks passed or a plan was printed.
Exit 1 indicates failure or a source change during execution.
Exit 2 indicates incomplete coverage or invalid arguments.
Ordinary full preflight leaves the opposite platform and Homebrew install and upgrade to CI. Only manual CI installs the two Pi CLI versions for extension compatibility.
Use `./ci/preflight full --scratch-install` to include CLI archive verification and installation in temporary directories.
Only on a dedicated disposable Mac with a graphical session, add `--disposable-mac` to allow ad hoc signing, local distribution and bundle verification, Swift tests, foreground XCTest and combined Swift coverage.
No mode publishes, installs a Git hook or opts into live accounts.

### Native verification

Automatic pull request checks run on Ubuntu.
The plan checks both sides of renames. Unknown and shared files select all Linux regression jobs. Instrumented line coverage runs separately on manual dispatch.
Changes limited to Swift app or test sources and guide text run inventory, naming, documentation and repository checks.
Changes to `macos/Runtime/AGENTS.md` also run Rust and host checks because the app embeds those instructions.
The CLI assets under `cli/Runtime/` affect the portable runtime and package tests.
All changes except guide text alone also get Swift parsing and coverage tooling tests on Ubuntu.
One Linux CLI build supplies the inventory, three portable shards and timing aggregation through a one-day artifact.
Each consumer checks the producer digest before executing it. Release jobs never use that binary.
Ubuntu cannot type-check SwiftUI or exercise the app.

#### Required for every pull request

Every contributor, including agents using a custom PR body, must verify the current commit before marking a PR ready.
Open a draft, review the checkout and run the following from its clean root.
Replace NUMBER with the PR number.

```sh
./ci/mac-evidence --disposable-mac --pr NUMBER --plan
./ci/mac-evidence --disposable-mac --pr NUMBER
```

- Use a trusted, isolated Apple Silicon Mac with a graphical session, full Xcode with first launch completed, stable Rust with Clippy and rustfmt, GitHub CLI, Python 3, Ruby, jq, ripgrep and tmux.
- Quit Multplx first. The UI tests need foreground control. Approve the macOS prompt for Xcode UI automation if it appears. The script uses isolated checkouts and temporary directories for CLI install checks.
- Include what changed, which callers depend on it and the relevant regression tests. Test the affected behavior even if no test file changed.
- Keep the PR in draft if any check fails, is blocked or is incomplete. Record the blocker in the PR. Fix unintended regressions and add coverage for missing cases. Update expectations only for intended behavior changes.
- Wait for both Linux CI and the local results. Rerun after every push, rebase or merge into the branch. The script publishes the tested commit, tree, stages and elapsed time only after success on the matching author's open PR. Without `--pr` it only prints the report.

The default compares the exact PR base with HEAD and requires that base in your local history. Fetch and integrate the current base first.
Review the planned selection before running it.
For guide-only changes the tool posts an explicit no-native-changes report.
For a fork or another author's PR, omit `--pr`, use `--base` with the exact base commit and paste the printed report into the PR body.
Native changes get a packaged smoke test and affected XCTest journeys. Edited UI test methods run directly.
Swift production changes also run the Swift unit and integration suites together so unchanged callers are covered.
The UI mapping in `ci/native_impact.py` is a list of regression journeys, not a complete Swift call graph. Extend it for new interactions.
Cargo metadata selects Rust unit targets and reverse dependencies plus changed integration targets. Linux owns portable scenarios.
Build and packaging changes exercise the distribution bundle.
CLI runtime changes verify a scratch package and the contract suite.
Unknown shared inputs get broad Swift and Rust checks.
Use `--full` to run every native stage, including host recovery, CLI packaging and relinking, all UI suites and the 85% combined Swift line threshold.
Focused results cannot be used as a full coverage receipt.
On Macs with at least ten logical CPUs, app checks, distribution and host tests, and Rust and CLI checks run in three parallel groups. Smaller machines use one or two groups.
Each group has a dedicated checkout and compiler products under `~/Library/Caches/Multplx/verification`. Only use this cache for reviewed changes.
Every invocation runs the tests again, even with a warm build cache. The runner refuses overlapping runs in the same cache and refuses dirty checkouts.
The Swift and UI tests share one instrumented app and use the foreground one at a time. The separate distribution build supplies host recovery tests.
For quick iteration with Command Line Tools, run focused tests with `./macos/test.sh --filter PATTERN`. These alone cannot satisfy native verification.

The separate [Native Mac verification check](.github/workflows/native-mac-verification.yml) looks for the generated report in the PR body.
It compares the marked report with the PR commit, tree and expected stages. For focused runs it also checks the base and exact UI test list. A no-change report must match an empty native plan.
Editing the PR body reruns this small Ubuntu check independently of the build.
An unsigned report records the contributor’s result without authenticating it.
Repository rules determine whether GitHub blocks merging on this check.
Manual **Actions → CI → Run workflow** adds the 93% Rust coverage measurement, hosted Mac verification and a disposable Homebrew install and upgrade exercise without publishing.
Main verifies the actual Homebrew package and platform archives before publication. Do not run the Homebrew installation exercise on a contributor's working Mac.

#### Optional signed evidence

On a dedicated disposable Apple Silicon Mac with full Xcode, a graphical login and no open Multplx app, review the code and run `./ci/mac-evidence --full --disposable-mac --signing-key /path/to/dedicated/key` from a clean branch based on current main.
Keep the private key outside the checkout and use a separate signing identity with user confirmation.
Never run untrusted contributions on that machine.
The command runs the native gates in a fresh clone and prints a signed block for the PR body.
An administrator can enable this by setting the repository Actions variable `MULTPLX_MAC_SIGNERS` to OpenSSH allowed-signers lines such as `multplx-mac ssh-ed25519 PUBLIC_KEY`.
Only add public keys from trusted reviewers.
Remove a line to revoke that machine.
The signature identifies the reviewer who vouches for the run, without proving hardware isolation.
The PR planner checks the signature, age (under 24 hours), source tree, head, inventory, toolchain record and complete stage list.
The CI planner reports signed receipt status when the main workflow runs.
Only the lightweight report check reruns on a body edit.
The required UI methods are balanced using recent measured XCTest seconds in `macos/ui-seconds.json`.
Refresh those estimates from successful native run logs when durations shift.
New methods get the median duration and the harness checks exact membership.

### Individual checks

Check and test the toolbelt before pushing:

```sh
for script in bin/*.sh bin/backends/*.sh; do bash -n "$script"; done   # syntax-check the toolbelt
target/release/mx test-run tests/<subject>.test.sh   # one script (primary local focus path, timed)
target/release/mx test-run --family pure-contract-unit   # ordinary family-scoped local path (serial, timed)
target/release/mx test-run --changed   # conservative changed-file-informed set (never silent full suite)
target/release/mx test-run --all --jobs auto   # accelerated complete regression (also the --all default)
target/release/mx test-run --all --jobs 1   # byte-comparable serial reference and debugging path
target/release/mx test-run --list-resources --all   # audited resource declarations
target/release/mx test-run --check-coverage   # prove manifest and CI partitions equal the full inventory
target/release/mx test-isolation-proof --list-conflicts   # inspect the derived conflict matrix
target/release/mx test-isolation-proof --jobs 4 --repeats 2 --json /tmp/mx-isolation-proof.json
target/release/mx test-run --compare-json /tmp/serial.json /tmp/accelerated.json
[ "$(readlink CLAUDE.md)" = AGENTS.md ]
[ "$(readlink cli/Runtime/CLAUDE.md)" = AGENTS.md ]
[ "$(readlink cli/Runtime/.claude/skills)" = "../.agents/skills" ]
tmp=$(mktemp -d) && printf 'done: smoke\n' > "$tmp/smoke.status" && MX_STATE_OVERRIDE="$tmp" MX_SIGNAL_GRACE=1 MX_POLL=1 MX_HEARTBEAT=999999 bin/mx-watch-arm.sh  # watcher re-arm smoke test (prints arm status, then an actionable signal)
```

Check the Rust workspace independently:

```sh
cargo fmt --all -- --check
cargo clippy --locked --workspace --all-targets --all-features -- -D warnings
cargo test --locked --workspace
cargo build --release --workspace --locked
target/release/mx shadow-diagnostic
```

The line-coverage job pins Rust 1.99.1 and its matching LLVM tools with `cargo-llvm-cov` 0.8.7 for the existing 93 percent measurement baseline.
Product build, test, lint and release jobs continue to use latest stable Rust.
The coverage job's `RUSTUP_TOOLCHAIN` also applies to fixture builds and diagnostic exports, keeping their instrumentation and reporting tools consistent.
Record compiler/LLVM versions and a same-source comparison when updating the measurement toolchain; coverage denominators can change across compiler versions.
On Linux, `ci/rust-coverage` compares two shared instrumented binaries with per-process profiles before using continuous counters.
Continuous mode also requires a fresh profile matching the private host executable’s build ID.
Missing inputs, a failed comparison or a failed merge block the gate.
A toolchain without counter relocation keeps per-process profiles.
The [launcher verification record](docs/verification/launcher.md#coverage-measurement-toolchain) retains the observed compiler drift and its measurements.

The Rust `test-run` command is the single owner of behavior-suite selection, the resource-conflict manifest, resource-aware scheduling, generated portable CI lanes, timing markers, family totals, the coverage guard, assertion parity, and JSON timing artifacts.
Its `--help` output owns the flags, family labels, lanes, and changed-file map; this section only documents the entry points.
The Rust `test-isolation-proof` command consumes the runner manifest and owns repeated conflict-matrix and leak proof; see `docs/mx-test-isolation-proof.md`.
Portable shard balance evidence lives in `docs/mx-test-portable-shards.md`.
The performance baseline, current accepted proof, and local/CI targets live in `docs/mx-test-performance.md`.
The deep-review test step stays intent-targeted and must not wire `.deep-review.yaml` `commands.test` to `--all` or a `tests/*.test.sh` walk.
Family selection is the ordinary focused path; `--all` is the accelerated complete regression.
Use `--jobs 1` whenever a failure needs serial reproduction.
CI owns broad regression across required portable parallel shards, the portable serial lane, invariants, and the coverage guard in [`.github/workflows/ci.yml`](.github/workflows/ci.yml).
Use `target/release/mx test-run --help` for lane names, resource-aware `--jobs` rules, and required gate-skip flags when reproducing a lane locally.
Discover tests by listing `tests/*.test.sh`: each is a self-contained bash script named `<subject>.test.sh`, and its header comment describes what it covers, so pass one to `target/release/mx test-run` to focus on a subject with canonical timing output.
Tests that need a real optional backend or an explicit opt-in (cmux smoke tests, the live Pi regression) skip themselves and print the tool or environment gate needed to enable them, so the portable suite remains safe on machines without those tools.
Timeout increases, reduced fault matrices, retries, and new skips are not test-performance fixes.
[Runtime backend verification](docs/verification/runtime-backends.md) distinguishes historical runs from current checks.
Live credential tests remain opt-in.

## Native Mac builds

Use a Mac with current Xcode and SDK, Swift, Rust, Python 3 and the system developer tools.
The build verifies the Git source against its expected hash.
The app's deployment target is macOS 14.
The source build can require a newer SDK than the deployment target.
From the checkout root, run these focused checks against disposable data.

```sh
CARGO_BUILD_JOBS=2 cargo test --locked -p multplx-host
bash crates/multplx-host/tests/host_e2e.sh
swift build --package-path macos --jobs 2
./macos/build.sh
./macos/test-bundle.sh
```

The default development build creates `macos/dist/Multplx.app` with an ad hoc signature and separate workspace.
For a first development install only, `./macos/build.sh --install` targets the user's Applications folder and refuses a running or existing copy.
The [Mac guide](docs/mac-app.md) describes the standalone user experience.
Its private host uses typed requests and a signed resource envelope.
Keep global configuration, CLI assets and test peers out of distribution builds.
Keep [the private assignment contract](macos/Runtime/AGENTS.md) aligned with the host's role-specific tool inventory.

Manual CI builds a fresh signed test app on each native UI runner and runs XCTest serially per desktop.
The Mac private host job first builds and checks a separate standalone app in a clean clone.
It runs the host tests in that clone with the same macOS 14 deployment target so Cargo can reuse the release host build.
The Mac Rust release job tests both Pi CLI versions with the freshly rebuilt CLI after the byte comparison with the packaged binary.
The native and private host jobs keep Rust line tables and debug assertions while reducing the bytes hashed at every controlled launch.
Run `bash ci/test-mac-build` to check overlapping compiler groups, host staging and failure propagation with stand-ins.
Only the Mac jobs exercise real compilation, signatures and installation.
Use `python3 macos/check-ui-results.py --inventory` to see the current partitions.
The chat shard runs SwiftPM once.
Manual hosted runs use measured test durations with a scheduling offset for the second workspace shard.
Local runs omit that offset.
Both workspace shards use complementary selectors so newly discovered methods must still pass the inventory check.
The 85 percent Swift gate combines executable lines from all three UI shards and SwiftPM for the same commit and toolchain.

Controlled host tests, a copied development bundle, Xcode UI tests and signed system tests cover different boundaries.
CI's private-host and Mac distribution checks use controlled providers or development signing.
They do not qualify live account access, an installed background service or an automatic upgrade.
The protected candidate script `macos/release.sh` requires Developer ID signing, a valid team and provisioning profile, an advancing build number and notarization credentials.
Keep signing credentials out of pull requests.
The script prepares a candidate without publishing it.
Verify the downloaded, quarantined app from Finder, offline startup, installed-system recovery and background behavior separately.

## Homebrew releases

The [first-party tap](https://github.com/KashyapTan/homebrew-multplx) tracks the full app and command-line tools together.
Manual CI uses the exact checkout archive and main releases use GitHub’s checksummed commit archive.
On disposable Apple silicon CI, build the candidate from source and test fresh installs and upgrades over loopback HTTP.
Push builds can reuse the published parent bottle for the matching platform after verifying its tap checksum.
The manual installation exercise uses a synthetic source-built predecessor with an obsolete runtime file when no parent bottle is available.
It checks Homebrew’s download requests and installation receipts, the app signature and launch, both commands and preservation of user data.
It also builds the companion cask from checksummed launcher source and checks collisions, upgrades, removal and Launch Services registration.
The formula sandbox cannot write to the user’s Applications folder.
The cask manages a small launcher there and resolves the current formula at launch so the updater can keep checking the installed keg.
The test exercises Homebrew’s normal installation path.
It cannot guarantee acceptance by every Mac’s local security policy.
Only a successful push build on `KashyapTan/Multplx` branch `main` can publish.
The formula version counts first-parent commits on that branch so every merge advances it independently of the Cargo version.
The publishing job runs in the `homebrew` environment, restricted to branch `main`.
Keep `HOMEBREW_TAP_DEPLOY_KEY` there as a write-enabled SSH deploy key for the tap repository alone.
Rotate that key in the tap’s Deploy keys settings and replace the environment secret together.
Review changes to the [GitHub SSH host key fingerprint](https://docs.github.com/en/authentication/keeping-your-account-and-data-secure/githubs-ssh-key-fingerprints) before changing the pin.

[CI](.github/workflows/ci.yml) runs full Homebrew installation for manual checks and every main release.
For an ordinary two-parent main merge, the planner checks the merged PR identity and a successful CI run whose final job binds the exact tree, both parents, PR number and trusted signer configuration.
Direct pushes, changed trees, unavailable proof and forks run the Linux regression checks.
The CI verification gate checks every job in its workflow against the selected plan, including exactly which jobs can be skipped.
The separate PR evidence check never publishes artifacts or changes the main release plan.
Add test jobs to its dependencies and run `ruby packaging/homebrew/test-gate.rb`.
After verification, the exact main commit builds the Homebrew candidate and verified CLI archives in parallel.
Only verified release packages enter publication.
Both package jobs must succeed before public release.
Only `release-homebrew` receives repository contents write permission.
It uploads the tested bottle to a commit-specific GitHub prerelease and verifies the public HTTPS download.
The tag is `brew-<full commit ID>`.
A prerelease never replaces the repository’s latest stable release.
The separate tap job reconstructs the formula from the tested digests and Homebrew’s platform and Cellar metadata.
The job updates `Formula/multplx.rb` and `Casks/multplx-app.rb` together on the tap’s `tap` branch.
It replaces the tap README only when it still matches a known earlier template.
Concurrent pushes use fast-forward updates and an ancestry check to prevent a delayed run from downgrading the tap.
Rerun a failed job on the original main push after resolving the cause.
If GitHub changes the archive bytes for an existing commit, verify the source and publish a new checked main revision.

## Questions

Open a [GitHub issue](https://github.com/KashyapTan/Multplx/issues) for a bug, question, or concrete proposal.
