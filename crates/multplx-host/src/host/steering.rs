//! Additional input is durable transcript history, never an admission ticket.
use super::*;
use crate::providers::SteerStatus;

impl Chat {
    pub(super) fn active_guidance_target(&self) -> bool {
        let target = &self.agent.target;
        !self.agent.archived
            && !self.queue.paused()
            && self.queue.state() == "busy"
            && target.session_id.is_some()
            && target.turn_id.is_some()
            && self
                .queue
                .active()
                .is_some_and(|a| a.provider_turn_id == target.turn_id)
            && self.execution.as_ref().is_some_and(|d| {
                d.submitted
                    && d.lost.is_none()
                    && d.terminal.is_none()
                    && d.failure.is_none()
                    && d.servers.permits_chat()
            })
    }

    pub(super) fn steer_status(&mut self, id: &str, status: SteerStatus) -> bool {
        let peer = self.routed.contains(id) && id.starts_with("peer-in-");
        let role = if peer { "system" } else { "user" };
        let Some(row) = self
            .agent
            .messages
            .iter_mut()
            .rev()
            .find(|m| m.role == role && m.id == id)
        else {
            return false;
        };
        row.status = match (row.status.as_str(), status) {
            ("steer_pending", SteerStatus::Submitted) => "steer_submitted",
            ("steer_submitted", SteerStatus::Accepted) => "steer_accepted",
            ("steer_pending" | "steer_submitted", SteerStatus::Rejected) => "steer_rejected",
            ("steer_pending" | "steer_submitted", SteerStatus::Unconfirmed) => "steer_unconfirmed",
            _ => return false,
        }
        .into();
        if !peer && status == SteerStatus::Accepted {
            self.accept_references(id);
        }
        true
    }

    pub(super) fn close_steers(&mut self) {
        self.agent.can_steer = false;
        self.agent.can_interrupt_and_follow_up = false;
        for row in &mut self.agent.messages {
            if (row.role == "user"
                || row.role == "system"
                    && row.id.starts_with("peer-in-")
                    && self.routed.contains(&row.id))
                && matches!(row.status.as_str(), "steer_pending" | "steer_submitted")
            {
                row.status = "steer_unconfirmed".into();
            }
        }
    }
}

impl Host {
    pub(super) fn check_steer(
        &self,
        state: &State,
        target: &Target,
        mode: BusyMode,
    ) -> Result<(), Fault> {
        let chat = &state.chats[&target.conversation_id];
        let supported = match mode {
            BusyMode::Steer => chat.agent.can_steer,
            BusyMode::InterruptAndFollowUp => {
                chat.agent.provider == "cursor" && chat.agent.can_interrupt_and_follow_up
            }
            BusyMode::Queue => false,
        };
        if !supported || !chat.active_guidance_target() {
            return Err(Fault(
                "blocked",
                "Steer is unavailable on this turn. Choose Queue to send later.".into(),
            ));
        }
        let account = chat
            .launch_account(state)
            .map_err(|e| Fault("blocked", e.into()))?;
        if !self.runs.get(&target.execution_id).is_some_and(|run| {
            run.target == *target
                && run.provider == chat.agent.provider
                && run.seen_account.as_ref() == Some(&account.identity)
                && match mode {
                    BusyMode::Steer => run.execution.can_steer(target),
                    BusyMode::InterruptAndFollowUp => {
                        run.execution.can_interrupt_and_follow_up(target)
                    }
                    BusyMode::Queue => false,
                }
        }) || self.registry.digest(&chat.agent.provider).ok().as_ref() != Some(&account.digest)
        {
            return Err(Fault(
                "stale_target",
                "This turn changed. Check the conversation before sending.".into(),
            ));
        }
        state.check_submission_workspace(target)?;
        Ok(())
    }
}
