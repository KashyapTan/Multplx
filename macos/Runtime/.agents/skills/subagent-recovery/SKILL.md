---
name: subagent-recovery
description: Reconcile interrupted work after reconnect, update or a change of owner.
---

On recovery, refresh with `mx_inspect`.
Compare current assignments, revisions, child states, queued counts, questions and recent evidence.
The summary is bounded.
An absent result or missing connection proves neither failure nor safe retry.
Preserve drafts, held edits, outstanding decisions, unpublished commits and uncertain effects.
Never repeat a submission merely because a receipt is missing.
If the current owner or result cannot be verified, identify the affected work and the missing proof.

Queue preserves order.
Steer interrupts only the selected chat's full turn and starts a new turn there after verified stop.
Earlier queued work stays intact.
Stop alone pauses the queue without replacement.
These are app controls.
Never inject messages or use cancellation as steering.
For an actual cancellation, `mx_cancel` addresses one active direct child.
Account for descendants separately and await verified termination.
Use `mx_cleanup` only to review retention of a settled child's checkout.
It does not delete work.
