//! Isolate a lost owner or a verified local exit with an unknown outcome.
//! Never resubmit an uncertain input or transfer an approval.
use super::*;
use crate::providers::Error;
use sha2::{Digest, Sha256};
use std::collections::BTreeSet;

/// Durable classification from the provider boundary. Display text is never
/// authority to unlock an execution, including on pre-classification saves.
#[derive(Clone, Copy, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub(super) enum DeliveryFailure {
    Oversize,
    Connection,
    BeforeAck,
}

impl DeliveryFailure {
    pub(super) fn from_error(error: Error, started: bool) -> Option<Self> {
        let kind = match error {
            // A model can reject a file even after the format passed local
            // checks. Require a verified exit and explicit recovery as usual.
            Error::Unsupported if !started => return Some(Self::BeforeAck),
            Error::Oversize => Self::Oversize,
            Error::Transport
            | Error::Protocol
            | Error::Timeout
            | Error::Uncertain
            | Error::Outage => Self::Connection,
            _ => return None,
        };
        Some(if started { kind } else { Self::BeforeAck })
    }
}

#[derive(Clone, Serialize, Deserialize)]
pub(super) struct Orphan {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    origin: Option<(String, Target)>,
    dispatch: provider::Dispatch,
    active: queue::ActiveTurn,
    pub(super) permissions: Vec<Question>,
    routed: Vec<queue::Message>,
    uncertain_message_ids: BTreeSet<String>,
    pub(super) interrupted_quits: BTreeSet<String>,
}

impl Chat {
    pub(super) fn recovered_submission(&self) -> bool {
        self.recovery.iter().any(|r| r.dispatch.submitted)
    }

