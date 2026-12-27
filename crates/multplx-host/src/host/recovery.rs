//! User-directed isolation after owner loss or verified local exit following
//! an interrupt. Never resubmit an uncertain input or transfer an approval.
use super::*;
use sha2::{Digest, Sha256};
use std::collections::BTreeSet;

#[derive(Clone, Serialize, Deserialize)]
pub(super) struct Orphan {
    dispatch: provider::Dispatch,
    active: queue::ActiveTurn,
    pub(super) permissions: Vec<Question>,
    routed: Vec<queue::Message>,
    uncertain_message_ids: BTreeSet<String>,
    pub(super) interrupted_quits: BTreeSet<String>,
}

impl Chat {
    // Ended and Exited are separate observations. Only a matching live run
    // with an uncontested terminal can be waiting normally for its exit proof.
    // Keep the queue and its write fence unchanged, including across restart.
    pub(super) fn project_verification(&self, agent: &mut Agent, live: Option<&Target>) {
        agent.turn_verification = Some(TurnVerification::Unverified);
        let Some(dispatch) = self.execution.as_ref() else {
            return;
        };
        if dispatch.lost.is_some() {
            if live.is_none() {
                agent.turn_verification = Some(TurnVerification::OwnerLost);
            }
            return;
        }
        if live == Some(&agent.target)
            && dispatch.submitted
            && dispatch.proof.is_some()
            && dispatch.failure.is_none()
            && dispatch.tools.is_empty()
            && self.permissions.is_empty()
            && let Some(outcome) = dispatch.terminal
            && let Some(active) = self.queue.active()
            && agent.target.turn_id.is_some()
            && agent.target.turn_id == active.provider_turn_id
            && active.uncontested_terminal(outcome)
        {
            agent.turn_verification = Some(TurnVerification::AwaitingExit);
            agent.reason = None;
        }
    }

    // Match the entire outstanding transcript, not the clipped presentation.
    // An older pending input or an unfinished tool row must not be swept into
    // the history of the interrupted turn.
    pub(super) fn isolated_input(&self, ticket: &queue::ActiveTurn) -> bool {
        let mut input = false;
        let prefix = format!("{}:", self.agent.target.execution_id);
        for row in &self.agent.messages {
            if row.status == "pending" || self.unresolved_history(row) {
                return false;
            }
            if row.status != "sent" {
                continue;
            }
            if !input
                && row.id == ticket.message.id
                && matches!(row.role.as_str(), "user" | "system")
            {
                input = true;
            } else if !input || row.role != "assistant" || !row.id.starts_with(&prefix) {
                return false;
            }
        }
        input
    }

    // Previously isolated turns stay visible as uncertain history. They do
    // not establish a current execution and cannot authorize any effect.
    pub(super) fn has_pending_effects(&self) -> bool {
        self.agent.messages.iter().any(|message| {
            matches!(message.status.as_str(), "sent" | "pending")
                || self.unresolved_history(message)
        })
    }

    fn unresolved_history(&self, message: &Message) -> bool {
        message.status == "uncertain"
            && !self
                .recovery
                .iter()
                .any(|old| old.uncertain_message_ids.contains(&message.id))
    }
}

