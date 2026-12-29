//! Project the application owner records. There is no second queue to keep
//! synchronized, and a decision keeps the event identity of its proposal.
use super::*;

#[derive(Clone, Serialize, Deserialize)]
pub(super) struct Review {
    origin: Target,
    actor: String,
    target_name: Option<String>,
    summary: String,
    created_at_ms: Option<u64>,
    requires_tools: bool,
}

// Labels may reach notification and audit surfaces. Never copy instructions,
// server commands, paths, argument lists or account information to those.
fn label(name: &str) -> Option<String> {
    let name = name.trim();
    if name.is_empty()
        || name.contains(['/', '\\'])
        || name.chars().any(char::is_control)
        || settings::sensitive(name)
    {
        return None;
    }
    Some(name.chars().take(128).collect())
}

impl Caller {
    pub(super) fn requester(&self) -> Option<&str> {
        match self {
            Self::Agent { conversation, .. } => Some(conversation),
            _ => None,
        }
    }

    pub(super) fn label(&self, state: &State) -> String {
        match self {
            Self::Agent { conversation, .. } => state
                .chats
                .get(conversation)
                .and_then(|chat| label(&chat.agent.name))
                .unwrap_or_else(|| "Agent".into()),
            _ => self.name(),
        }
    }

    fn origin<'a>(&self, state: &'a State, session: &str) -> &'a Target {
        &self
            .requester()
            .and_then(|id| state.chats.get(id))
            .or_else(|| state.chats.get(session))
            .unwrap_or(&state.chats[MAIN])
            .agent
            .target
    }
}

impl Proposal {
    fn subject<'a>(&self, state: &'a State) -> Option<&'a Agent> {
        if self.operation == "set" {
            return None;
        }
        let id = self
            .arguments
            .get("conversation_id")
            .and_then(Value::as_str)
            .or_else(|| {
                let tools = &self.reviewed_tools;
                let id = tools.first()?["conversation_id"].as_str()?;
                tools
                    .iter()
                    .all(|tool| tool["conversation_id"] == id)
                    .then_some(id)
            })?;
        Some(&state.chats.get(id)?.agent)
    }

    fn target_name(&self, state: &State) -> Option<String> {
        if self.reviewed_tools.is_empty()
            && let Some(agent) = self.subject(state)
        {
            let name = label(&agent.name).unwrap_or_else(|| "Agent".into());
            let provider = match agent.provider.as_str() {
                "codex" => "Codex",
                "claude" => "Claude",
                "cursor" => "Cursor",
                _ => return Some(name),
            };
            return Some(format!("{name} ({provider})"));
        }
        match self.reviewed_tools.as_slice() {
            [tool] => return label(tool["name"].as_str()?),
            [] => {}
            tools => return Some(format!("{} tools", tools.len())),
        }
        let argument = |k: &str| self.arguments.get(k).and_then(Value::as_str);
        match self.operation.as_str() {
            "set" => Some("Preferences".into()),
            "add_mcp" | "library_add_local" => {
                label(self.arguments.get("server")?["name"].as_str()?)
            }
            "remove_mcp" | "set_mcp_enabled" | "create_group" => label(argument("name")?),
            "open_settings" => label(argument("section")?),
            "open_tool" => label(argument("tool")?),
            _ => {
                if let Some(id) = argument("project_id") {
                    return label(&state.projects.list().iter().find(|p| p.id == id)?.name);
                }
                if let Some(id) = argument("group_id") {
                    return label(&state.projects.groups().iter().find(|g| g.id == id)?.name);
                }
                argument("provider")
                    .or_else(|| argument("component"))
                    .and_then(label)
            }
        }
    }

    pub(super) fn capture_review(&mut self, state: &State, created_at_ms: Option<u64>) {
        let origin = self
            .subject(state)
            .map_or_else(|| self.caller.origin(state, &self.session), |a| &a.target);
        self.review = Some(Review {
            origin: origin.clone(),
            actor: self.caller.label(state),
            target_name: self.target_name(state),
            summary: self.summary.clone(),
            created_at_ms,
            requires_tools: !self.reviewed_tools.is_empty(),
        });
    }

    // This projection runs on the read path. Recheck owner facts only, never
    // rediscover tools or contact providers. Execution still checks the effect.
    fn validate_review(&self, state: &State) -> Result<(), String> {
        if let Some(reason) = &self.blocked {
            return Err(reason.clone());
        }
        self.caller
            .authorize(state)
            .map_err(|_| "The requester no longer has access. Decline this request.")?;
        if self.operation != "set"
            && !self
                .caller
                .can_propose(&state.application, &self.session, &self.operation)
        {
            return Err("The requester no longer has access. Decline this request.".into());
        }
        if self.operation == "set" {
            self.preference_patch(state, &state.application)
                .map_err(|_| "Preferences changed. Decline and ask for a new review.")?;
        } else if operations::lifecycle(&self.operation) {
            operations::check_scope(state, &self.caller, &self.session, &self.arguments)?;
            state.validate_assignment_operation(&self.operation, &self.arguments)?;
            if operations::current_conversation_binding(state, &self.operation, &self.arguments)
                .as_ref()
                != Some(&self.fingerprint)
            {
                return Err("The assignment changed. Decline and ask for a new review.".into());
            }
        } else if self
            .review
            .as_ref()
            .is_some_and(|review| review.requires_tools)
            && self.reviewed_tools.is_empty()
        {
            return Err("Tool details expired. Decline and ask for a new review.".into());
        } else if operations::handoff(
            state,
            &self.caller,
            &self.session,
            &self.operation,
            &self.arguments,
        )
        .is_err()
        {
            // The owner can restore a review from an older app generation.
            // Keep its identity and decline path, but never offer a stale route.
            return Err("This action is no longer available. Decline this request.".into());
        }
        Ok(())
    }

    pub(super) fn preference_patch(
        &self,
        state: &State,
        config: &Configuration,
    ) -> Result<Patch, String> {
        let patch = config.patch(
            state,
            &Action::Set {
                revision: config.revision,
                values: self.arguments.clone(),
            },
            &self.caller,
            &self.session,
        )?;
        if config.fingerprint(&patch) != self.fingerprint {
            return Err(CHANGED.into());
        }
        Ok(patch)
    }

    pub(super) fn event<'a>(&'a self, state: &'a State) -> ReviewEvent<'a> {
        let review = self.review.as_ref();
        ReviewEvent {
            id: &self.id,
            origin: review.map_or_else(|| self.caller.origin(state, &self.session), |r| &r.origin),
            time_ms: review.and_then(|r| r.created_at_ms),
            caller: &self.caller,
            operation: &self.operation,
            review,
            pending: Some(self),
            status: "pending",
        }
    }
}