    // Ended and Exited are separate observations. Only a matching live run
    // with an uncontested terminal can be waiting normally for its exit proof.
    // Keep the queue and its write fence unchanged, including across restart.
    pub(super) fn project_verification(&self, agent: &mut Agent, live: Option<&Target>) {
        agent.turn_verification = Some(TurnVerification::Unverified);
        let Some(dispatch) = self.execution.as_ref() else {
            return;
        };
        if dispatch.lost.is_some() {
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
        self.isolated_rows(ticket, &BTreeSet::new())
    }

    /// Match each open tool once, on the exact submitted execution. A bare
    /// tool ID, a previous turn's row or a finished row is insufficient.
    fn isolated_rows(&self, ticket: &queue::ActiveTurn, tools: &BTreeSet<String>) -> bool {
        let mut input = false;
        let prefix = format!("{}:", self.agent.target.execution_id);
        let tool_prefix = format!("{prefix}tool:");
        let mut unmatched: BTreeSet<_> = tools.iter().map(String::as_str).collect();
        for row in &self.agent.messages {
            if matches!(
                row.status.as_str(),
                "pending" | "steer_pending" | "steer_submitted"
            ) || self.unresolved_history(row)
            {
                return false;
            }
            if row.status != "sent" {
                continue;
            }
            if !input
                && row.id == ticket.message.id
                && row.text == ticket.message.text
                && row.attachments == ticket.message.attachments
                && row.role
                    == if self.routed.contains(&row.id) {
                        "system"
                    } else {
                        "user"
                    }
            {
                input = true;
            } else if input
                && row.role == "system"
                && let Some(id) = row.id.strip_prefix(&tool_prefix)
                && !id.trim().is_empty()
                && unmatched.remove(id)
            {
                continue;
            } else if !input || row.role != "assistant" || !row.id.starts_with(&prefix) {
                return false;
            }
        }
        input && unmatched.is_empty()
    }

    fn matching_exit(&self, dispatch: &provider::Dispatch) -> bool {
        self.exits
            .get(&self.agent.target.execution_id)
            .is_some_and(|exit| {
                Some(&exit.process) == dispatch.proof.as_ref()
                    && exit.output_closed
                    && matches!(
                        (exit.code, exit.signal),
                        (Some(0..=255), None) | (None, Some(1..))
                    )
            })
    }

    /// Before Started, the only execution history is the exact input logged
    /// before writing to the provider. Missing turn IDs alone prove nothing.
    fn awaiting_start(&self, ticket: &queue::ActiveTurn) -> bool {
        let id = &ticket.message.id;
        let prefix = format!("{}:", self.agent.target.execution_id);
        ticket.unacknowledged_exit()
            && self.queue.routed(id) == Some(self.routed.contains(id))
            && self
                .agent
                .messages
                .last()
                .is_some_and(|m| m.id == *id && m.status == "sent")
            && !self
                .agent
                .messages
                .iter()
                .any(|m| m.id.starts_with(&prefix))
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
        // An owner change cannot make contradictory evidence trustworthy.
        // A genuine crash can leave no exit receipt at all. In that case the
        // explicit previous-owner path still verifies both process groups.
        if (chat.exits.contains_key(&target.execution_id) && !chat.matching_exit(dispatch))
            || (dispatch.proof.is_some() == dispatch.prelaunch)
            || (dispatch.prelaunch && dispatch.submitted)
            || (!dispatch.tools.is_empty()
                && (target.turn_id.as_ref().is_none_or(String::is_empty)
                    || target.session_id.as_ref().is_none_or(String::is_empty)
                    || !chat.isolated_rows(ticket, &dispatch.tools)))
        {
            return Err(Fault(
                "uncertain",
                "The previous session's records don't match. Check its activity before continuing."
                    .into(),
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
        let before_ack = matches!(dispatch.delivery_failure, Some(DeliveryFailure::BeforeAck));
        let interrupted = ticket.interrupted_without_outcome();
        // Earlier hosts retained the unfinished tool set and its transcript
        // but did not classify the transport failure. Match both below.
        let failed = ticket.failed_without_outcome()
            && (dispatch.delivery_failure.is_some() || !dispatch.tools.is_empty());
        let matching_turn = if before_ack {
            dispatch.tools.is_empty() && chat.awaiting_start(ticket)
        } else {
            (interrupted || failed) && target.turn_id.as_ref().is_some_and(|id| !id.is_empty())
        };
        if lease.home.parent.as_deref() != target.lease_parent(parent)
            || chat.agent.parent_id.as_ref() != parent.map(|p| &p.conversation_id)
            || !dispatch.submitted
            || dispatch.prelaunch
            || dispatch.compact
            || dispatch.failure.is_none()
            || dispatch.terminal.is_some()
            || dispatch.completion.is_some()
            || chat.pending_handoff.is_some()
            || !chat.permissions.is_empty()
            || self.bridge_pending(target)
            || !state.pending_quits.is_empty()
            || state.timing.active(target)
            || !state
                .tree
                .can_isolate_interrupt(target, failed && dispatch.tools.is_empty())
            || state.pending_reviews().any(|r| r.involves(cid))
            || target.session_id.as_ref().is_none_or(String::is_empty)
            || !matching_turn
            || !chat.exits.contains_key(&target.execution_id)
            || (dispatch.tools.is_empty() && !chat.isolated_input(ticket))
            || !state.verified_pending_routes(target)
        {
            return Err(Fault(
                "blocked",
                "The interrupted turn cannot be isolated yet. Check delivery before trying again."
                    .into(),
            ));
        }
        Ok(if before_ack {
            queue::Isolation::ExitedBeforeAck
        } else if interrupted {
            queue::Isolation::ExitedInterrupt
        } else {
            queue::Isolation::ExitedFailure
        })
    }

    /// Called only after the exit commit and removal of the private callback.
    /// Keep the assignment (and its drafts), but retire the failed execution
    /// and provider thread. Only a separate, new input can start another turn.
    pub(super) fn recover_failed_exit(
        &mut self,
        target: &Target,
        retry: bool,
    ) -> Result<(), Fault> {
        let state = self.store.state();
        let Some(chat) = state.chats.get(&target.conversation_id) else {
            return Ok(());
        };
        if chat.execution.as_ref().is_none_or(|dispatch| {
            dispatch.delivery_failure.is_none()
                || dispatch.quota_failure
                || !dispatch.servers.permits_chat()
        }) || chat.queue.paused()
            || chat.queue.has_pending()
            || chat.continued_handoff()
            || !matches!(
                self.recovery_path(state, target),
                Ok(queue::Isolation::ExitedFailure)
            )
            || state.tree.state(target)? != "idle"
        {
            return Ok(());
        }
        self.store.verify()?;
        if chat.exits[&target.execution_id]
            .process
            .verify_absent()
            .is_err()
        {
            // The guard can be awaiting its final wait() when it publishes
            // the exit receipt. Recheck once on the serialized host loop.
            // Remaining uncertainty requires a fresh explicit verification.
            if retry {
                self.pending_exit_checks
                    .push_back((Instant::now() + Duration::from_millis(250), target.clone()));
            }
            return Ok(());
        }
        let mut next = state.clone();
        let fresh = next.tree.recover_orphan(target, false)?;
        next.retain_thread(target);
        next.timing.cancel(target);
        next.history.turn(
            target,
            chat.agent.parent_id.as_deref(),
            events::Stage::Settled(Some(Outcome::Interrupted)),
            false,
        );
        let chat = next.chat(target)?;
        let active = chat.queue.close_failed_exit()?;
        chat.record_recovery(fresh, active, vec![], BTreeSet::new(), false);
        self.store.commit(next)?;
        self.schedule = true;
        Ok(())
    }

    pub(super) fn recheck_failed_exits(&mut self) -> Result<(), Fault> {
        while self
            .pending_exit_checks
            .front()
            .is_some_and(|(when, _)| *when <= Instant::now())
        {
            let (_, target) = self.pending_exit_checks.pop_front().expect("due check");
            self.recover_failed_exit(&target, false)?;
        }
        Ok(())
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
                queue::Isolation::ExitedInterrupt
                | queue::Isolation::ExitedFailure
                | queue::Isolation::ExitedBeforeAck => Fault(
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
        // Never redirect a routed message to a successor. For a verified local
        // exit, retain the assignment only for intact, proven notifications.
        let keep_notices =
            isolation != queue::Isolation::PreviousOwner && chat.queue.pending_route(&chat.routed);
        let replace_attempt = submitted && !keep_notices;
        let next = state.tree.recover_orphan(target, replace_attempt)?;
        state.retain_thread(target);
        if replace_attempt && !cancelled && !target.is_main() && !target.is_side_chat() {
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
        } else if replace_attempt {
            let mut pending = chat.queue.items();
            for item in &mut pending {
                // Skills are revision-bound catalog references, never file leases.
                item.attachments.retain(|id| !id.starts_with("skill_"));
            }
            state.attachments.recover_pending(target, &next, &pending)?;
        }
        chat.record_recovery(next, active, routed, interrupted_quits, cancelled);
        Ok(if cancelled {
            "The previous session is closed. The assignment remains cancelled."
        } else {
            "Conversation recovered. Review any changes before resuming the queue."
        }
        .into())
    }
}

impl Chat {
    fn record_recovery(
        &mut self,
        next: Target,
        active: queue::ActiveTurn,
        routed: Vec<queue::Message>,
        interrupted_quits: BTreeSet<String>,
        cancelled: bool,
    ) {
        let mut dispatch = self.execution.take().expect("checked dispatch");
        let submitted = dispatch.submitted;
        let original = dispatch
            .lost
            .clone()
            .unwrap_or_else(|| self.agent.target.clone());
        // Keep the durable evidence, never a live catalog grant or delivery route.
        dispatch.library = None;
        dispatch.listed.clear();
        dispatch.accepted.clear();
        dispatch.answered.clear();
        let permissions = std::mem::take(&mut self.permissions);
        let mut status = if submitted {
            let reason = match dispatch.delivery_failure {
                Some(DeliveryFailure::Oversize) => {
                    "The provider's reply was too large to display. Multplx couldn't confirm the result."
                }
                Some(DeliveryFailure::BeforeAck) => {
                    "The provider stopped before confirming whether it received your message."
                }
                _ => "The provider stopped before Multplx could confirm the result.",
            };
            format!(
                "{reason} Review any changes before repeating a request. Multplx won't resend this turn."
            )
        } else if cancelled {
            "The previous input was never submitted.".to_owned()
        } else {
            "The previous input was not submitted. It is paused in the queue.".to_owned()
        };
        for question in &permissions {
            status.push_str("\nPrior permission, outcome unknown: ");
            status.push_str(&question.text);
        }
        if !dispatch.tools.is_empty() {
            status.push_str("\nThe outcome of unfinished tools is unknown.");
        }
        if !routed.is_empty() {
            status.push_str("\nReview the previous decisions before continuing.");
        }
        if cancelled {
            status.push_str("\nThe assignment remains cancelled.");
        } else if !self.queue.paused() {
            status.push_str("\nYour next message will start a fresh provider session.");
        }
        let mut uncertain_message_ids = BTreeSet::new();
        for message in &mut self.agent.messages {
            if message.status == "sent" {
                uncertain_message_ids.insert(message.id.clone());
                message.status = "uncertain".into();
            }
        }
        let id = format!("recovery:{}", next.execution_id);
        uncertain_message_ids.insert(id.clone());
        self.agent.messages.push(Message {
            timestamp_ms: Some(now()),
            images: vec![],
            actual_model: None,
            id,
            role: "system".into(),
            text: status,
            status: if submitted { "uncertain" } else { "held" }.into(),
            attachments: vec![],
        });
        self.recovery.push(Orphan {
            origin: Some((self.agent.provider.clone(), original)),
            dispatch,
            active,
            permissions,
            routed,
            uncertain_message_ids,
            interrupted_quits,
        });
        self.agent.target = next;
        if cancelled {
            return;
        }
        self.usage_cache = None;
        self.agent.actual_model = None;
        self.agent.usage = None;
        self.agent.context_window = None;
        self.agent.reason = None;
        self.agent.needs_session_recovery = false;
        self.agent.can_steer = false;
        self.agent.can_interrupt_and_follow_up = false;
    }
}

#[cfg(test)]
pub(super) mod tests;
