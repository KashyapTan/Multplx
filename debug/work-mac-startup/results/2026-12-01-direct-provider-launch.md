# WORK Mac: direct provider launch and completed managed workload

## Result

The installed direct-provider build completed one managed worker check, followed by three independent concurrent managed workers on the previously failing work laptop.
All four used Codex with `gpt-6-luna` and medium effort.
The three workers each inspected a separate registered repository and produced an independently validated, self-contained HTML summary in Downloads.
No worker suffered the earlier approximately 13-second termination.
This is a successful provider/model/reporting workload with a remaining CLI launch-accounting warning, not a clean pass of every startup invariant.
The reviewed [JSON record](2026-12-01-direct-provider-launch.json) retains build identity, observations and output hashes without private repository contents.

## Runtime change

Generated worker scripts now use POSIX `unset` and `export` to prepare the environment, then directly `exec` the configured provider.
They previously put environment assignments and the complete provider command on an intermediary `env` executable's argument list.
The shared launch owner still supplies the same provider arguments, native hooks, reporting configuration, model, effort and permission flags.
The same script receipt/PID continues into the provider through `exec`.
Inherited Codex session variables are cleared before an explicitly configured provider home is restored.
This shared path covers Codex, Claude, Cursor and Pi; this live acceptance run qualifies Codex only.
The runtime does not inspect host security policies, change their configuration or implement vendor-specific launch logic.

The earlier [kernel capture](2026-11-30-endpoint-denial.md) identified an Endpoint Security execution denial while the process was still `env`.
A version-only direct-provider control with Codex 0.171.0 reached the actual provider and exited zero in the same retained terminal context, preserving all 24 captured environment assignments and provider arguments.
That control made no model request and is separate from the managed workload below.
It does not establish the denying product's internal timer or policy decision for every launch.

Installation also exposed an exact retired first-launch intent left after home retirement.
The cleanup owner now recognizes a matching submitted initial launch with a verified retained home archive, unchanged binding and fresh runtime-user checks.
It quarantines only the stale intent after a successful consented upgrade, preserving the action receipt, private archive, worktree and completion truth.
Live or uncertain users still require reconciliation; this is not a general discard or retry path.

## Installed candidate and live observations

| Item | Evidence |
| --- | --- |
| Launch fix | `f78d1717f7fd4dd1000ab0c9964c06f5b80a7105` |
| Installed candidate, including retired-intent recovery | `646a0c02b5987ca4d67b6d15ea45c08ae4def55c` |
| Binary SHA-256 | `734a04c7dc68acfba896f5af05a7ef0833c5bfc8907c14fef104c22ae38755ff` |
| Installation | Canonical package upgrade exited zero; all 262 installed assets matched their package hashes |
| Host/backend | macOS arm64; existing Herdr terminal backend |
| Managed workload provider | Codex CLI 0.172.0; exact native SessionStart receipts confirmed the requested model and effort |
| Single-worker gate | Native startup, accepted working report, original report artifact and validated completion before batch dispatch |
| Batch dispatch | All three dispatch commands started within 2 ms at 2026-12-01 01:00:46 UTC |
| Concurrent observation | At approximately 01:01:15 UTC, all three exact native provider processes were alive with elapsed times of 15, 25 and 19 seconds |
| Completion | All three returned accepted task-bound working and done reports, with no pending correlations at validation |
| Artifact validation | Original HTML and canonical reports read; required content, source revision, inline assets and source-map checks passed |
| Supervision | Exact-session native readiness, live bridge and fresh watcher verified; subsequent completion events delivered through the normal queue bridge |

The source checkout summarized by the Multplx worker was the registered diagnostic branch at `b8952c3`, while execution used the separately installed candidate above.
The two private repository summaries and their source revisions remain private.
The three workers were not substituted with native collaboration agents, headless provider controls or a Python-parent launch wrapper.
No existing unrelated task was replaced or retired for this workload.

## Remaining warning and limits

The single probe and two of the three batch launches exceeded the unchanged three-second launcher-receipt verification window.
Those CLI commands returned an unverified-start error before the receipt appeared; native SessionStart, live provider processes and subsequent task-bound completion independently established actual execution.
The third batch launch returned zero normally.
One same-identity retry of the probe was refused by the uncertain-admission guard and did not create another worker.
The batch launches were not retried.

This warning can affect use: the submitted action/reservation can remain uncertain, preventing retries and complicating admission or upgrades even when the worker completed.
Do not describe it as harmless or use successful model output to fabricate a Running action receipt.
This change leaves the deadline and uncertainty guard intact; late-start reconciliation remains a separate follow-up.
The workload demonstrates three concurrent workers, not 20-worker scale or every harness/backend combination.
The native managed run used Codex 0.172.0, while the earlier failed capture and version-only control used 0.171.0; these are recorded distinct observations.
No company security policy, trust store or security control was changed for this installation or workload.

## Verification and retention

The installed candidate passed 202 CLI library unit tests, the focused retired-home lease test, warnings-as-errors Clippy, release workspace build and documentation checks.
The direct-provider change also passed the dispatch-profile, batch-spawn and worktree-settle behavior suites before installation.
The new regression exercises literal/empty/multiline provider arguments, environment inheritance and cleanup, explicit provider-home restoration, private permissions and receipt/provider PID continuity.
The retired-initial-launch regression verifies exact binding, stage, endpoint, worktree, duplicate-action and missing-archive rejection, plus evidence preservation and repeatable quarantine.
The unchanged CI line-coverage gate remains 93%; current PR-head CI is separate from these local and installed-candidate results.

Raw transcripts, launch scripts, native identity receipts, terminal observations, command results and complete artifact contents remain in the operator's private Downloads diagnostics.
The original worktree retains the local commits used for installation.
Only the reviewed summary, relative labels, output hashes and generic runtime facts are published here.
Private repository summaries, full commands, user paths, policy exports, vendor support bundles and unrelated conversation history are excluded.
