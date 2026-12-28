//! App-only, scoped lifecycle transitions. All mutation is on the staged domain
//! image. The host publishes it with the request receipt before any new work.
use super::*;
mod assignment;

#[derive(Clone, Copy, PartialEq)]
enum Purpose {
    Idle,
    NextModel,
    Retire,
    ReduceAccess,
    ReplaceSession,
}

impl Host {
    pub(super) fn needs_session_recovery(
        &self,
        state: &State,
        chat: &Chat,
        agent: &Agent,
        providers: &[ProviderInfo],
    ) -> bool {
        if agent.target.session_id.is_none() || agent.target.turn_id.is_some() {
            return false;
        }
        let restore_login = chat
            .account
            .as_deref()
            .is_some_and(|id| id.starts_with("cli:"))
            && providers.iter().any(|p| {
                p.id == agent.provider
                    && p.execution_block_reason.as_deref() == Some("restore_session")
            });
        (restore_login
            || state
                .upgrades
                .session_unavailable(&agent.provider, &agent.target)
            || (agent.needs_session_recovery && agent.paused && agent.state == "failed"))
            && self
                .lifecycle_check(state, &agent.target, Purpose::ReplaceSession)
                .is_ok()
            && state.tree.quiescent(&agent.target).is_ok()
    }

    pub(super) fn lifecycle_ready(&self, state: &State, target: &Target) -> Result<(), Fault> {
        self.lifecycle_check(state, target, Purpose::Idle)
    }

    pub(super) fn model_ready(&self, state: &State, target: &Target) -> Result<(), Fault> {
        self.lifecycle_check(state, target, Purpose::NextModel)
    }

    pub(super) fn reduction_ready(&self, state: &State, target: &Target) -> Result<(), Fault> {
        self.lifecycle_check(state, target, Purpose::ReduceAccess)
    }

    fn lifecycle_check(
        &self,
        state: &State,
        target: &Target,
        purpose: Purpose,
    ) -> Result<(), Fault> {
        state.check(target)?;
        let parent = state.tree.parent(target)?;
        let lease = self.store.home_lease(target.lease_id()).ok_or_else(|| {
            Fault(
                "stale_target",
                "The home lease is no longer current.".into(),
            )
        })?;
        let chat = &state.chats[&target.conversation_id];
        if lease.owner_id != target.owner_id
            || lease.epoch != target.epoch
            || lease.home.generation != target.generation
            || lease.home.parent.as_deref() != target.lease_parent(parent)
            || chat.agent.parent_id.as_ref() != parent.map(|p| &p.conversation_id)
        {
            return Err(Fault(
                "stale_target",
                "The assignment route changed.".into(),
            ));
        }
        if purpose == Purpose::ReplaceSession {
            if chat.queue.active().is_some()
                || (!chat.queue.paused() && chat.queue.has_pending())
                || state.timing.active(target)
                || chat.execution.is_some()
                || !chat.permissions.is_empty()
                || state.operations.values().any(|op| !op.completed)
            {
                return Err(Fault(
                    "blocked",
                    "Pause the queue and settle pending work before replacing this session.".into(),
                ));
            }
        } else {
            state.check_activity(target, purpose == Purpose::ReduceAccess)?;
        }
        if self.quitting
            || !state.pending_quits.is_empty()
            || chat.agent.archived
            || target.turn_id.is_some()
            || self
                .runs
                .values()
                .any(|r| r.target.conversation_id == target.conversation_id)
            || self.readers.iter().any(|(id, reader)| {
                reader.conversation_id == target.conversation_id
                    && match self.read_classes.get(id) {
                        // Device history holds no conversation resources.
                        Some(inspection::ReadClass::Device) => false,
                        // Reading an immutable original cannot affect the next model.
                        // Completion rechecks the target and digest without a cursor
                        // change, so a transient lock would persist in the snapshot.
                        Some(inspection::ReadClass::Image) => purpose != Purpose::NextModel,
                        _ => true,
                    }
            })
            || chat.has_pending_effects()
            || matches!(state.tree.state(target)?, "retired" | "blocked")
            || (purpose != Purpose::Retire && state.tree.state(target)? == "cancelled")
        {
            return Err(Fault(
                "blocked",
                "Resolve outstanding activity in this conversation first.".into(),
            ));
        }
        state.check_session_exit(target, purpose)
    }

