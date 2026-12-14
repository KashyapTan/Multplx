---
workflow_version: 2
name: new-feature
description: Agree on an approach and specification before implementing the feature.
stages:
  - id: ideate
    title: Agree on the approach
    type: interactive
    gate: approve
    output: data/{run}/approach.md
  - id: spec
    title: Specify the change
    type: agent
    executor: sub-agent-session
    assignment: researcher
    brief_from: [ideate]
    gate: approve
    output: data/{run}/spec.md
  - id: implement
    title: Implement and verify
    type: agent
    executor: sub-agent-session
    assignment: implementer
    fresh_session: true
    brief_from: [spec]
    gate: auto
    contract: local-commits
    output: data/{run}/implementation.md
---

## ideate

Discuss {input}, alternatives and tradeoffs with the user.
Record the approved approach as {output}.

## spec

Describe the accepted behavior, affected boundaries, failure handling and verification criteria in {output}.
Obtain approval of the specification before implementation.

## implement

Implement the approved specification in the assigned isolated checkout.
Record local commits, checks, results, limitations and any requested delivery reference in {output}.
Escalate required changes to the specification through the current assignment.
Only humans merge PRs.
