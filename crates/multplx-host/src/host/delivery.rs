//! The composer Send request ID follows one input across queue revisions,
//! reservation, provider handoff and transcript. Never infer delivery from
//! visible text, a clipped snapshot or the absence of a queue token.
use super::*;

impl Chat {
    pub(super) fn submission_row(
        &self,
        message: &queue::Message,
        status: &str,
        timestamp_ms: Option<u64>,
    ) -> Message {
        Message {
            timestamp_ms,
            images: vec![],
            actual_model: None,
            id: message.id.clone(),
            role: if self.routed.contains(&message.id) {
                "system"
            } else {
                "user"
            }
            .into(),
            text: message.text.clone(),
            status: status.into(),
            attachments: message.attachments.clone(),
        }
    }

    fn user_row(&self, id: &str) -> Option<&Message> {
        self.agent
            .messages
            .iter()
            .rev()
            .find(|m| m.role == "user" && m.id == id)
    }

    /// Consult the reservation before history. Only a terminal input row
    /// without outstanding work can settle a clipped local submission.
    fn submission_state(&self, id: &str) -> Option<SubmissionState> {
        use SubmissionState::*;
        if self.queue.active().is_some_and(|a| a.message.id == id) {
            return Some(if self.queue.state() == "uncertain" {
                Uncertain
            } else {
                Active
            });
        }
        if self.queue.outstanding(id) {
            return Some(Queued);
        }
        self.user_row(id).map(|row| match row.status.as_str() {
            "steer_pending" | "steer_submitted" => Active,
            "completed" | "failed" | "interrupted" | "steer_accepted" | "steer_rejected" => Settled,
            _ => Uncertain,
        })
    }

    /// A reservation leaves the editable queue before a provider can accept
    /// it. Project this gap only in snapshots. Pre-submission failure restores
    /// the same ID to the queue and must leave no sent history behind.
    pub(super) fn project_submission(&self, agent: &mut Agent) {
        if let Some(active) = self.queue.active()
            && self.execution.as_ref().is_none_or(|d| !d.submitted)
            && self.queue.accepted_send(&active.message.id)
            && !self.routed.contains(&active.message.id)
            && self.user_row(&active.message.id).is_none()
        {
            let status = if self.queue.state() == "uncertain" {
                "uncertain"
            } else {
                "starting"
            };
            agent
                .messages
                .push(self.submission_row(&active.message, status, None));
        }
    }
}

impl State {
    // Derive display hints from the full transcript before clipping. A retained
    // row can predate the handoff or reopening that created the current binding.
    fn sent_rows(&self, target: &Target) -> Option<(&Chat, &[Message])> {
        self.check(target).ok()?;
        let chat = &self.chats[&target.conversation_id];
        if !self.in_selected_session(&target.conversation_id)
            || target.is_side_chat()
            || chat.bound_account(self).is_err()
            || chat.pending_handoff.is_some()
        {
            return None;
        }
        Some((chat, chat.side_rows(&self.tree).ok()?))
    }

    pub(super) fn project_sent_files(&self, agent: &mut Agent) {
        let Some((chat, rows)) = self.sent_rows(&agent.target) else {
            return;
        };
        for row in rows {
            if row.role != "user"
                || row.status != "completed"
                || row.attachments.is_empty()
                || !chat.queue.accepted_send(&row.id)
                || chat.routed.contains(&row.id)
                || chat.queue.outstanding(&row.id)
            {
                continue;
            }
            let mut files = row
                .attachments
                .iter()
                .filter(|id| id.starts_with("att_"))
                .peekable();
            if files.peek().is_some()
                && files.all(|id| self.attachments.sent_file(&agent.target, id).is_ok())
            {
                agent.sent_file_previews.insert(row.id.clone());
            }
        }
        // Reject ambiguous message IDs without indexing the entire history.
        if !agent.sent_file_previews.is_empty() {
            let mut seen = std::collections::HashSet::new();
            for row in rows {
                if agent.sent_file_previews.contains(&row.id) && !seen.insert(&row.id) {
                    agent.sent_file_previews.remove(&row.id);
                }
            }
        }
    }

