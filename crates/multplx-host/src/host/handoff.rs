//! A handoff changes the executor of an existing open assignment. The app
//! confirms a destination, never a process, queue rewrite or permission grant.
//! Commit the stop intent before interrupting. Commit verified settlement
//! separately so an unavailable destination cannot roll it back.
mod context;
mod custody;

use super::*;
use crate::coordinator::{key, same_assignment};
use crate::providers::Config;

#[derive(Clone, Serialize, Deserialize)]
pub(super) struct Intent {
    id: String,
    source: Target,
    revision: u64,
    provider: String,
    account: String,
    model: String,
    effort: Option<String>,
    options: BTreeMap<String, String>,
    note: Option<String>,
    binding: String,
    was_paused: bool,
}

/// A local checkpoint only. Never restore the source session or its grants
/// into a successor. Old execution receipts remain in the original chat.
#[derive(Clone, Serialize, Deserialize)]
pub(super) struct Transfer {
    pub(super) id: String,
    source: Target,
    provider: String,
    model: Option<String>,
    account: Option<String>,
    input: String,
    hold_saved: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    context: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    directions: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    answers: Vec<String>,
}

#[derive(PartialEq, Eq)]
enum Source {
    Idle,
    Busy,
    Quota,
}

const STALE: &str = "This assignment or model selection changed. Refresh before handing off.";
const WAIT: &str = "Wait for the current turn and its tools to settle, or verify its exit first.";

fn stale() -> Fault {
    Fault("stale_target", STALE.into())
}

fn blocked(reason: impl Into<String>) -> Fault {
    Fault("blocked", reason.into())
}

impl Chat {
    fn handoff_row(&mut self, request: &str, stage: &str, text: String) {
        self.agent.messages.push(Message {
            id: key("handoff", &[request, stage]),
            timestamp_ms: Some(now()),
            role: "system".into(),
            images: vec![],
            actual_model: None,
            status: if stage == "failed" {
                "failed"
            } else {
                "completed"
            }
            .into(),
            text,
            attachments: vec![],
        });
    }

    pub(super) fn stop_handoff(&mut self, reason: &str) {
        if let Some(intent) = self.pending_handoff.take() {
            self.handoff_row(&intent.id, "failed", format!("Handoff stopped. {reason}"));
        }
    }

    pub(super) fn refused_handoff_stop(&mut self) {
        self.queue.refuse_interrupt();
        self.stop_handoff(
            "The previous turn could not be interrupted. Check its result before trying again.",
        );
    }

    pub(super) fn current_transfer(&self) -> Option<&Transfer> {
        self.handoff
            .as_ref()
            .filter(|h| same_assignment(&h.source, &self.agent.target))
    }

    fn continuation(&self) -> Option<&Transfer> {
        let active = self.queue.active()?;
        self.current_transfer()
            .filter(|h| h.input == active.message.id)
    }

    pub(super) fn hold_saved_handoff_input(&mut self) {
        if self.current_transfer().is_some_and(|h| h.hold_saved) {
            self.queue.hold_after_handoff();
        }
    }

    pub(super) fn continued_handoff(&self) -> bool {
        self.continuation().is_some()
    }

    // Keep the transcript and queue readable. The quoted context is sent
    // exactly once, alongside the durable submitted input, never as a draft.
    pub(super) fn take_handoff_context(&mut self, input: &str) -> Option<String> {
        self.handoff
            .as_mut()
            .filter(|h| same_assignment(&h.source, &self.agent.target) && h.input == input)
            .and_then(|h| h.context.take())
    }

    pub(super) fn needs_fresh_thread(&self) -> bool {
        self.agent.target.session_id.is_none()
            && (self.current_transfer().is_some() || self.recovered_submission())
    }

    // Each fresh provider session owns an independent tool-call namespace,
    // even when two adapters return identical session and call identifiers.
    pub(super) fn tool_receipt(&self, call: &str) -> String {
        let original = crate::tools::request_id(&self.agent.target, call);
        self.current_transfer()
            .map_or_else(|| original.clone(), |h| key("tool", &[&original, &h.id]))
    }
}

