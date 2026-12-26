//! Task lanes use facts from the snapshot's session. Reading a board does not
//! need an event request per card or a copy of each worker's report text.
use super::*;

impl State {
    pub(in crate::host) fn project_task_statuses(&self, agents: &mut [Agent]) {
        let mut visible = BTreeMap::new();
        for agent in agents {
            agent.completed_at_ms = None;
            agent.reported_blocker = Some(false);
            agent.pending_application_approval = Some(false);
            visible.insert(agent.target.conversation_id.clone(), (agent, None));
        }

        // The subject of an application review may differ from the requester.
        // Keep stale reviews in Inbox without assigning them to a new task.
        for review in self.pending_reviews() {
            if let Some((agent, _)) = visible.get_mut(&review.origin.conversation_id)
                && !agent.archived
                && !matches!(
                    agent.state.as_str(),
                    "cancelled" | "retired" | "completed" | "failed"
                )
                && same_assignment(&agent.target, review.origin)
            {
                agent.pending_application_approval = Some(true);
            }
        }

        for fact in self.tree.facts() {
            let event = &fact.envelope;
            if !matches!(
                event.kind.as_str(),
                "blocked" | "working" | "failed" | "done"
            ) {
                continue;
            }
            let Some((agent, latest)) = visible.get_mut(&fact.origin.conversation_id) else {
                continue;
            };
            let target = &agent.target;
            if !same_assignment(target, &fact.origin) {
                continue;
            }
            if event.kind == "done"
                && let Some(id) = event.artifact.as_deref()
                && self.tree.completion(target).ok().flatten() == Some(id)
            {
                agent.completed_at_ms = fact_stamp_ns(fact).and_then(timestamp_ms);
            }
            if agent.archived
                || !agent.queue.is_empty()
                || target.turn_id.is_some()
                || !matches!(agent.state.as_str(), "idle" | "blocked")
            {
                continue;
            }
            // Use exactly the event feed's newest-first order. A newer progress
            // report supersedes a blocker even if the user never opened it.
            let order = (fact_stamp_ns(fact), event.message_id.as_str());
            if latest
                .as_ref()
                .is_none_or(|(previous, _)| order > *previous)
            {
                *latest = Some((order, fact));
            }
        }

        for (agent, latest) in visible.into_values() {
            let Some((_, fact)) = latest else { continue };
            let origin = &fact.origin;
            let target = &agent.target;
            agent.reported_blocker = Some(
                fact.envelope.kind == "blocked"
                    && !fact.envelope.summary.is_empty()
                    && origin.owner_id == target.owner_id
                    && origin.epoch == target.epoch
                    && origin.execution_id == target.execution_id
                    && origin.session_id == target.session_id
                    && matches!(self.history.reporter(fact), Some(Reporter::Agent))
                    && matches!(self.tree.completion(target), Ok(None)),
            );
        }
    }
}