    /// Only a completed direct composer row in the current assignment can
    /// authorize a preview. A pinned ID alone can also belong to an old edit.
    pub(super) fn sent_attachment(
        &self,
        target: &Target,
        message: &str,
        handle: &str,
    ) -> Result<crate::attachments::SentFile, String> {
        const UNAVAILABLE: &str = "This file is unavailable in the current conversation.";
        let (chat, rows) = self.sent_rows(target).ok_or(UNAVAILABLE)?;
        if !chat.queue.accepted_send(message)
            || chat.routed.contains(message)
            || chat.submission_state(message) != Some(SubmissionState::Settled)
        {
            return Err(UNAVAILABLE.into());
        }
        let mut matches = rows.iter().filter(|row| row.id == message);
        let row = matches.next().ok_or(UNAVAILABLE)?;
        if matches.next().is_some()
            || row.role != "user"
            || row.status != "completed"
            || !row.attachments.iter().any(|id| id == handle)
        {
            return Err(UNAVAILABLE.into());
        }
        self.attachments
            .sent_file(target, handle)
            .map_err(|_| UNAVAILABLE.into())
    }
}

impl Host {
    /// Even when the Send never arrived, its negative receipt closes every
    /// staged file slot. A competing positive receipt conflicts at lookup.
    pub(super) fn check_registration(&self, target: &Target, id: &str) -> Result<(), Fault> {
        if let Some(send_id) = crate::attachments::registration_owner(id) {
            let key = format!("app:{send_id}");
            let fence = ("inspect_send", &target.conversation_id, send_id);
            if self.store.lookup(&key, &fence)?.is_some() {
                return Err(Fault("conflict", "This submission is closed.".into()));
            }
        }
        Ok(())
    }

    /// The serialized owner checks the current target before calling here.
    /// An inspection never replays a send, an interrupt, or an attachment.
    pub(super) fn inspect_submission(
        &mut self,
        id: String,
        target: &Target,
        request_id: &str,
        edit: bool,
    ) -> Result<Reply, Fault> {
        let state = self.store.state();
        // The initial send addresses its source, before a side target exists.
        // A negative result still fences the same global app request ID.
        let side = format!("side-{request_id}");
        let chat = if !edit
            && state
                .side_chats
                .get(&side)
                .is_some_and(|b| b.source == target.conversation_id)
        {
            &state.chats[&side]
        } else {
            &state.chats[&target.conversation_id]
        };
        let submission_state = chat.submission_state(request_id);
        let retained = submission_state.is_some();
        let accepted = if edit {
            chat.queue.accepted_edit(request_id)
        } else {
            chat.queue.accepted_send(request_id) && !chat.routed.contains(request_id)
        };
        if accepted {
            let retained = edit || retained;
            return Ok(Reply::Receipt {
                id,
                cursor: self.store.cursor(),
                status: if retained { "saved" } else { "removed" }.into(),
                message: if retained { "Saved" } else { "Message removed" }.into(),
                attachment_id: None,
                submission_state: if edit { None } else { submission_state },
            });
        }

        if retained || chat.routed.contains(request_id) {
            return Err(Fault(
                "unconfirmed",
                "The saved conversation cannot confirm this message ID.".into(),
            ));
        }

        // Claim the missing app request ID atomically before allowing a new
        // submission. A delayed Send will conflict at the outer receipt check,
        // even after an owner change. An existing different action or a send
        // in another chat conflicts here instead of returning a false negative.
        let key = format!("app:{request_id}");
        let fence = ("inspect_send", &target.conversation_id, request_id);
        let prior = match self.store.lookup(&key, &fence)? {
            Some(prior) => prior,
            None => {
                let mut next = state.clone();
                let collect = next.attachments.discard_registrations(target, request_id)?;
                let saved =
                    self.store
                        .accept(&key, &fence, next, "not_saved", "Message was not saved")?;
                if collect {
                    let _ = self.store.state().attachments.collect(&self.home);
                }
                saved
            }
        };
        Ok(receipt(id, prior))
    }
}

#[cfg(test)]
mod tests;