impl State {
    /// Submission of the continuation and of the exact retained decisions
    /// carried in it share the provider's Started receipt. Ready alone is
    /// not delivery. A new handoff can still carry an unconfirmed answer.
    pub(super) fn record_submission(
        &mut self,
        target: &Target,
        message: &str,
    ) -> Result<(), String> {
        let chat = &self.chats[&target.conversation_id];
        if let Some(h) = chat.continuation()
            && h.input == message
            && h.context.is_none()
            && chat.execution.as_ref().is_some_and(|d| d.submitted)
        {
            for answer in &h.answers {
                self.tree.submitted(target, answer)?;
            }
        }
        self.tree.submitted(target, message)?;
        self.chats
            .get_mut(&target.conversation_id)
            .expect("submitted chat")
            .accept_references(message);
        Ok(())
    }

    fn validate_destination(
        &self,
        intent: &Intent,
        providers: &[ProviderInfo],
    ) -> Result<String, Fault> {
        let chat = &self.chats[&intent.source.conversation_id];
        if intent.revision != chat.preference_revision() {
            return Err(stale());
        }
        let provider = &intent.provider;
        let account = self
            .verified_account(provider)
            .filter(|a| intent.account == a.identity)
            .ok_or_else(stale)?;
        self.require_plan(provider).map_err(blocked)?;
        account.check_usage().map_err(blocked)?;
        if self.setup_pending(provider, true)
            || !providers
                .iter()
                .any(|p| p.id == *provider && !p.execution_blocked && self.role_support(p))
        {
            return Err(blocked(
                "Verify the destination provider and its model catalog before handing off.",
            ));
        }
        if chat.agent.provider == *provider
            && chat
                .agent
                .requested_model
                .as_ref()
                .or(chat.agent.actual_model.as_ref())
                == Some(&intent.model)
            && chat
                .account
                .as_ref()
                .is_none_or(|pin| pin == &intent.account)
        {
            return Err(blocked(
                "Choose a different model or account for this handoff.",
            ));
        }
        preferences::verify_choice(account, &intent.model, intent.effort.as_ref())?;
        preferences::verify_options(account, &intent.model, &intent.options)?;
        let option = self
            .model_options()
            .into_iter()
            .find(|option| &option.provider == provider && option.model == intent.model)
            .ok_or_else(stale)?;
        let binding = key(
            "handoff-choice",
            &[&option.id, &native::owner(provider, account)],
        );
        if !intent.binding.is_empty() && intent.binding != binding {
            return Err(stale());
        }
        Ok(binding)
    }

    fn notify_handoff(&mut self, target: &Target, intent: &Intent) -> Result<String, Fault> {
        let agent = &self.chats[&target.conversation_id].agent;
        let from = agent
            .actual_model
            .as_ref()
            .or(agent.requested_model.as_ref())
            .map_or("default", String::as_str);
        let summary = format!(
            "Handoff · Task {} (revision {}) from {} / {} to {} / {}.",
            target.task_id, target.revision, agent.provider, from, intent.provider, intent.model
        );
        let notice = format!(
            "{summary} The user selected a fresh session for the same assignment. Check mx_inspect for current status and bindings before acting. Do not duplicate this task."
        );
        for (recipient, notice) in self.tree.handoff_notices(target, &intent.id, &notice)? {
            self.route(&recipient, notice)?;
        }
        Ok(summary)
    }

