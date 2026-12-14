---
workflow_version: 2
name: upstream-sync
description: Review upstream changes and reimplement approved fixes in the assigned project.
stages:
  - id: fetch
    title: Establish the review range
    type: agent
    executor: sub-agent-session
    assignment: researcher
    gate: auto
    output: data/{run}/changes.md
  - id: triage
    title: Classify changes
    type: agent
    executor: sub-agent-session
    assignment: researcher
    brief_from: [fetch]
    gate: auto
    output: data/{run}/triage.md
  - id: review
    title: Decide which changes to port
    type: interactive
    gate: approve
    output: data/{run}/approved.md
  - id: port
    title: Reimplement approved changes
    type: agent
    executor: sub-agent-session
    assignment: sub-orchestrator
    fresh_session: true
    brief_from: [fetch, review]
    gate: auto
    output: data/{run}/port.md
  - id: record
    title: Confirm the completed review
    type: interactive
    gate: approve
    output: data/{run}/approval.md
  - id: advance
    title: Record the reviewed revision
    type: agent
    executor: sub-agent-session
    assignment: implementer
    brief_from: [fetch, review, port, record]
    gate: auto
    output: data/{run}/reviewed.md
    contract: local-commits
---

## fetch

Use the approved source for {input}.
Verify the baseline and upstream head and return the full change list with source references in {output}.
Stop if the range cannot be verified.

## triage

For each commit record the affected paths, proposed port, skip or open question, reason and relevant regression checks in {output}.

## review

Resolve open questions with the user.
Record all decisions against the exact reviewed head in {output}.

## port

Assign only approved fixes and their regression checks to an implementer in the isolated checkout.
Check the original results against all decisions.
Return original and local revisions, results and limitations in {output}.
For an empty selection report that no fixes were selected and make no source change.
Only humans merge PRs.

## record

Verify every change has a disposition and every approved fix is present on the maintained branch.
Obtain explicit approval to advance the project review marker to the reviewed head.
Record that approval in {output}.

## advance

Recheck the approved range and forward ancestry before changing the project's review marker.
Stop on conflicting or stale evidence.
Commit the project record locally and return the revision and checks in {output}.