    /// A changed source permanently closes access to the old side session.
    /// Preserve local history and reserve the old thread ID, but do not probe
    /// it with changed permissions, a different workspace or another account.
    /// Never drop an unverified execution or an in-flight provider check.
    pub(super) fn detach_stale_sides(&self, state: &mut State) -> Result<bool, Fault> {
        if state.upgrades.recovery.is_some() {
            return Ok(false);
        }
        let stale: Vec<_> = state
            .side_chats
            .keys()
            .map(|cid| &state.chats[cid].agent.target)
            .filter(|t| {
                t.session_id.is_some()
                    && state.side_binding(t).is_err()
                    && self
                        .lifecycle_check(state, t, Purpose::ReplaceSession)
                        .is_ok()
                    && state.tree.quiescent(t).is_ok()
            })
            .cloned()
            .collect();
        for target in &stale {
            state.retain_thread(target);
            let chat = state.chat(target)?;
            chat.agent.target.session_id = None;
            chat.agent.needs_session_recovery = false;
            chat.agent.context_window = None;
            chat.agent.reason = Some(side_chat::CHANGED.into());
            let next = chat.agent.target.clone();
            state.tree.update_target(&next)?;
            state
                .side_chats
                .get_mut(&target.conversation_id)
                .expect("bound side")
                .detached = true;
        }
        Ok(!stale.is_empty())
    }

    pub(super) fn retire(&self, state: &mut State, target: &Target) -> Result<String, Fault> {
        self.validate_assignment_action(
            state,
            &Command::Retire {
                target: target.clone(),
            },
        )?;
        state.tree.retire(target)?;
        state.chat(target)?.agent.archived = true;
        self.store.verify()?;
        state.projects.retire(target)?;
        Ok("Agent retired. Historical records and files are preserved.".into())
    }

