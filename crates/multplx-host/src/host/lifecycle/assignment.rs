//! Presentation is independent of execution. The lightweight checks here
//! serve snapshots, Inbox and the host's command path without starting Git
//! or a provider on a refresh.
use super::*;
use crate::coordinator::key;

impl Chat {
    pub(in crate::host) fn project_assignment_actions(&self, state: &State, agent: &mut Agent) {
        let target = &self.agent.target;
        if self.agent.parent_id.is_some() || target.is_worker_thread() {
            agent.archive_blocker = state.check_archive(target).err();
            agent.can_archive = agent.archive_blocker.is_none();
        }
        if self.agent.parent_id.is_some() {
            agent.completion_blocker = state.check_complete(target).err();
            agent.cancellation_blocker = state.check_cancel(target).err();
            agent.retirement_blocker = state.check_retire(target).err();
            agent.reporting_blocker = state.check_reporting_route(target).err();
            agent.accepted_by_user = state
                .tree
                .completion(target)
                .ok()
                .flatten()
                .is_some_and(|id| state.accepted_by_user(id));
        }
    }

    fn check_idle(&self, state: &State) -> Result<(), String> {
        if self.agent.archived {
            return Err("Reopen this archived conversation first.".into());
        }
        if self.queue.has_pending() {
            let count = self.queue.pending_count();
            let noun = if count == 1 { "item" } else { "items" };
            return Err(format!(
                "{count} pending queue {noun}. Review the queue or cancel the remaining work."
            ));
        }
        if self.awaiting_model.is_some() {
            return Err("Choose a model in Inbox or cancel this assignment.".into());
        }
        if !self.permissions.is_empty() {
            return Err("Resolve the pending permission in Inbox first.".into());
        }
        if !self.no_execution_effects() || state.timing.active(&self.agent.target) {
            return Err("Wait for execution and outstanding effects to settle, or stop the turn and verify its exit.".into());
        }
        Ok(())
    }

    fn final_reply(&self) -> Result<&str, String> {
        let target = &self.agent.target;
        self.agent
            .messages
            .last()
            .filter(|m| {
                m.role == "assistant"
                    && m.status == "completed"
                    && m.id
                        .strip_prefix(&target.execution_id)
                        .is_some_and(|suffix| suffix.starts_with(':'))
                    && !m.text.trim().is_empty()
                    && m.text.len() <= 65_536
                    && !m
                        .text
                        .chars()
                        .any(|c| c.is_control() && !matches!(c, '\n' | '\t' | '\r'))
            })
            .map(|m| m.text.as_str())
            .ok_or_else(|| "Ask the worker to submit a verified report before completing.".into())
    }
}

impl State {
    pub(in crate::host) fn accepted_by_user(&self, evidence_id: &str) -> bool {
        self.ledger.accepted_by_user(evidence_id)
    }

    pub(in crate::host) fn check_reporting_route(&self, target: &Target) -> Result<(), String> {
        self.tree.check_reporting_route(target, |ancestor| {
            self.chats
                .get(&ancestor.conversation_id)
                .is_none_or(|chat| chat.agent.archived)
        })
    }

    pub(in crate::host) fn check_cancel(&self, target: &Target) -> Result<(), String> {
        let chat = &self.chats[&target.conversation_id];
        if self.tree.completion(target)?.is_some() {
            self.tree.check_decline(target)?;
            chat.check_idle(self)?;
            return self
                .check_session_exit(target, Purpose::Idle)
                .map_err(|e| e.1);
        }
        self.tree.check_cancel(target)?;
        if !chat.permissions.is_empty() {
            return Err("Resolve the live permission before cancelling.".into());
        }
        let interruptible = chat.queue.state() == "busy"
            && target.turn_id.is_some()
            && chat
                .execution
                .as_ref()
                .is_some_and(|run| run.submitted && run.lost.is_none() && run.failure.is_none());
        if !interruptible && !chat.no_execution_effects() {
            return Err("Stop the turn and verify its exit or reconcile the previous execution before cancelling.".into());
        }
        if !chat.queue.only_unsent_routes(&chat.routed) {
            return Err(
                "Review and remove queued drafts before cancelling this assignment.".into(),
            );
        }
        Ok(())
    }

