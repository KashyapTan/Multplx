//! Manual compaction occupies the existing session's execution slot. It has
//! no queue ticket, user input, delegated work, history row or automatic retry.
use super::*;
use sha2::{Digest, Sha256};

impl Chat {
    pub(super) fn compacting(&self) -> bool {
        self.execution.as_ref().is_some_and(|d| d.compact)
    }

    // Maintenance gets a private callback key. The public target still
    // identifies the worker's last reply, blockers and settlement evidence.
    fn compact_key(&self) -> Option<String> {
        self.agent
            .compaction
            .as_ref()
            .filter(|_| self.compacting())
            .map(|c| format!("compact-{:x}", Sha256::digest(c.id.as_bytes())))
    }

    fn compact_blocker(&self, state: &State) -> Option<&'static str> {
        let agent = &self.agent;
        let target = &agent.target;
        if !matches!(agent.provider.as_str(), "codex" | "claude") {
            return Some("This connection does not support manual compaction.");
        }
        if self.compacting() {
            return Some("The current compaction has not settled.");
        }
        if self.execution.is_some()
            || target.turn_id.is_some()
            || self.queue.active().is_some()
            || state.timing.active(target)
        {
            return Some("Wait for this agent to finish before compacting.");
        }
        if target.session_id.as_deref().is_none_or(str::is_empty) {
            return Some("Start a conversation before compacting.");
        }
        if agent.needs_session_recovery
            || state.upgrades.session_unavailable(&agent.provider, target)
        {
            return Some("Recover the original session before compacting.");
        }
        if self.queue.has_pending() || self.queue.paused() || !self.permissions.is_empty() {
            return Some("Resolve pending work before compacting.");
        }
        if agent.archived
            || state.tree.state(target) != Ok("idle")
            || state.check_reporting_route(target).is_err()
            || self.has_pending_effects()
        {
            return Some("Compaction requires an open, idle conversation.");
        }
        if state.setup_pending(&agent.provider, true)
            || state.upgrades.blocked(&agent.provider).is_some()
        {
            return Some("Finish provider setup before compacting.");
        }
        if let Err(reason) = self.launch_account(state) {
            return Some(reason);
        }
        state.tree.waiting_reason(target)
    }

    pub(super) fn project_compaction(&self, state: &State, agent: &mut Agent) {
        agent.compact_unavailable = self.compact_blocker(state).map(str::to_owned);
        agent.can_compact = agent.compact_unavailable.is_none();
        if agent
            .compaction
            .as_ref()
            .is_some_and(|c| c.session_id != agent.target.session_id)
        {
            agent.compaction = None;
        }
    }

    pub(super) fn compact_status(&mut self, status: CompactionStatus, message: String) {
        if let Some(c) = self.agent.compaction.as_mut() {
            c.status = status;
            c.message = message;
        }
    }
}

impl State {
    pub(super) fn provider_run_key(&self, target: &Target) -> String {
        self.chats
            .get(&target.conversation_id)
            .filter(|chat| chat.agent.target == *target)
            .and_then(Chat::compact_key)
            .unwrap_or_else(|| target.execution_id.clone())
    }

    pub(super) fn reserve_compaction(&mut self, target: &Target, id: &str) -> Result<(), Fault> {
        self.check(target)?;
        if let Some(reason) = self.chats[&target.conversation_id].compact_blocker(self) {
            return Err(Fault("blocked", reason.into()));
        }
        self.idle(target)?;
        self.check_submission_workspace(target)?;
        if !self.tree.admit(target, now())? {
            return Err(Fault(
                "blocked",
                "Wait for available agent capacity.".into(),
            ));
        }
        let chat = self.chat(target)?;
        chat.agent.compaction = Some(Compaction {
            id: id.into(),
            status: CompactionStatus::Running,
            message: "Compacting context…".into(),
            session_id: target.session_id.clone(),
        });
        chat.execution = Some(provider::Dispatch {
            prelaunch: true,
            compact: true,
            ..Default::default()
        });
        Ok(())
    }

    pub(super) fn settle_compaction(
        &mut self,
        target: &Target,
        dispatch: &provider::Dispatch,
    ) -> Result<(), String> {
        let chat = self.chat(target)?;
        if !chat.compacting() || chat.queue.active().is_some() {
            return Err("Compaction reservation changed.".into());
        }
        if dispatch.submitted
            && dispatch.terminal == Some(Outcome::Completed)
            && dispatch.failure.is_none()
        {
            chat.agent.context_window = dispatch.compact_window;
            chat.compact_status(CompactionStatus::Completed, "Context compacted.".into());
        } else if !dispatch.submitted || dispatch.terminal == Some(Outcome::Failed) {
            chat.compact_status(
                CompactionStatus::Failed,
                dispatch
                    .failure
                    .clone()
                    .unwrap_or_else(|| "Compaction did not complete.".into()),
            );
        } else {
            chat.agent.context_window = None;
            chat.compact_status(
                CompactionStatus::Unconfirmed,
                "Compaction could not be confirmed. Check the conversation before retrying.".into(),
            );
            if chat.queue.has_pending() {
                chat.queue.hold_after_compaction();
            }
        }
        chat.execution = None;
        self.tree.release(target)?;
        Ok(())
    }

    // Open requires a durably recorded launch. If that proof exists, even
    // a pre-submission resume must stop before this thread can be reused.
    pub(super) fn recover_compactions(&mut self) -> Result<bool, String> {
        let mut changed = false;
        let retained: Vec<_> = self
            .chats
            .values()
            .filter(|c| {
                c.execution
                    .as_ref()
                    .is_some_and(|d| d.compact && d.lost.is_some())
            })
            .map(|c| c.agent.target.clone())
            .collect();
        for target in retained {
            let chat = self.chat(&target)?;
            let mut dispatch = chat.execution.clone().expect("compaction");
            dispatch.terminal = None;
            let absent = match &dispatch.proof {
                Some(proof) => proof.verify_absent().is_ok(),
                None => !dispatch.submitted,
            };
            if !absent {
                chat.compact_status(
                    CompactionStatus::Unconfirmed,
                    "The previous compaction may still be running. Check again after it exits."
                        .into(),
                );
                continue;
            }
            self.settle_compaction(&target, &dispatch)?;
            changed = true;
        }
        Ok(changed)
    }
}