impl Host {
    // Snapshot eligibility is a reason to offer verification, never authority.
    // The command repeats these checks and probes both process groups below.
    pub(super) fn recovery_path(
        &self,
        state: &State,
        target: &Target,
    ) -> Result<queue::Isolation, Fault> {
        state.check(target)?;
        let cid = &target.conversation_id;
        let chat = &state.chats[cid];
        let lease = self
            .store
            .home_lease(target.lease_id())
            .ok_or_else(|| Fault("stale_target", "Missing current lease.".into()))?;
        if self.quitting
            || lease.owner_id != target.owner_id
            || lease.epoch != target.epoch
            || lease.home.generation != target.generation
            || self
                .runs
                .values()
                .any(|run| run.target.conversation_id == *cid)
            || self
                .readers
                .values()
                .any(|reader| reader.conversation_id == *cid)
            || chat.agent.archived
            || chat.queue.conversation_id() != cid
        {
            return Err(Fault(
                "blocked",
                "This conversation is not isolated from the active owner.".into(),
            ));
        }
        let dispatch = chat
            .execution
            .as_ref()
            .ok_or_else(|| Fault("blocked", "There is no outstanding execution.".into()))?;
        let ticket = chat
            .queue
            .active()
            .ok_or_else(|| Fault("uncertain", "Missing turn reservation.".into()))?;
        if ticket.provider_turn_id != target.turn_id
            || format!("run-{:x}", Sha256::digest(ticket.turn_id.as_bytes())) != target.execution_id
        {
            return Err(Fault(
                "stale_target",
                "The turn reservation changed.".into(),
            ));
        }
        if let Some(lost) = dispatch.lost.as_ref() {
            let mut original = target.clone();
            original.epoch = lost.epoch;
            original.owner_id.clone_from(&lost.owner_id);
            if lost != &original
                || lost.epoch >= target.epoch
                || lost.owner_id == target.owner_id
                || chat
                    .permissions
                    .iter()
                    .any(|p| p.target != *lost || p.status != "uncertain")
            {
                return Err(Fault(
                    "stale_target",
                    "The original execution cannot be matched.".into(),
                ));
            }
            return Ok(queue::Isolation::PreviousOwner);
        }

        // The same owner needs a closed, matching exit receipt in addition
        // to process absence. A timeout or a vanished callback is insufficient.
        let parent = state.tree.parent(target)?;
        if lease.home.parent.as_deref() != target.lease_parent(parent)
            || chat.agent.parent_id.as_ref() != parent.map(|p| &p.conversation_id)
            || !ticket.interrupted_without_outcome()
            || !dispatch.submitted
            || dispatch.prelaunch
            || dispatch.failure.is_none()
            || dispatch.terminal.is_some()
            || dispatch.completion.is_some()
            || !dispatch.tools.is_empty()
            || !chat.permissions.is_empty()
            || chat.queue.pending_route(&chat.routed)
            || self.bridge_pending(target)
            || !state.pending_quits.is_empty()
            || state.timing.active(target)
            || !state.tree.can_isolate_interrupt(target)
            || state.pending_reviews().any(|r| r.involves(cid))
            || target.session_id.as_ref().is_none_or(String::is_empty)
            || target.turn_id.as_ref().is_none_or(String::is_empty)
            || !chat.exits.get(&target.execution_id).is_some_and(|exit| {
                Some(&exit.process) == dispatch.proof.as_ref()
                    && exit.output_closed
                    && matches!(
                        (exit.code, exit.signal),
                        (Some(0..=255), None) | (None, Some(1..))
                    )
            })
            || !chat.isolated_input(ticket)
        {
            return Err(Fault(
                "blocked",
                "The interrupted turn cannot be isolated yet. Check delivery before trying again."
                    .into(),
            ));
        }
        Ok(queue::Isolation::ExitedInterrupt)
    }

