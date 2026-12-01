# WORK Mac follow-up: confirmed Endpoint Security execution denial

This is the historical failing capture.
The later [direct-provider fix and completed managed workload](2026-12-01-direct-provider-launch.md) record the runtime remediation and its remaining launch-accounting limit.

## Finding

**The version-only reproduction was terminated by an Endpoint Security execution denial.**
The exiting child's kernel metadata returned namespace **27 (`OS_REASON_ENDPOINTSECURITY`)**, code **1**, flags **1**, and this description:

> An Endpoint Security product on the system denied the process from executing.

The parent reaped **SIGKILL (9)**.
The helper's timeout did not fire and it sent no termination signal.
The process was last observed as `/usr/bin/env`, before verified Codex execution.
This identifies a host execution denial, rather than an agent capacity refusal or an observed model/hook failure.
The original [upgraded managed launch](2026-11-30-upgraded.md) remains a separate failed run; its missing native receipt is not replaced with a synthetic receipt.

## Method and evidence

The user reported that an ES recorder could not create a client.
A parent process can instead inspect its own exiting child through `proc_pidinfo` before reaping it.
Apple's [implementation](https://github.com/apple-oss-distributions/xnu/blob/main/bsd/kern/proc_info.c) checks that parent relationship, and its [reason definitions](https://github.com/apple-oss-distributions/xnu/blob/main/bsd/sys/reason.h) assign namespace 27 to Endpoint Security.
These private interfaces are diagnostic implementation details, not a portable runtime API contract.

The reproduction used the captured generated launch configuration with `--version` replacing the worker prompt.
It made no model request and executed no Codex lifecycle hook.
A temporary C module loaded into the retained diagnostic terminal's existing `zsh` launched the reviewed version-only shell script as its own child.
The parent registered process exit/exec events with `kqueue`, read basic and full exit metadata, then called `wait4`.
SIGCHLD was temporarily blocked to prevent the shell from reaping the child first, then restored.
The module was unloaded after collection; its temporary module search-path entry was removed.
No security policy, trust setting, installed runtime or managed task record was changed for this follow-up.

| Fact | Observed value |
| --- | --- |
| Capture window | 2026-11-30 23:52:33–23:52:46 UTC |
| Parent / child PID | 26749 / 44869 |
| Child executable sequence | `sh`, `bash`, `env`; no verified Codex exec event |
| Elapsed time | 13 seconds at the capture's whole-second timestamp resolution |
| Exit metadata | 24-byte basic result; namespace 27, code 1, flags 1 |
| Reason payload | 128 bytes copied successfully through the full exit-reason query |
| Wait result | Raw status 9; SIGKILL; helper timeout false |
| Helper safety bound | 35-second event-wait timeout; it did not fire |

Flags 1 correspond to `OS_REASON_FLAG_NO_CRASH_REPORT` in Apple's reason definitions.
This supplies an explanation for the absence of a crash report for this reproduction.

## Controls and limits

The same full version-only argument configuration succeeded in about 0.06 seconds under a Python parent inside the same Herdr pane.
An explicit-shell variant under that Python parent also succeeded, as did the tool-process controls.
Direct execution from the terminal shell reproduced the stalled `env`; the native-parent capture above then obtained the definitive denial reason.
The launch context therefore matters; a successful Python-parent command is not proof that the ordinary terminal launch is allowed or that Multplx is fixed.
No passing control was installed as a runtime workaround.

One preliminary brief-preserving control placed `--version` incorrectly inside an environment value and exited with `stdout is not a terminal`.
That control is invalid and excluded from the finding; the corrected version-only control succeeded.
No actual worker acceptance, managed supervision or application artifact was produced in these controls.

The kernel reason does **not** identify the denying product, rule or its internal timing.
The 13-second interval is observed time to denial, not proof of a particular vendor's timeout setting.
The local extension inventory shows active CyberArk/Idira EPM and CrowdStrike Falcon Endpoint Security extensions, but their presence does not attribute the denial to either one.
The unified log store and relevant vendor data directories were inaccessible to this session.

## Remediation and retention

The endpoint-security administrator should correlate child PID 44869, parent PID 26749 and the exact UTC window in the active products' consoles.
Request the denying product, rule and decision details for the reviewed shell-to-env-to-Codex command chain, then determine the appropriate policy correction or narrowly scoped approved rule.
After that correction, repeat one managed launch on the verified runtime and require an exact managed SessionStart receipt and worker acceptance before running the three-worker workload.
Increasing Multplx's startup timeout does not address this confirmed denial.
No runtime change that routes around the denial was made.

All raw events, complete version-only command, helper sources/binary, controls, source-reference snapshots and an IT handoff remain in `PRIVATE_FOLLOWUP` outside the checkout.
The private manifest hashes those files and the provenance index maps the reviewed [JSON](2026-11-30-endpoint-denial.json) to the original event lines.
This report and its reviewed JSON contain no private host paths, complete commands, credentials or unrelated conversation history.