impl Entry {
    pub(super) fn status(&self, state: &State) -> &str {
        match self
            .request_id
            .as_ref()
            .and_then(|id| state.operations.get(id))
        {
            Some(op) if op.failed.is_some() => "failed",
            Some(op) if op.completed => "applied",
            Some(_) => "submitted",
            None => &self.status,
        }
    }
}

impl State {
    // Freeze subjects once, before rebinding the owner. A legacy proposal
    // carries no reliable creation time. Direct edits are not approvals.
    pub(in crate::host) fn restore_application_reviews(&mut self) {
        let controls = self.application.native_controls();
        self.application.schema.extend(controls);
        let mut pending = std::mem::take(&mut self.application.pending);
        for p in &mut pending {
            if p.review.is_none() {
                p.capture_review(self, None);
            }
        }
        self.application.pending = pending;
        let mut history = std::mem::take(&mut self.application.history);
        for entry in &mut history {
            if entry.review.is_none()
                && matches!(
                    entry.status.as_str(),
                    "approved" | "handoff" | "denied" | "revoked"
                )
            {
                entry.review = Some(Review {
                    origin: entry.caller.origin(self, &entry.session).clone(),
                    actor: entry.caller.label(self),
                    target_name: None,
                    summary: match entry.operation.as_str() {
                        "set" => "Preference change".into(),
                        "review_history" => "Review imported conversations".into(),
                        _ => operations::summary(&entry.operation)
                            .unwrap_or_else(|_| "Previous application action".into()),
                    },
                    created_at_ms: None,
                    requires_tools: false,
                });
            }
        }
        self.application.history = history;
    }

