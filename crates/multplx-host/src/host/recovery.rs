//! User-directed isolation of an orphaned turn. A new owner never resubmits
//! an uncertain input or attributes the old approval to a new execution.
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

    // Previously isolated turns stay visible as uncertain history. They do
    // not establish a current execution and cannot authorize any effect.
    pub(super) fn has_pending_effects(&self) -> bool {
        self.agent.messages.iter().any(|message| {
            matches!(message.status.as_str(), "sent" | "pending")
                || (message.status == "uncertain"
                    && !self
                        .recovery
                        .iter()
                        .any(|old| old.uncertain_message_ids.contains(&message.id)))
        })
    }
}

impl Host {
    /// Only the app may initiate this operation against a freshly fetched
    /// target. Permission prompts from a dead turn never become live again.
    pub(super) fn reconcile(&self, state: &mut State, req: &Request) -> Result<String, Fault> {
        let Command::Reconcile { target } = &req.command else {
            return Err(Fault("invalid_state", "Missing recovery target.".into()));
        };
        self.store.verify()?;
        state.check(target)?;
        let cid = &target.conversation_id;
        let chat = &state.chats[cid];
        let lease = self
            .store
            .home_lease(&target.home_id)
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
        let lost = dispatch.lost.as_ref().ok_or_else(|| {
            Fault(
                "blocked",
                "This execution still belongs to the current owner.".into(),
            )
        })?;
        let mut original = target.clone();
        original.epoch = lost.epoch;
        original.owner_id.clone_from(&lost.owner_id);
        let ticket = chat
            .queue
            .active()
            .ok_or_else(|| Fault("uncertain", "Missing turn reservation.".into()))?;
        if lost != &original
            || lost.epoch >= target.epoch
            || lost.owner_id == target.owner_id
            || ticket.provider_turn_id != lost.turn_id
            || format!("run-{:x}", Sha256::digest(ticket.turn_id.as_bytes())) != lost.execution_id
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
        if !dispatch.submitted
            && (lost.turn_id.is_some()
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
            (Some(proof), false, _) => proof.verify_absent().map_err(|e| Fault("uncertain", e))?,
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
        if submitted && !cancelled && cid != MAIN {
            state.projects.transfer(target, &next)?;
        }
        state.timing.cancel(target);
        let interrupted_quits = std::mem::take(&mut state.pending_quits);
        let chat = state.chats.get_mut(cid).expect("checked assignment");
        let (active, routed) = chat.queue.isolate(submitted, &chat.routed, cancelled)?;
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
        let dispatch = chat.execution.take().expect("checked dispatch");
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
        Ok("Previous execution isolated. Review history and resume explicitly.".into())
    }
}

#[cfg(test)]
mod tests;
