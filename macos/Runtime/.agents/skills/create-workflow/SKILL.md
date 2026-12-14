---
name: create-workflow
description: Describe a reusable workflow and preserve a selected run's stage contracts.
---

For a requested definition, return a version 2 workflow with a name, description and ordered stages.
Give each stage a unique id, title, type, gate, declared output and matching instructions.
Use brief_from for earlier outputs.
Use interactive stages for explicit human choices and agent stages for work.
Keep implementation in a sub-agent-session with a local-commits contract.
Use orchestrator-context for coordination and synthesis.
Keep requested fresh sessions and declared approvals.
Avoid adding gates or publication by default.

For an accepted run, keep the chosen definition and revision fixed.
Pass original inputs and current stage criteria in the brief.
Check outputs and record required human decisions before proceeding.
A request for an HTML plan alone does not select vplan.
Use optional review or planning tools only when explicitly selected and available.
If an obligatory stage, capability or input is missing, report the gap and retain the last verified output.
Do not imply that drafting a workflow registered or executed it.
