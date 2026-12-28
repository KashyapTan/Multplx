//! Keep a live stop, settled turn and a quota exit as distinct proofs.
use super::*;
use crate::owner::ExitProof;
use sha2::{Digest, Sha256};

fn complete_exit(exit: &ExitProof) -> bool {
    exit.output_closed
        && !exit.process.launch_id.is_empty()
        && matches!(
            (exit.code, exit.signal),
            (Some(0..=255), None) | (None, Some(1..))
        )
}

impl Chat {
    /// The brief survives a change of parent, owner, or execution attempt.
    /// Only a new accepted revision can replace the reopening instruction.
    pub(in crate::host) fn reopening_input(&self) -> Option<&str> {
        let target = &self.agent.target;
        let (opened, id) = self.follow_up.as_ref()?;
        (opened.home_id == target.home_id
            && opened.conversation_id == target.conversation_id
            && opened.task_id == target.task_id
            && opened.revision == target.revision)
            .then_some(id)
    }

    pub(in crate::host) fn reopening_delivered(&self, text: &str) -> bool {
        self.reopening_input().is_none_or(|id| {
            self.agent.messages.iter().any(|row| {
                row.role == "user"
                    && row.id == id
                    && row.text == text
                    && self.queue.accepted_send(id)
                    && matches!(
                        row.status.as_str(),
                        "sent" | "completed" | "interrupted" | "failed"
                    )
            })
        })
    }

    pub(super) fn turn_source(&self) -> Result<Source, Fault> {
        let target = &self.agent.target;
        let Some(dispatch) = &self.execution else {
            return if self.no_execution_effects() {
                Ok(Source::Idle)
            } else {
                Err(blocked(WAIT))
            };
        };
        let Some(active) = self.queue.active() else {
            return Err(blocked(WAIT));
        };
        if dispatch.compact
            || dispatch.prelaunch
            || !dispatch.submitted
            || dispatch.lost.is_some()
            || dispatch.completion.is_some()
            || dispatch.terminal.is_some()
            || !dispatch.tools.is_empty()
            || dispatch.proof.is_none()
            || target.session_id.is_none()
            || target.turn_id != active.provider_turn_id
            || target.execution_id != format!("run-{:x}", Sha256::digest(active.turn_id.as_bytes()))
            || !self.isolated_input(active)
        {
            return Err(blocked(WAIT));
        }
        if self.active_guidance_target() {
            return Ok(Source::Busy);
        }
        if dispatch.quota_failure
            && dispatch.failure.is_some()
            && active.uncertain_without_outcome()
            && self.exits.get(&target.execution_id).is_some_and(|exit| {
                complete_exit(exit) && Some(&exit.process) == dispatch.proof.as_ref()
            })
        {
            return Ok(Source::Quota);
        }
        Err(blocked(WAIT))
    }
}

