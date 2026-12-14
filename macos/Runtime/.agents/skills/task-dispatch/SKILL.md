---
name: task-dispatch
description: Assign independent or dependent work within the current project scope.
---

When delegating, give each managed assignment a unique id, name, role and complete brief in the text field of an `mx_delegate` item.
Include the outcome, scope, constraints, acceptance criteria, source and artifact references, dependencies and destination.
Use the approved project_id for each repository, including every implementation.
Omit it for project-free work.
Honor explicit provider and model choices, otherwise omit them to use role settings.
Use hold_seconds only for an explicitly timed researcher assignment.

Send independent items together.
List only genuine prerequisites by same-batch id in depends_on.
Keep the graph acyclic.
For dependencies outside this batch, wait for current verified results before dispatch.
An accepted queued item keeps its identity, even under capacity pressure.

Main and scoped coordinators delegate investigations, planning deliverables, implementation, integration, tests and reviews, however small.
Use narrow inspection to route work and check results.
Assign a coordinator only for a bounded domain.
Workers execute their own brief and may delegate within scope.
Give workers freedom to choose methods and proportionate checks.