    fn check_retire(&self, target: &Target) -> Result<(), String> {
        let chat = &self.chats[&target.conversation_id];
        chat.check_idle(self)
            .and_then(|()| self.tree.check_retire(target))
            .map_err(|reason| {
                format!("{reason} To remove the node only, hide it from the graph.")
            })?;
        if self.attachments.has_drafts(target)? {
            return Err("Resolve draft attachments before retiring.".into());
        }
        if let Some(parent) = self.tree.parent(target)?
            && matches!(self.tree.state(parent)?, "idle" | "blocked")
            && self.ledger.recorded_by_assignment(parent)
            && self.tree.delivered(target)?
        {
            return Err("Resolve pending coordinator evidence before retiring this child.".into());
        }
        self.check_session_exit(target, Purpose::Retire)
            .map_err(|e| e.1)
    }

    fn check_complete(&self, target: &Target) -> Result<(), String> {
        let chat = &self.chats[&target.conversation_id];
        chat.check_idle(self)?;
        if self.tree.delivered(target)? {
            return Err("This assignment was already delivered.".into());
        }
        self.tree.quiescent(target)?;
        self.tree
            .parent(target)?
            .ok_or("Only child assignments have results to deliver.")?;
        if let Some(id) = self.tree.completion(target)? {
            if !self.tree.verified(target, id) {
                return Err("The result no longer verifies. Review the evidence before revising or cancelling.".into());
            }
            return self
                .check_session_exit(target, Purpose::Idle)
                .map_err(|e| e.1);
        }
        // With no reporting route only an existing verified completion
        // can be accepted. A transcript alone cannot close the assignment.
        self.check_reporting_route(target)?;
        if self.tree.state(target)? != "idle"
            || chat.queue.paused()
            || !self.history.completed_turn(target)
        {
            return Err("A successful, settled reply is required. Resolve outstanding work or cancel the assignment.".into());
        }
        if !self.tree.item(target)?.is_some_and(|item| {
            item.role == "researcher" && item.project_id.is_none() && item.hold_seconds == 0
        }) || !self.tree.pinned_dependencies(target)?.is_empty()
            || !self.tree.children(target)?.is_empty()
            || self.tree.has_dependents(target)
            || self.ledger.recorded_by_assignment(target)
            || self.tree.facts().any(|fact| {
                fact.origin.execution_id == target.execution_id
                    && crate::coordinator::same_assignment(&fact.origin, target)
                    && matches!(fact.envelope.kind.as_str(), "blocked" | "failed")
            })
            || chat.agent.messages.iter().any(|message| {
                message.status == "failed"
                    && message
                        .id
                        .strip_prefix(&target.execution_id)
                        .is_some_and(|suffix| suffix.starts_with(':'))
            })
        {
            return Err("Ask the worker to finish its verified report before delivery.".into());
        }
        self.check_session_exit(target, Purpose::Idle)
            .map_err(|e| e.1)?;
        chat.final_reply()?;
        Ok(())
    }

    fn check_archive(&self, target: &Target) -> Result<(), String> {
        self.check_side_work(target)?;
        self.chats[&target.conversation_id].check_idle(self)?;
        let mut pending = self.tree.children(target)?;
        while let Some(child) = pending.pop() {
            let chat = self
                .chats
                .get(&child.conversation_id)
                .ok_or("Refresh the child assignments in Tasks.")?;
            if chat.awaiting_model.is_some() {
                return Err("Resolve the child’s model choice in Inbox before archiving. You can hide this agent from the graph.".into());
            }
            if chat.queue.has_pending()
                || !chat.no_execution_effects()
                || self.timing.active(&child)
            {
                return Err("Resolve queued or running child work before archiving. You can hide this agent from the graph.".into());
            }
            if !(self.tree.delivered(&child)?
                || matches!(self.tree.state(&child)?, "cancelled" | "retired"))
            {
                return Err("Resolve child assignments and deliver their results first. You can hide this agent from the graph.".into());
            }
            pending.extend(self.tree.children(&child)?);
        }
        self.tree.check_archive(target)
    }