    /// Called only on a staged copy after admission and old-writer checks.
    fn switch_executor(&mut self, target: &Target, intent: Intent) -> Result<(), Fault> {
        self.check(target)?;
        let cid = &target.conversation_id;
        let old = &self.chats[cid];
        if !old.no_execution_effects() || !same_assignment(&intent.source, target) {
            return Err(stale());
        }
        self.upgrades.isolate_check(&old.agent.provider, target)?;
        let revision = old.preference_revision().checked_add(1).ok_or_else(stale)?;
        let input = key("continuation", &[target.lease_id(), &intent.id]);
        let previous = old.current_transfer().map(|h| h.input.clone());
        let revised = self.tree.parent_revision_input(target)?.map(str::to_owned);
        let mut directions = old
            .current_transfer()
            .map(|h| h.directions.clone())
            .unwrap_or_default();
        if intent.note.is_some() {
            directions.push(input.clone());
            if directions.len() > 4 {
                directions.remove(0);
            }
        }
        let context = self.handoff_context(target, &intent)?;
        let transfer = Transfer {
            id: intent.id.clone(),
            source: intent.source.clone(),
            provider: old.agent.provider.clone(),
            account: old.account.clone(),
            model: old
                .agent
                .actual_model
                .clone()
                .or_else(|| old.agent.requested_model.clone()),
            input: input.clone(),
            hold_saved: false,
            context: Some(context.text),
            answers: context.answers,
            directions,
        };
        let summary = self.notify_handoff(target, &intent)?;
        let text = intent.note.as_ref().map_or_else(
            || "Handoff · Continue the current assignment.".to_owned(),
            |note| format!("Handoff direction · {note}"),
        );
        self.route(
            target,
            queue::Message {
                id: input.clone(),
                text,
                attachments: vec![],
            },
        )?;
        self.retain_thread(target);
        self.workspace_approval.remove(&format!("pending:{cid}"));
        self.tree
            .handoff_model(target, &intent.provider, &intent.model)?;
        let chat = self.chat(target)?;
        chat.cancel_queued_peers();
        let (hold_saved, superseded) = chat.queue.prioritize_handoff(
            &input,
            previous.as_deref(),
            revised.as_deref(),
            &chat.routed,
            intent.was_paused,
        )?;
        for message in superseded {
            let row = chat.submission_row(&message, "cancelled", Some(now()));
            chat.agent.messages.push(row);
        }
        chat.handoff = Some(Transfer {
            hold_saved,
            ..transfer
        });
        chat.account = Some(intent.account);
        chat.routes = None;
        chat.assigned_effort = None;
        chat.usage_cache = None;
        chat.store_preferences(
            Preferences {
                model: Some(intent.model.clone()),
                effort: intent.effort,
                options: intent.options,
                permission: chat.permission(),
                worker_permission: None,
                worker_permission_limit: None,
                revision,
                can_reduce_access: false,
                editable: false,
                providers: vec![],
                permissions: vec![],
                reason: None,
            },
            false,
        );
        let agent = &mut chat.agent;
        agent.target.execution_id = key("handoff", &[target.lease_id(), &intent.id]);
        agent.target.session_id = None;
        agent.target.turn_id = None;
        agent.provider = intent.provider;
        agent.requested_model = Some(intent.model);
        agent.actual_model = None;
        agent.usage = None;
        agent.context_window = None;
        agent.compaction = None;
        agent.reason = None;
        agent.project_profile_overlap = None;
        agent.needs_session_recovery = false;
        agent.can_steer = false;
        agent.can_interrupt_and_follow_up = false;
        let fresh = agent.target.clone();
        chat.handoff_row(
            &intent.id,
            "queued",
            format!("{summary} Continuation queued."),
        );
        self.tree.update_target(&fresh)?;
        self.check_space_for(cid)?;
        Ok(())
    }
}

impl Host {
    pub(super) fn project_handoff(&self, state: &State, chat: &Chat, agent: &mut Agent) {
        agent.handoff_pending = chat.pending_handoff.is_some();
        agent.handoff_id = chat.current_transfer().map(|h| h.id.clone());
        agent.handoff_account_changed = chat.account.as_ref().is_some_and(|pin| {
            state
                .verified_account(&agent.provider)
                .is_some_and(|a| &a.identity != pin)
        });
        agent.handoff_unavailable = self.handoff_source(state, &agent.target).err().map(|e| e.1);
        agent.can_handoff = agent.handoff_unavailable.is_none();
    }

    /// Validate the same verified native profile used at launch. No provider
    /// process, trust grant, or old CLI is needed to inspect this choice.
    fn preflight_handoff(
        &self,
        state: &State,
        target: &Target,
        intent: &Intent,
    ) -> Result<String, Fault> {
        let binding = state.validate_destination(intent, &self.provider_info())?;
        let chat = &state.chats[&target.conversation_id];
        let provider = &intent.provider;
        let account = &state.providers[provider];
        let unallocated = target.session_id.is_none()
            && target.turn_id.is_none()
            && state.projects.unallocated(target)?;
        let cwd = if unallocated {
            // Worktree creation stays with the scheduler. The final profile
            // and checkout policy is rechecked against that new allocation.
            state
                .ledger
                .verify_dependencies(&state.tree, &state.projects, target)?;
            self.scratch(target)?
        } else {
            state.check_submission_workspace(target)?;
            let checkout = state.projects.checkout(target)?;
            chat.check_project(checkout.as_ref())?;
            match checkout {
                Some(checkout) => checkout.path,
                None => self.scratch(target)?,
            }
        };
        let fresh = Target {
            session_id: None,
            turn_id: None,
            ..target.clone()
        };
        let mut config: Config = self
            .registry
            .prepare(
                &fresh,
                provider,
                &chat.agent.role,
                "",
                &cwd,
                Some(&intent.model),
                chat.workspace_edit(),
            )
            .map_err(|error| blocked(error.to_string()))?;
        config.full_access = chat.permission() == FileAccess::FullAccess;
        config.account = Some(account.identity.clone());
        config.personal_instructions_approved = account.personal_instructions_approved;
        config.codex_hooks_approved = account.codex_hooks_approved;
        config.codex_workspace_approved = account.codex_workspace_approved;
        self.registry
            .use_cli_profile(
                &mut config,
                Some(account.cli_profile.as_deref().ok_or_else(stale)?),
            )
            .map_err(|e| blocked(e.to_string()))?;
        self.check_workspace_identity(&config)?;
        Ok(binding)
    }