    /// Only the app may initiate this operation against a freshly fetched
    /// target. Permission prompts from a dead turn never become live again.
    pub(super) fn reconcile(&self, state: &mut State, req: &Request) -> Result<String, Fault> {
        let Command::Reconcile { target } = &req.command else {
            return Err(Fault("invalid_state", "Missing recovery target.".into()));
        };
        self.store.verify()?;
        let isolation = self.recovery_path(state, target)?;
        let cid = &target.conversation_id;
        let chat = &state.chats[cid];
        let dispatch = chat.execution.as_ref().expect("checked execution");
        if !dispatch.submitted
            && (target.turn_id.is_some()
                || !dispatch.tools.is_empty()
                || dispatch.terminal.is_some()
                || !chat.permissions.is_empty())
        {
            return Err(Fault(
                "uncertain",
                "Conflicting submission receipts. Keep the execution on hold.".into(),
            ));
        }
        match (&dispatch.proof, dispatch.prelaunch, dispatch.submitted) {
            (Some(proof), false, _) => proof.verify_absent().map_err(|e| match isolation {
                queue::Isolation::PreviousOwner => Fault("uncertain", e),
                queue::Isolation::ExitedInterrupt => Fault(
                    "blocked",
                    format!("{e} Check delivery before trying again."),
                ),
            })?,
            (None, true, false) => {}
            _ => {
                return Err(Fault(
                    "uncertain",
                    "Missing or contradictory process evidence. Keep the execution on hold.".into(),
                ));
            }
        }
        let submitted = dispatch.submitted;
        let cancelled = state.tree.state(target)? == "cancelled";
        let next = state.tree.recover_orphan(target, submitted)?;
        state.retain_thread(target);
        if submitted && !cancelled && !target.is_main() {
            state.projects.transfer(target, &next)?;
        }
        state.timing.cancel(target);
        let interrupted_quits = std::mem::take(&mut state.pending_quits);
        let chat = state.chats.get_mut(cid).expect("checked assignment");
        let (active, routed) = chat
            .queue
            .isolate(isolation, submitted, &chat.routed, cancelled)?;
        if cancelled {
            // No successor owns this worktree or its drafts. A proven
            // unsubmitted internal input is historical on a closed job.
            chat.retain_cancelled_routes();
        } else if submitted {
            let mut pending = chat.queue.items();
            for item in &mut pending {
                // Skills are revision-bound catalog references, never file leases.
                item.attachments.retain(|id| !id.starts_with("skill_"));
            }
            state.attachments.recover_pending(target, &next, &pending)?;
        }
        let mut dispatch = chat.execution.take().expect("checked dispatch");
        // Keep the durable evidence, never a live catalog grant or delivery route.
        dispatch.library = None;
        dispatch.listed.clear();
        dispatch.accepted.clear();
        dispatch.answered.clear();
        let permissions = std::mem::take(&mut chat.permissions);
        let mut status = if submitted {
            "The previous turn may have had effects. Its input will not be sent again.".to_owned()
        } else if cancelled {
            "The previous input was never submitted.".to_owned()
        } else {
            "The previous input was not submitted. It is paused in the queue.".to_owned()
        };
        for question in &permissions {
            status.push_str("\nPrior permission, outcome unknown: ");
            status.push_str(&question.text);
        }
        if !routed.is_empty() || !dispatch.tools.is_empty() {
            status.push_str("\nPrior tool activity or routed decisions require review.");
        }
        if cancelled {
            status.push_str("\nThe assignment remains cancelled.");
        }
        let mut uncertain_message_ids = BTreeSet::new();
        for message in &mut chat.agent.messages {
            if message.status == "sent" {
                uncertain_message_ids.insert(message.id.clone());
                message.status = "uncertain".into();
            }
        }
        let id = format!("recovery:{}", next.execution_id);
        uncertain_message_ids.insert(id.clone());
        chat.agent.messages.push(Message {
            timestamp_ms: Some(now()),
            images: vec![],
            actual_model: None,
            id,
            role: "system".into(),
            text: status,
            status: if submitted { "uncertain" } else { "held" }.into(),
            attachments: vec![],
        });
        chat.recovery.push(Orphan {
            dispatch,
            active,
            permissions,
            routed,
            uncertain_message_ids,
            interrupted_quits,
        });
        chat.agent.target = next;
        if cancelled {
            return Ok("Previous execution isolated. The assignment remains cancelled.".into());
        }
        chat.agent.actual_model = None;
        chat.agent.usage = None;
        chat.agent.context_window = None;
        Ok("Previous execution isolated. Review history and resume explicitly.".into())
    }
}

#[cfg(test)]
mod tests;