    pub(in crate::host) fn check_assignment_action(&self, command: &Command) -> Result<(), String> {
        let target = match command {
            Command::Send { target, .. }
            | Command::Resume { target, .. }
            | Command::ChooseModels { target, .. }
            | Command::Batch { target, .. }
                if self
                    .chats
                    .get(&target.conversation_id)
                    .is_some_and(|chat| chat.agent.archived) =>
            {
                return Err("Restore the conversation from history before continuing.".into());
            }
            Command::Send { target, .. } | Command::Resume { target, .. } => {
                return self.check_reporting_route(target);
            }
            Command::Answer {
                target,
                question_id,
                ..
            } if !question_id.starts_with("codex-input.") => {
                return self.check_reporting_route(target);
            }
            Command::Transfer { parent, .. } => return self.check_reporting_route(parent),
            Command::ChooseModels {
                target,
                cancel: false,
                ..
            }
            | Command::Batch { target, .. } => {
                if !matches!(self.tree.state(target)?, "idle" | "blocked") {
                    return Err("This coordinator has closed. Cancel pending assignments and ask the orchestrator for a new assignment.".into());
                }
                return self.check_reporting_route(target);
            }
            Command::Retire { target }
            | Command::Cancel { target }
            | Command::Complete { target }
            | Command::Archive { target }
            | Command::Open { target }
            | Command::HideFromGraph { target }
            | Command::RestoreToGraph { target } => target,
            _ => return Ok(()),
        };
        self.check(target).map_err(|e| e.1)?;
        if target.is_main()
            || (target.is_worker_thread()
                && matches!(
                    command,
                    Command::Retire { .. } | Command::Cancel { .. } | Command::Complete { .. }
                ))
        {
            return Err("Choose a child assignment in Tasks.".into());
        }
        match command {
            Command::Retire { .. } => self.check_retire(target),
            Command::Cancel { .. } => self.check_cancel(target),
            Command::Complete { .. } => self.check_complete(target),
            Command::Archive { .. } => self.check_archive(target),
            Command::Open { .. } if self.tree.state(target)? == "retired" => {
                Err("Retired assignments are available in history only.".into())
            }
            _ => Ok(()),
        }
    }

    fn complete_assignment(&mut self, target: &Target, id: &str) -> Result<(), String> {
        self.check_complete(target)?;
        let from_reply = self.tree.completion(target)?.is_none();
        if from_reply {
            let reply = self.chats[&target.conversation_id]
                .final_reply()?
                .to_owned();
            let evidence = self.ledger.accept_reply(
                &self.tree,
                &self.projects,
                target,
                &key("reply", &[id]),
                reply,
            )?;
            let proof = evidence.id.clone();
            self.tree.record(target, evidence)?;
            self.tree
                .accept_reply(target, &key("complete", &[id]), &proof)?;
        }
        self.ledger
            .verify_completion(&self.tree, &self.projects, target)?;
        self.tree
            .accept_user_result(target, &key("deliver", &[id]))?;
        let id = self
            .tree
            .completion(target)?
            .ok_or("Missing delivered report.")?;
        self.ledger
            .record_user_acceptance(id.to_owned(), from_reply);
        Ok(())
    }
}

impl Host {
    pub(in crate::host) fn validate_assignment_action(
        &self,
        state: &State,
        command: &Command,
    ) -> Result<(), Fault> {
        state
            .check_assignment_action(command)
            .map_err(|reason| Fault("blocked", reason))?;
        match command {
            Command::Retire { target } => self.lifecycle_check(state, target, Purpose::Retire),
            Command::Complete { target } => self.lifecycle_ready(state, target),
            Command::Cancel { target } if state.tree.completion(target)?.is_some() => {
                self.lifecycle_ready(state, target)
            }
            _ => Ok(()),
        }
    }

    pub(in crate::host) fn assignment_action(
        &self,
        state: &mut State,
        req: &Request,
    ) -> Result<String, Fault> {
        match &req.command {
            Command::HideFromGraph { target } => {
                state.chat(target)?.agent.graph_hidden = true;
                Ok("Hidden from graph. Find this agent in Tasks.".into())
            }
            Command::RestoreToGraph { target } => {
                state.chat(target)?.agent.graph_hidden = false;
                Ok("Graph visibility restored.".into())
            }
            Command::Complete { target } => {
                state.complete_assignment(target, &req.id)?;
                Ok("Result accepted and recorded in assignment history.".into())
            }
            _ => Err(Fault(
                "invalid_request",
                "Choose an assignment action.".into(),
            )),
        }
    }
}