    pub(super) fn lifecycle(
        &self,
        state: &mut State,
        req: &Request,
    ) -> Result<Option<Control>, Fault> {
        self.store.verify()?;
        let target = req
            .command
            .target()
            .ok_or_else(|| Fault("invalid_state", "Missing conversation.".into()))?;
        if matches!(req.command, Command::ReplaceSession { .. }) {
            self.lifecycle_check(state, target, Purpose::ReplaceSession)?;
        } else {
            self.lifecycle_ready(state, target)?;
        }
        state.tree.quiescent(target)?;
        match &req.command {
            Command::ReplaceSession { .. } => {
                if target.session_id.is_none() {
                    return Err(Fault(
                        "blocked",
                        "There is no saved session to replace.".into(),
                    ));
                }
                let provider = &state.chats[&target.conversation_id].agent.provider;
                state.upgrades.isolate_check(provider, target)?;
                state.retain_thread(target);
                // Retain the account pin even when disconnected. This local
                // operation never authorizes a provider change or a send.
                let chat = state.chat(target)?;
                chat.queue.replace_session()?;
                chat.agent.target.session_id = None;
                chat.agent.needs_session_recovery = false;
                chat.agent.target.execution_id = format!("replaced:{}", target.execution_id);
                chat.agent.actual_model = None;
                chat.agent.usage = None;
                chat.agent.context_window = None;
                chat.agent.messages.push(Message {
                    timestamp_ms: Some(now()),
                    images: vec![],
                    actual_model: None,
                    id: format!("replacement:{}", req.id),
                    role: "system".into(),
                    status: "completed".into(),
                    text: "Previous session closed. Earlier messages stay here. Resume to use a new session without replaying history.".into(),
                    attachments: vec![],
                });
                let next = chat.agent.target.clone();
                state.tree.update_target(&next)?;
            }
            Command::EndSession { .. } => {
                if target.session_id.is_none() || target.execution_id.starts_with("ended:") {
                    return Err(Fault(
                        "blocked",
                        "There is no open saved session to end.".into(),
                    ));
                }
                // A provider process is already reaped after each verified turn.
                // Fence old clicks, retain the exact resumable thread and pause.
                let chat = state.chat(target)?;
                chat.queue.end_session()?;
                chat.agent.target.execution_id = format!("ended:{}", target.execution_id);
                let ended = chat.agent.target.clone();
                state.tree.update_target(&ended)?;
            }
            Command::Transfer { parent, .. } => {
                let previous = state.tree.parent(target)?.ok_or_else(|| {
                    Fault(
                        "blocked",
                        "Only delegated assignments can be transferred.".into(),
                    )
                })?;
                if previous == parent || target.conversation_id == parent.conversation_id {
                    return Err(Fault("blocked", "Choose a different parent.".into()));
                }
                self.lifecycle_ready(state, previous)?;
                self.lifecycle_ready(state, parent)?;
                if !parent.is_main()
                    && !parent.is_worker_thread()
                    && !matches!(
                        state.tree.item(parent)?.map(|item| item.role.as_str()),
                        Some("coordinator" | "sub-orchestrator")
                    )
                {
                    return Err(Fault(
                        "blocked",
                        "Select the original thread or a scoped coordinator.".into(),
                    ));
                }
                if state.attachments.has_drafts(target)? {
                    return Err(Fault(
                        "blocked",
                        "Resolve draft attachments before transferring.".into(),
                    ));
                }
                if state.chats.values().any(|c| {
                    state
                        .tree
                        .dependencies(&c.agent.target)
                        .is_ok_and(|dependencies| dependencies.contains(target))
                }) {
                    return Err(Fault(
                        "blocked",
                        "Resolve tasks depending on this attempt before transferring.".into(),
                    ));
                }
                // replace checks ancestry, scope, admission and pending replies.
                // No provider input is issued, even for a failed assignment.
                let successor = state.tree.replace(target, parent, &req.id, true)?;
                state.projects.transfer(target, &successor)?;
                state.retain_thread(target);
                let chat = state.chat(target)?;
                chat.agent.parent_id = Some(parent.conversation_id.clone());
                chat.agent.target = successor;
                chat.agent.actual_model = None;
                chat.agent.usage = None;
                chat.agent.context_window = None;
                chat.agent.reason = Some("Transferred. Send an instruction to continue.".into());
            }
            _ => {
                return Err(Fault(
                    "invalid_state",
                    "Unsupported lifecycle action.".into(),
                ));
            }
        }
        Ok(None)
    }
}

impl State {
    fn check_session_exit(&self, target: &Target, purpose: Purpose) -> Result<(), Fault> {
        let state = self;
        let chat = &state.chats[&target.conversation_id];
        // An empty queue alone cannot prove a provider has exited. Session IDs
        // survive a pause, so the original exit proof remains the authority.
        let execution = state.upgrades.session_execution(target);
        if target.session_id.is_some() {
            if !chat.exits.get(execution).is_some_and(|proof| {
                proof.output_closed
                    && !proof.process.launch_id.is_empty()
                    && matches!(
                        (proof.code, proof.signal),
                        (Some(0..=255), None) | (None, Some(1..))
                    )
            }) {
                return Err(Fault(
                    "uncertain",
                    "Wait for verified provider exit before continuing.".into(),
                ));
            }
            if chat.account.as_ref().is_none_or(|account| {
                account.is_empty()
                    || purpose != Purpose::ReplaceSession
                        && state
                            .providers
                            .get(&chat.agent.provider)
                            .is_none_or(|p| p.identity != *account)
            }) {
                return Err(Fault(
                    "blocked",
                    "Reconnect the account that owns this session.".into(),
                ));
            }
        }
        Ok(())
    }
}
#[cfg(test)]
mod tests;