    pub(super) fn handoff(
        &self,
        state: &mut State,
        request: &Request,
    ) -> Result<(String, Option<Control>), Fault> {
        let Command::Handoff {
            target,
            revision,
            provider,
            account,
            model,
            effort,
            options,
            note,
        } = &request.command
        else {
            return Err(stale());
        };
        request.validate()?;
        let source = self.handoff_source(state, target)?;
        let mut intent = Intent {
            id: request.id.clone(),
            source: target.clone(),
            revision: *revision,
            provider: provider.clone(),
            account: account.clone(),
            model: model.clone(),
            effort: effort.clone(),
            options: options.clone(),
            note: note.as_deref().map(str::trim).map(str::to_owned),
            binding: String::new(),
            was_paused: state.chats[&target.conversation_id].queue.paused(),
        };
        intent.binding = self.preflight_handoff(state, target, &intent)?;
        if source == Source::Busy {
            // Prove queue space and context safety before requesting a stop.
            let mut preview = state.clone();
            preview.notify_handoff(target, &intent)?;
            let text = preview.handoff_context(target, &intent)?.text;
            preview.route(
                target,
                queue::Message {
                    id: key("continuation", &[target.lease_id(), &intent.id]),
                    text,
                    attachments: vec![],
                },
            )?;
            preview.check_space_for(&target.conversation_id)?;
            let chat = state.chat(target)?;
            if !matches!(
                chat.queue.apply(
                    &format!("handoff:{}", request.id),
                    QueueCommand::Stop {
                        turn_id: target.turn_id.clone()
                    }
                )?,
                Some(QueueEffect::Interrupt { .. })
            ) {
                return Err(stale());
            }
            chat.pending_handoff = Some(intent);
            chat.handoff_row(
                &request.id,
                "stopping",
                "Handoff requested. Waiting for the current turn to stop.".into(),
            );
            return Ok((
                "Handoff requested. Waiting for verified exit.".into(),
                Some(Control::Interrupt),
            ));
        }
        let idle = self.settle_source(state, target, source)?;
        state.switch_executor(&idle, intent)?;
        Ok((
            "Handoff saved. Continuation and orchestrator notice queued.".into(),
            None,
        ))
    }

    /// Called after the source's exit commit and removal of its live callback.
    pub(super) fn finish_handoff(&mut self, previous: &Target) -> Result<(), Fault> {
        let cid = &previous.conversation_id;
        let Some(intent) = self.store.state().chats[cid].pending_handoff.clone() else {
            return Ok(());
        };
        let result = (|| -> Result<State, Fault> {
            self.recheck()?;
            self.refresh_plan()?;
            let mut state = self.store.state().clone();
            let idle = state.chats[cid].agent.target.clone();
            let expected = Target {
                turn_id: None,
                ..intent.source.clone()
            };
            if *previous != intent.source || idle != expected {
                return Err(stale());
            }
            state.chat(&idle)?.pending_handoff = None;
            let source = self.handoff_source(&state, &idle)?;
            if source != Source::Idle {
                return Err(blocked(WAIT));
            }
            self.preflight_handoff(&state, &idle, &intent)?;
            self.settle_source(&mut state, &idle, source)?;
            state.switch_executor(&idle, intent)?;
            Ok(state)
        })();
        let next = result.unwrap_or_else(|reason| {
            let mut state = self.store.state().clone();
            state
                .chats
                .get_mut(cid)
                .expect("existing assignment")
                .stop_handoff(&reason.1);
            state
        });
        self.store.commit(next)?;
        Ok(())
    }
}

#[cfg(test)]
mod tests;