    pub(in crate::host) fn pending_reviews(&self) -> impl Iterator<Item = ReviewEvent<'_>> {
        self.application.pending.iter().map(|p| p.event(self))
    }

    pub(in crate::host) fn application_reviews(&self) -> impl Iterator<Item = ReviewEvent<'_>> {
        self.pending_reviews()
            .chain(self.application.history.iter().filter_map(|entry| {
                let review = entry.review.as_ref()?;
                Some(ReviewEvent {
                    id: &entry.id,
                    origin: &review.origin,
                    time_ms: Some(entry.time_ms),
                    caller: &entry.caller,
                    operation: &entry.operation,
                    review: Some(review),
                    pending: None,
                    status: entry.status(self),
                })
            }))
    }
}

#[derive(Clone, Copy)]
pub(in crate::host) struct ReviewEvent<'a> {
    pub(in crate::host) id: &'a str,
    pub(in crate::host) origin: &'a Target,
    pub(in crate::host) time_ms: Option<u64>,
    caller: &'a Caller,
    operation: &'a str,
    review: Option<&'a Review>,
    pending: Option<&'a Proposal>,
    status: &'a str,
}

impl ReviewEvent<'_> {
    pub(in crate::host) fn involves(self, conversation: &str) -> bool {
        self.origin.conversation_id == conversation || self.caller.requester() == Some(conversation)
    }

    pub(in crate::host) fn created_at_ms(self) -> Option<u64> {
        self.review.and_then(|r| r.created_at_ms)
    }

    pub(in crate::host) fn pending(self) -> bool {
        self.pending.is_some()
    }

    // Search can read the frozen display summary and disposition, never the
    // private proposal, arguments, provider input or validation path.
    pub(in crate::host) fn search_label(self) -> String {
        let summary = self
            .review
            .map_or("Application change", |review| review.summary.as_str());
        format!("{summary} · {}", self.status)
    }

    pub(super) fn action(self, state: &State) -> ApplicationAction {
        let reason = match self.caller {
            Caller::Cli => "Local CLI changes require your approval.",
            _ if self.operation == "set" => {
                "Changing sensitive preferences requires your approval."
            }
            _ => "This application action requires your approval.",
        };
        ApplicationAction {
            id: self.id.into(),
            actor: self
                .review
                .map_or_else(|| self.caller.label(state), |r| r.actor.clone()),
            operation: self.operation.into(),
            requester_id: self.caller.requester().map(str::to_owned),
            conversation_id: self.origin.conversation_id.clone(),
            summary: self
                .review
                .map_or_else(|| "Application change".into(), |r| r.summary.clone()),
            reason: reason.into(),
            target_name: self.review.and_then(|r| r.target_name.clone()),
            created_at_ms: self.created_at_ms(),
            decided_at_ms: if self.pending() { None } else { self.time_ms },
            validation: self.pending.and_then(|p| p.validate_review(state).err()),
        }
    }

    pub(in crate::host) fn project(self, state: &State, row: &mut InboxEvent) {
        let action = self.action(state);
        row.actor = match self.caller {
            Caller::App => "human",
            Caller::Agent { .. } => "agent",
            Caller::Cli => "cli",
        }
        .into();
        row.actor_id.clone_from(&action.requester_id);
        row.correlation_id = Some(self.id.into());
        row.target = self.pending.and_then(|p| {
            state
                .chats
                .get(&p.session)
                .map(|chat| chat.agent.target.clone())
        });
        row.status = self.status.into();
        row.text = match &action.target_name {
            Some(name) => format!("{} · {name} — {}", action.actor, action.summary),
            None => format!("{} — {}", action.actor, action.summary),
        };
        row.application_action = Some(action);
    }
}

impl Host {
    // An external worktree or evidence check may invalidate a proposal even
    // when no workspace facts changed. Preserve the rejection for the UI,
    // without permanently locking a request for a transient queue blocker.
    pub(super) fn record_review_failure(&mut self, id: &str, reason: &str) -> Result<(), Fault> {
        let state = self.store.state();
        let Some(index) = state
            .application
            .pending
            .iter()
            .position(|p| p.id == id && p.session == state.selected_session())
        else {
            return Ok(());
        };
        let p = &state.application.pending[index];
        if !operations::lifecycle(&p.operation) || p.validate_review(state).is_err() {
            return Ok(());
        }
        let reason = label(reason).unwrap_or_else(|| "The assignment changed.".into());
        let mut next = state.clone();
        next.application.pending[index].blocked =
            Some(format!("{reason} Decline and request a new review."));
        next.application.bump()?;
        self.store.commit(next)?;
        Ok(())
    }
}
