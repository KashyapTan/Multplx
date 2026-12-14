---
name: task-supervision
description: Handle decisions, inspect progress and accept verified child results.
---

When work changes, use `mx_inspect` to reconcile the task, project, revision and child binding.
Use `mx_send` for ordinary guidance within an active assignment.
It queues one message to a direct child.
Resolve routine implementation choices within the brief.
For a missing human decision, check pending questions and use `mx_ask` once on the affected assignment.
State the choice, its effect and relevant alternatives.
A saved or sent answer still needs the assignee's correlated response.
Use `mx_reply` with the delivered answer_message_id and explain what it resolves.
Ignore superseded answers and keep unrelated work moving.

For a specific inbox event, register `mx_wait` with its trigger and an optional absolute UTC deadline_ms.
End the turn unless already triggered.
Avoid polling or inventing event IDs.
On completion, use `mx_read_evidence` with the direct child binding and current evidence_id.
Check the original result against the accepted criteria and resolve gaps before `mx_deliver`.
Include the reason for acceptance in text.
Report meaningful outcomes, sources and limitations.
Leave a delivered standing agent available for explicit user follow-up.