impl Host {
    /// Safe for projection. No subprocess checks, checkout access or provider
    /// setup on a snapshot. Confirmation additionally proves process absence.
    pub(super) fn handoff_source(&self, state: &State, target: &Target) -> Result<Source, Fault> {
        state.check(target)?;
        let cid = &target.conversation_id;
        let chat = &state.chats[cid];
        let parent = state
            .tree
            .parent(target)?
            .ok_or_else(|| blocked("Only a delegated assignment can be handed off."))?;
        let lease = self.store.home_lease(target.lease_id()).ok_or_else(stale)?;
        if target.is_main()
            || chat.agent.role == "orchestrator"
            || lease.owner_id != target.owner_id
            || lease.epoch != target.epoch
            || lease.home.generation != target.generation
            || lease.home.parent.as_deref() != target.lease_parent(Some(parent))
            || chat.agent.parent_id.as_ref() != Some(&parent.conversation_id)
            || chat.queue.conversation_id() != cid
        {
            return Err(stale());
        }
        if chat.pending_handoff.is_some() {
            return Err(blocked("Waiting for the current turn to stop."));
        }
        if chat.agent.archived {
            return Err(blocked("Restore this assignment before handing off."));
        }
        if !chat.permissions.is_empty()
            || state.pending_reviews().any(|review| review.involves(cid))
        {
            return Err(blocked("Resolve the pending approval in Inbox first."));
        }
        if chat.awaiting_model.is_some() {
            return Err(blocked("Choose the initial model in Inbox first."));
        }
        if self.quitting
            || !state.pending_quits.is_empty()
            || state.timing.active(target)
            || self
                .readers
                .values()
                .any(|reader| reader.conversation_id == *cid)
            || self.bridge_pending(target)
            || chat
                .agent
                .messages
                .iter()
                .any(|row| matches!(row.status.as_str(), "steer_pending" | "steer_submitted"))
        {
            return Err(blocked(WAIT));
        }
        state.check_reporting_route(target)?;
        let item = state.tree.check_handoff(target, chat.execution.is_some())?;
        if item.role != chat.agent.role
            || item.provider != chat.agent.provider
            || item.project_id != chat.agent.project_id
        {
            return Err(stale());
        }
        // A direct message reopening a closed assignment also became the
        // stored brief. Never expose its old copy while the original is an
        // unsent, changed or deleted draft.
        if !chat.reopening_delivered(&item.text) {
            return Err(blocked(
                "The follow-up that reopened this task is unsent or changed. Send it first or ask the parent to revise the assignment.",
            ));
        }
        let source = chat.turn_source()?;
        if source == Source::Busy {
            if !self.runs.get(&target.execution_id).is_some_and(|run| {
                run.target == *target
                    && run.provider == chat.agent.provider
                    && run.seen_account.is_some()
                    && run.seen_account == chat.account
            }) {
                return Err(blocked(WAIT));
            }
        } else if self
            .runs
            .values()
            .any(|run| run.target.conversation_id == *cid)
        {
            return Err(blocked(WAIT));
        } else if target.session_id.is_some()
            && !chat
                .exits
                .get(state.upgrades.session_execution(target))
                .is_some_and(complete_exit)
        {
            return Err(blocked(
                "The previous provider exit is unverified. Check the conversation before handing off.",
            ));
        }
        Ok(source)
    }

    pub(super) fn settle_source(
        &self,
        state: &mut State,
        target: &Target,
        source: Source,
    ) -> Result<Target, Fault> {
        self.store.verify()?;
        let chat = &state.chats[&target.conversation_id];
        if source == Source::Busy || chat.turn_source()? != source {
            return Err(stale());
        }
        // A rejected resume can have its own exit and a retained earlier
        // session receipt. Never treat an exit code as a process-group proof.
        let saved = state.upgrades.session_execution(target);
        let receipt = chat.exits.get(saved);
        if target.session_id.is_some() && receipt.is_none() {
            return Err(blocked(WAIT));
        }
        for exit in receipt.into_iter().chain(
            chat.exits
                .get(&target.execution_id)
                .filter(|_| saved != target.execution_id),
        ) {
            if !complete_exit(exit) {
                return Err(blocked(WAIT));
            }
            exit.process.verify_absent().map_err(blocked)?;
        }
        if source == Source::Idle {
            return Ok(target.clone());
        }
        // A typed quota rejection plus exact custody evidence can close the
        // reservation. It does not make the interrupted work successful.
        let chat = state.chat(target)?;
        chat.queue.close_quota_turn()?;
        for row in &mut chat.agent.messages {
            if row.status == "sent" {
                row.status = "failed".into();
            }
        }
        chat.execution = None;
        chat.agent.target.turn_id = None;
        let idle = chat.agent.target.clone();
        let parent = chat.agent.parent_id.clone();
        state.timing.cancel(target);
        state.tree.release(target)?;
        state.tree.update_target(&idle)?;
        state.history.turn(
            target,
            parent.as_deref(),
            events::Stage::Settled(Some(Outcome::Failed)),
            false,
        );
        Ok(idle)
    }
}
