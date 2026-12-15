---
name: task-delivery
description: Return verified implementation or report evidence to the recorded parent.
---

For meaningful changes use `mx_report_status` with one short line and status progress, blocked or failed.
Include the concrete blocker and retained work when applicable.
Do not attach evidence_id to these updates.

For completion, submit `mx_record_evidence` with a concise summary and any limitations.
Implementers supply the full lowercase commit at the assigned checkout's current head and 1 to 32 checks.
Prefix each exact check with its actual outcome, such as `passed: `, `failed: `, `skipped: ` or `unknown: `.
Include the task branch and verified publication reference when applicable.
Use only available, authorized publication capabilities.
Preserve local results when publication is unavailable or uncertain.

Researchers, reviewers and scoped coordinators supply the actual inline report in artifact, up to 65536 bytes.
Preserve sources, alternatives, findings, uncertainties, unresolved questions and original evidence references.
After verification, use the returned evidence_id with `mx_report_status` and status done in the same turn.
The parent validates and accepts the result separately.
An assigned timed hold follows its own runtime reporting path.
