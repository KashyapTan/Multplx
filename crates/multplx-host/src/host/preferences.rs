//! Preferences describe the next intentional turn. Saving them cannot start,
//! approve, interrupt or replace a session. Provider observations stay intact.
use super::*;
use FileAccess::{FullAccess, ReadOnly, WorkspaceEdit};
use setup::Account;

const CONNECT: &str = "Connect the original provider account before changing this conversation.";
const STALE: &str = "These preferences changed. Refresh before saving.";

// Missing is legacy. An explicit null or unknown mode is invalid.
pub(super) fn saved_default<'de, D: serde::Deserializer<'de>>(
    deserializer: D,
) -> Result<Option<FileAccess>, D::Error> {
    FileAccess::deserialize(deserializer).map(Some)
}

impl State {
    pub(super) fn migrate_permissions(&mut self) -> Result<(), String> {
        if self.default_permission.is_some() {
            return Ok(());
        }
        // The original model picker had to echo Read only for all roles
        // except implementers. It had no setting for child permissions.
        // Never infer consent from a revision number or an upgraded row.
        for chat in self.chats.values_mut() {
            if chat.assigned_permission.is_some()
                || chat.initial_preference_revision.is_some()
                || chat.legacy_model_only
                || chat
                    .agent
                    .preferences
                    .as_ref()
                    .is_some_and(|p| p.permission == FullAccess)
            {
                return Err("The workspace permission setting is missing. Restore the complete workspace before continuing.".into());
            }
            if matches!(
                chat.agent.role.as_str(),
                "orchestrator" | "coordinator" | "sub-orchestrator" | "researcher" | "reviewer"
            ) && chat
                .agent
                .preferences
                .as_ref()
                .is_some_and(|p| p.permission == ReadOnly)
            {
                chat.legacy_model_only = true;
            }
        }
        self.default_permission = Some(FullAccess);
        Ok(())
    }
}

impl Chat {
    pub(super) fn preference_revision(&self) -> u64 {
        self.agent
            .preferences
            .as_ref()
            .map_or(self.initial_preference_revision.unwrap_or_default(), |p| {
                p.revision
            })
    }

    pub(super) fn store_preferences(&mut self, choice: Preferences, pin_read_only: bool) {
        // Read only may just reflect the actor's role. Keep that distinction
        // for model saves, but honor a deliberate reselection.
        if pin_read_only || self.permission() != choice.permission {
            self.assigned_permission = None;
            self.legacy_model_only = false;
        } else if self.selected_permission().is_none() {
            self.legacy_model_only = true;
        }
        self.agent.preferences = Some(choice);
    }

    fn selected_permission(&self) -> Option<FileAccess> {
        if self.legacy_model_only {
            return None;
        }
        self.assigned_permission
            .or_else(|| self.agent.preferences.as_ref().map(|p| p.permission))
    }

    pub(super) fn permission(&self) -> FileAccess {
        let choice = self.selected_permission();
        match choice {
            Some(FullAccess) => FullAccess,
            Some(ReadOnly) => ReadOnly,
            // Legacy chats without an explicit preference retain exactly
            // their former role scope, regardless of the new global choice.
            Some(WorkspaceEdit) | None if self.has_edit_assignment() => WorkspaceEdit,
            _ => ReadOnly,
        }
    }

    // An agent cannot widen the user's selection by delegating again.
    // The implicit scope of an older assignment is not a user selection.
    pub(super) fn delegation_permission(&self, default: FileAccess) -> FileAccess {
        match (self.selected_permission(), default) {
            (Some(ReadOnly), _) | (_, ReadOnly) => ReadOnly,
            (Some(WorkspaceEdit), _) | (_, WorkspaceEdit) => WorkspaceEdit,
            _ => FullAccess,
        }
    }

    fn has_edit_assignment(&self) -> bool {
        (self.agent.role == "implementer"
            || self.agent.target.is_side_chat()
            || self.agent.target.is_worker_thread())
            && self.agent.project_id.is_some()
    }

    pub(super) fn check_project(
        &self,
        checkout: Option<&crate::projects::Checkout>,
    ) -> Result<(), String> {
        let agent = &self.agent;
        let valid = if agent.target.is_main() {
            // SelectProject changes delegation context. Main always starts
            // and recovers in its private scratch directory, never a lease.
            agent.role == "orchestrator" && agent.parent_id.is_none() && checkout.is_none()
        } else if agent.target.is_side_chat() || agent.target.is_worker_thread() {
            let role = if agent.target.is_worker_thread() {
                "worker"
            } else {
                "side_chat"
            };
            agent.role == role
                && agent.parent_id.is_none()
                && checkout.map(|c| &c.project_id) == agent.project_id.as_ref()
        } else {
            agent.parent_id.is_some()
                && agent.role != "orchestrator"
                && ROLES.contains(&agent.role.as_str())
                && checkout.map(|c| &c.project_id) == agent.project_id.as_ref()
                && (agent.role != "implementer" || checkout.is_some())
        };
        if !valid {
            return Err(
                "The assignment role or project checkout changed. Refresh before continuing."
                    .into(),
            );
        }
        Ok(())
    }

    pub(super) fn implicit_model(&self, defaults: &settings::Selection) -> bool {
        self.agent.provider == "codex"
            && self.agent.preferences.is_none()
            && ((self.agent.requested_model.is_none() && defaults.model.is_none())
                || self
                    .assigned_effort
                    .as_ref()
                    .is_some_and(|a| a.implicit_model))
    }

    pub(super) fn workspace_edit(&self) -> bool {
        self.has_edit_assignment() && self.permission() != ReadOnly
    }

    fn choices(&self, assigned: bool) -> Vec<FileAccess> {
        // Cursor Agent can retain Run Everything on a saved session.
        // Never promise a restricted resume of a previously full session.
        let pinned = self.agent.provider == "cursor" && self.agent.target.session_id.is_some();
        if pinned && self.permission() == FullAccess {
            return vec![FullAccess];
        }
        let mut permissions = vec![ReadOnly];
        if self.has_edit_assignment() && assigned {
            permissions.push(WorkspaceEdit);
        }
        if !pinned {
            permissions.push(FullAccess);
        }
        permissions
    }
}

impl Agent {
    fn next_choice<'a>(
        &'a self,
        account: Option<&'a Account>,
        defaults: &'a settings::Selection,
        assigned: Option<&AssignedEffort>,
    ) -> (Option<&'a String>, Option<String>) {
        let model = self
            .requested_model
            .as_ref()
            .or(defaults.model.as_ref())
            .or_else(|| account?.models.first());
        let effort = match (&self.preferences, assigned) {
            (Some(choice), _) => choice.effort.clone(),
            (None, Some(choice)) => choice.effort.clone(),
            (None, None) => defaults.effort.clone().filter(|effort| {
                self.requested_model.is_none()
                    || self.requested_model == defaults.model
                    || account
                        .and_then(|a| a.efforts.get(model?))
                        .is_some_and(|allowed| allowed.contains(effort))
            }),
        };
        (model, effort)
    }

    pub(super) fn model_options(
        &self,
        defaults: &settings::Selection,
        assigned: Option<&AssignedEffort>,
    ) -> BTreeMap<String, String> {
        if let Some(p) = &self.preferences {
            p.options.clone()
        } else if let Some(choice) = assigned {
            choice.options.clone()
        } else if self.requested_model.is_none() || self.requested_model == defaults.model {
            defaults.options.clone()
        } else {
            BTreeMap::new()
        }
    }

    pub(super) fn launch_preferences<'a>(
        &'a self,
        account: &'a Account,
        defaults: &'a settings::Selection,
        assigned: Option<&AssignedEffort>,
    ) -> Result<(&'a String, Option<String>), String> {
        let (model, effort) = self.next_choice(Some(account), defaults, assigned);
        let model = model.ok_or("No verified model")?;
        if self.preferences.is_none() && assigned.is_none() {
            account.check_model_binding(defaults.binding.as_deref())?;
        }
        verify_choice(account, model, effort.as_ref())?;
        verify_options(account, model, &self.model_options(defaults, assigned))?;
        Ok((model, effort))
    }
}

pub(super) fn verify_choice(
    account: &Account,
    model: &String,
    effort: Option<&String>,
) -> Result<(), String> {
    if !account.models.contains(model) {
        return Err("Model not verified by this provider".into());
    }
    if effort.is_some_and(|e| {
        !account
            .efforts
            .get(model)
            .is_some_and(|allowed| allowed.contains(e))
    }) {
        return Err("Choose a verified reasoning effort for this model.".into());
    }
    Ok(())
}

pub(super) fn verify_options(
    account: &Account,
    model: &str,
    options: &BTreeMap<String, String>,
) -> Result<(), String> {
    let controls = account
        .controls
        .get(model)
        .map(Vec::as_slice)
        .unwrap_or_default();
    if options.len() > 128
        || options.iter().any(|(id, value)| {
            let mut matching = controls.iter().filter(|control| &control.id == id);
            !matching
                .next()
                .is_some_and(|control| control.values.contains(value))
                || matching.next().is_some()
        })
    {
        return Err(
            "This model’s options changed. Review the model settings or choose provider defaults."
                .into(),
        );
    }
    Ok(())
}

impl Account {
    // Match ModelChoice.binding in the app. This is an opaque comparison
    // token for a verified account/team, independent of CLI upgrades.
    fn model_binding(&self) -> String {
        use sha2::{Digest, Sha256};
        format!("{:x}", Sha256::digest(self.identity.as_bytes()))
    }

    pub(super) fn check_model_binding(&self, expected: Option<&str>) -> Result<(), String> {
        if expected.is_some_and(|id| id != self.model_binding()) {
            return Err("The account or team for this model changed. Review and save the role again in Models & accounts.".into());
        }
        Ok(())
    }
}

impl State {
    pub(super) fn validate_defaults(
        &self,
        defaults: &serde_json::Value,
        expected: &serde_json::Value,
    ) -> Result<(), String> {
        self.bound_defaults(defaults, expected).map(drop)
    }

    pub(super) fn bound_defaults(
        &self,
        defaults: &serde_json::Value,
        expected: &serde_json::Value,
    ) -> Result<serde_json::Value, String> {
        let prior = settings::parse_defaults(expected)?;
        let mut next = settings::parse_defaults(defaults)?;
        // A disconnected provider must not prevent edits to another role.
        for (before, after) in [
            (prior.primary, &mut next.primary),
            (prior.worker, &mut next.worker),
            (prior.researcher, &mut next.researcher),
        ] {
            if before == *after {
                continue;
            }
            let Some(choice) = after else {
                continue;
            };
            let account = self
                .verified_account(&choice.harness)
                .ok_or("Connect the selected provider before saving its model.")?;
            account.check_model_binding(choice.binding.as_deref())?;
            choice.binding = Some(account.model_binding());
            let model = if choice.model == "default" {
                account.models.first().ok_or("Refresh available models.")?
            } else {
                &choice.model
            };
            verify_choice(
                account,
                model,
                (choice.effort != "default").then_some(&choice.effort),
            )?;
            verify_options(account, model, &choice.options)?;
        }
        serde_json::to_value(next).map_err(|_| STALE.to_owned())
    }
}

const PLAN: &str =
    "Review and approve this Cursor account’s plan before assigning work. Charges may apply.";
const ROLES: [&str; 6] = [
    "orchestrator",
    "coordinator",
    "sub-orchestrator",
    "researcher",
    "reviewer",
    "implementer",
];

impl Account {
    pub(super) fn invalidate_plan(
        &mut self,
        observation: &crate::providers::Observation,
        seen: Option<&str>,
    ) -> Result<bool, Fault> {
        use crate::providers::{Error, Event, Observation};
        let drift = match observation {
            Observation::Failure(Error::Auth | Error::InvalidAuth | Error::AccountChanged)
            | Observation::Event(
                Event::Blocked(Error::Auth | Error::InvalidAuth | Error::AccountChanged)
                | Event::SignedOut,
            ) => true,
            Observation::Event(Event::Account(value)) => value != &self.identity,
            Observation::Event(Event::Ready { .. }) => seen != Some(&self.identity),
            _ => false,
        };
        if drift {
            self.set_plan(false)?;
            // A revoked charge approval cannot repair a stale login.
            // Recheck the original identity first, then review the plan.
            self.hold_login(observation);
        }
        Ok(drift)
    }
}

impl State {
    pub(super) fn require_plan(&self, provider: &str) -> Result<(), &'static str> {
        if self
            .providers
            .get(provider)
            .is_some_and(|a| a.verification_required)
        {
            return Err(accounts::VERIFY);
        }
        if provider == "cursor"
            && !self
                .verified_account(provider)
                .is_some_and(|a| a.plan_allowed(provider))
        {
            return Err(PLAN);
        }
        Ok(())
    }

    fn verified_catalog(&self, p: &ProviderInfo) -> bool {
        // The package registry verifies the binary and profile. Only the
        // reviewed dispatch protocols can service a managed role's tools.
        let Some(account) = self.verified_account(&p.id) else {
            return false;
        };
        p.state == "connected"
            && p.account.as_ref() == Some(&account.identity)
            && !p.models.is_empty()
            && p.models == account.models
            && p.efforts == account.efforts
            && p.controls == account.controls
            && account.check_usage().is_ok()
            && self.require_plan(&p.id).is_ok()
            && p.version
                .as_deref()
                .is_some_and(|v| crate::providers::version::supported(&p.id, v))
    }

    pub(super) fn role_support(&self, p: &ProviderInfo) -> bool {
        self.verified_catalog(p) && self.upgrades.blocked(&p.id).is_none()
    }

    fn accepts_binding(&self, agent: &Agent, p: &ProviderInfo) -> bool {
        let t = &agent.target;
        let chat = &self.chats[&t.conversation_id];
        if !(ROLES.contains(&agent.role.as_str()) || t.is_worker_thread() && agent.role == "worker")
        {
            return false;
        }
        if agent.provider == p.id {
            return chat
                .account
                .as_ref()
                .is_none_or(|pin| p.account.as_ref() == Some(pin));
        }
        self.can_choose_provider(agent)
    }

    fn can_choose_provider(&self, agent: &Agent) -> bool {
        let t = &agent.target;
        let chat = &self.chats[&t.conversation_id];
        ((t.is_main() && agent.role == "orchestrator")
            || (t.is_worker_thread() && agent.role == "worker"))
            && t.session_id.is_none()
            && chat.account.is_none()
            && agent.preferences.is_none()
            && agent.messages.is_empty()
            && self.tree.quiescent(t).is_ok()
    }
}

impl Host {
    // The executable can change independently of the profile. Recheck
    // the selected directory without launching the CLI or reading tokens.
    pub(super) fn cursor_profile_matches(&self, account: &Account) -> bool {
        let Some(pin) = account.cli_profile.as_deref() else {
            return false;
        };
        let mut target = self.store.state().chats[MAIN].agent.target.clone();
        target.turn_id = None;
        target.session_id = None;
        self.registry
            .prepare(
                &target,
                "cursor",
                "orchestrator",
                "",
                &self.home,
                None,
                false,
            )
            .and_then(|mut config| self.registry.use_cli_profile(&mut config, Some(pin)))
            .is_ok()
    }

    pub(super) fn refresh_plan(&mut self) -> Result<(), Fault> {
        let Some(current) = self.store.state().providers.get("cursor") else {
            return Ok(());
        };
        let replaced = current.source() == AuthSource::Cli
            && !current.verification_required
            && self.registry.digest("cursor").ok().as_ref() == Some(&current.digest)
            && !self.cursor_profile_matches(current);
        if replaced || current.plan_approval.is_some() && !current.plan_allowed("cursor") {
            let mut state = self.store.state().clone();
            if let Some(account) = state.providers.get_mut("cursor") {
                account.set_plan(false)?;
                if replaced {
                    account.verification_required = true;
                    account.usage = None;
                }
            }
            self.store.commit(state)?;
        }
        Ok(())
    }

    fn preference_access(
        &self,
        state: &State,
        agent: &Agent,
        providers: &[ProviderInfo],
        change: Option<&Command>,
    ) -> Result<(Vec<String>, bool), Fault> {
        let chat = &state.chats[&agent.target.conversation_id];
        let reduce_only = chat.permission() == FullAccess
            && chat.queue.state() == "failed"
            && !chat.queue.items().is_empty()
            && chat.account.is_some()
            && !(agent.provider == "cursor" && agent.target.session_id.is_some());
        // A snapshot and the model picker use the same readiness gate. Access
        // changes and provider switches still require an idle conversation.
        let model_only = match change {
            None => true,
            Some(Command::SetModel { provider, .. }) => provider == &agent.provider,
            Some(Command::SetPreferences {
                provider,
                permission,
                pin_read_only: false,
                permission_only: false,
                ..
            }) => provider == &agent.provider && *permission == chat.permission(),
            _ => false,
        };
        if reduce_only {
            self.reduction_ready(state, &agent.target)?;
        } else if model_only {
            self.model_ready(state, &agent.target)?;
        } else {
            self.lifecycle_ready(state, &agent.target)?;
        }
        let allowed: Vec<_> = providers
            .iter()
            .filter(|p| state.role_support(p) && state.accepts_binding(agent, p))
            .map(|p| p.id.clone())
            .collect();
        if allowed.is_empty() {
            if let Some(reason) = state.upgrades.blocked(&agent.provider) {
                return Err(Fault("blocked", reason));
            }
            state
                .require_plan(&agent.provider)
                .map_err(|reason| Fault("blocked", reason.into()))?;
            return Err(Fault("blocked", CONNECT.into()));
        }
        Ok((allowed, reduce_only))
    }

    pub(super) fn project_preferences(&self, snapshot: &mut Snapshot) {
        let state = self.store.state();
        // One read for the whole projection. No Git, provider or setup
        // operations on read. A save and a launch both recheck the lease.
        let defaults = settings::defaults(&self.home);
        for p in &mut snapshot.providers {
            if state.role_support(p) {
                p.roles = ROLES.map(String::from).into();
                p.roles.push("side_chat".into());
                p.roles.push("worker".into());
            }
        }
        for agent in &mut snapshot.agents {
            if state.chats[&agent.target.conversation_id]
                .awaiting_model
                .is_some()
            {
                continue;
            }
            let selection = defaults
                .as_ref()
                .map(|d| state.chats[&agent.target.conversation_id].launch_defaults(d))
                .unwrap_or_default();
            let account = state.verified_account(&agent.provider);
            let (model, effort) = agent.next_choice(
                account,
                &selection,
                state.chats[&agent.target.conversation_id]
                    .assigned_effort
                    .as_ref(),
            );
            let model = model.cloned();
            // An unchanged session can still have a different next model.
            // Keep the stored reading but never attribute it to that choice.
            if agent.target.session_id.is_none()
                || agent.actual_model.is_none()
                || model != agent.actual_model
                || agent.question_account_matches != Some(true)
                || !matches!(
                    agent.turn_verification,
                    None | Some(TurnVerification::AwaitingExit)
                )
            {
                agent.context_window = None;
            }
            let access = self.preference_access(state, agent, &snapshot.providers, None);
            let (providers, reduce_only) = access.as_ref().cloned().unwrap_or_default();
            let reason = access
                .err()
                .map(|f| f.1)
                .or_else(|| defaults.as_ref().err().cloned());
            let chat = &state.chats[&agent.target.conversation_id];
            let permissions = chat.choices(state.projects.assigned(&agent.target));
            agent.preferences = Some(Preferences {
                providers,
                options: agent.model_options(&selection, chat.assigned_effort.as_ref()),
                model,
                effort,
                permission: chat.permission(),
                permissions,
                worker_permission: state
                    .default_permission
                    .map(|p| chat.delegation_permission(p)),
                worker_permission_limit: Some(chat.delegation_permission(FullAccess)),
                can_reduce_access: reason.is_none() && reduce_only,
                editable: reason.is_none() && !reduce_only,
                revision: chat.preference_revision(),
                reason,
            });
        }
    }

    /// Project the same defaults as a fresh thread, without acquiring a
    /// lease, reserving a checkout or writing a settings override.
    pub(super) fn preview_worker_preferences(&self, chat: Chat) -> Agent {
        let state = self.store.state();
        let mut agent = chat.agent.clone();
        let selection = chat
            .session_defaults
            .as_ref()
            .expect("prepared thread defaults");
        let (model, effort) =
            agent.next_choice(state.verified_account(&agent.provider), selection, None);
        let providers: Vec<_> = self
            .provider_info()
            .into_iter()
            .filter(|p| state.role_support(p))
            .map(|p| p.id)
            .collect();
        let editable = !providers.is_empty();
        agent.preferences = Some(Preferences {
            providers,
            model: model.cloned(),
            effort,
            options: agent.model_options(selection, None),
            permission: chat.permission(),
            permissions: chat.choices(agent.project_id.is_some()),
            worker_permission: state
                .default_permission
                .map(|p| chat.delegation_permission(p)),
            worker_permission_limit: Some(chat.delegation_permission(FullAccess)),
            can_reduce_access: false,
            editable,
            reason: (!editable).then(|| CONNECT.to_owned()),
            revision: chat.preference_revision(),
        });
        agent
    }

    /// The root's verified create transaction owns this new conversation
    /// until its lease exists. Apply only a reviewed first choice to it.
    pub(super) fn apply_worker_choice(
        &self,
        state: &mut State,
        target: &Target,
        choice: &WorkerThreadChoice,
        providers: &[ProviderInfo],
    ) -> Result<(), Fault> {
        let agent = &state.chats[&target.conversation_id].agent;
        if !target.is_worker_thread()
            || !state.can_choose_provider(agent)
            || !providers.iter().any(|p| {
                p.id == choice.provider && state.role_support(p) && state.accepts_binding(agent, p)
            })
        {
            return Err(Fault("stale_target", STALE.into()));
        }
        let command = Command::SetPreferences {
            target: target.clone(),
            provider: choice.provider.clone(),
            account: choice.account.clone(),
            model: choice.model.clone(),
            effort: choice.effort.clone(),
            options: choice.options.clone(),
            permission: choice.permission,
            pin_read_only: choice.pin_read_only,
            permission_only: false,
            revision: 0,
        };
        self.apply_preferences(state, target, &command, false)
    }

    pub(super) fn save_preferences(
        &self,
        state: &mut State,
        target: &Target,
        command: &Command,
    ) -> Result<(), Fault> {
        let agent = &state.chats[&target.conversation_id].agent;
        let (allowed, reduce_only) =
            self.preference_access(state, agent, &self.provider_info(), Some(command))?;
        let provider = match command {
            Command::SetModel { provider, .. } | Command::SetPreferences { provider, .. } => {
                provider
            }
            _ => unreachable!(),
        };
        if !allowed.contains(provider) {
            return Err(Fault("stale_target", STALE.into()));
        }
        self.apply_preferences(state, target, command, reduce_only)
    }

    fn apply_preferences(
        &self,
        state: &mut State,
        target: &Target,
        command: &Command,
        reduce_only: bool,
    ) -> Result<(), Fault> {
        let agent = &state.chats[&target.conversation_id].agent;
        let provider = match command {
            Command::SetModel { provider, .. } | Command::SetPreferences { provider, .. } => {
                provider
            }
            _ => unreachable!(),
        };
        let account = state
            .verified_account(provider)
            .ok_or_else(|| Fault("stale_target", CONNECT.into()))?;
        match command {
            // Compatibility for old clients. Never clear or override an
            // account-bound explicit choice through the old unversioned op.
            Command::SetModel {
                provider, model, ..
            } => {
                if reduce_only || provider != &agent.provider || agent.preferences.is_some() {
                    return Err(Fault("stale_target", STALE.into()));
                }
                verify_choice(account, model, None)?;
                let chat = state.chat(target)?;
                if chat.agent.actual_model.as_ref() != Some(model) {
                    chat.agent.context_window = None;
                }
                chat.agent.requested_model = Some(model.clone());
                if let Some(assigned) = chat.assigned_effort.as_mut() {
                    assigned.implicit_model = false;
                }
            }
            Command::SetPreferences {
                provider,
                account: expected,
                model,
                effort,
                options,
                permission,
                pin_read_only,
                permission_only,
                revision,
                ..
            } => {
                if expected != &account.identity
                    || *revision != state.chats[&target.conversation_id].preference_revision()
                {
                    return Err(Fault("stale_target", STALE.into()));
                }
                verify_choice(account, model, effort.as_ref())?;
                verify_options(account, model, options)?;
                let chat = &state.chats[&target.conversation_id];
                if reduce_only || *permission_only {
                    let defaults = settings::defaults(&self.home)?;
                    let choice = chat.launch_defaults(&defaults);
                    let prior = agent.launch_preferences(
                        account,
                        &choice,
                        chat.assigned_effort.as_ref(),
                    )?;
                    if provider != &agent.provider
                        || (reduce_only && *permission == FullAccess)
                        || prior.0 != model
                        || &prior.1 != effort
                        || &agent.model_options(&choice, chat.assigned_effort.as_ref()) != options
                    {
                        if reduce_only {
                            return Err(Fault(
                                "blocked",
                                "Only a permission reduction is available while work is paused."
                                    .into(),
                            ));
                        }
                        return Err(Fault("stale_target", STALE.into()));
                    }
                }
                if !chat
                    .choices(state.projects.assigned(target))
                    .contains(permission)
                {
                    return Err(Fault(
                        "blocked",
                        "This session cannot switch to that permission mode. Start a new chat."
                            .into(),
                    ));
                }
                if *permission != ReadOnly
                    && chat.has_edit_assignment()
                    && !(target.is_worker_thread() && state.projects.unallocated(target)?)
                    && !state
                        .projects
                        .checkout(target)?
                        .is_some_and(|c| Some(&c.project_id) == agent.project_id.as_ref())
                {
                    return Err(Fault(
                        "blocked",
                        "Editing requires this implementer's verified project checkout.".into(),
                    ));
                }
                let revision = revision.checked_add(1).ok_or(STALE.to_owned())?;
                if *permission_only && state.can_choose_provider(agent) {
                    // Access is independent of choosing an account. Keep the same
                    // model inheritance and fence stale edits before first use.
                    let chat = state.chat(target)?;
                    if *pin_read_only || chat.permission() != *permission {
                        chat.assigned_permission = Some(*permission);
                        chat.legacy_model_only = false;
                    }
                    chat.initial_preference_revision = Some(revision);
                    return Ok(());
                }
                let chat = state.chat(target)?;
                chat.account.get_or_insert_with(|| expected.clone());
                if chat.agent.provider != *provider
                    || chat.agent.actual_model.as_ref() != Some(model)
                {
                    chat.agent.context_window = None;
                }
                chat.agent.provider = provider.clone();
                chat.agent.requested_model = Some(model.clone());
                // Availability is computed on each projection, never persisted
                // as authority to perform a future write.
                let choice = Preferences {
                    model: Some(model.clone()),
                    effort: effort.clone(),
                    options: options.clone(),
                    permission: *permission,
                    worker_permission: None,
                    worker_permission_limit: None,
                    revision,
                    can_reduce_access: false,
                    editable: false,
                    providers: vec![],
                    permissions: vec![],
                    reason: None,
                };
                chat.store_preferences(choice, *pin_read_only);
            }
            _ => unreachable!(),
        }
        Ok(())
    }
}

#[test]
fn resolution_preserves_a_saved_choice_and_fences_capability_drift() {
    let dir = tempfile::tempdir().unwrap();
    let host = Host::open(&dir.path().join("workspace")).unwrap();
    let mut agent = host.snapshot().agents.remove(0);
    let mut account = Account {
        identity: "test".into(),
        digest: "fixture".into(),
        models: vec!["first".into(), "second".into()],
        efforts: BTreeMap::from([("second".into(), vec!["medium".into()])]),
        ..Default::default()
    };
    let defaults = settings::Selection {
        provider: "codex".into(),
        model: Some("second".into()),
        effort: Some("medium".into()),
        binding: None,
        options: BTreeMap::new(),
    };
    assert!(!agent.preferences.take().unwrap().editable);
    assert_eq!(
        agent.launch_preferences(&account, &defaults, None).unwrap(),
        (&account.models[1], Some("medium".to_owned()))
    );
    agent.requested_model = Some("first".into());
    assert_eq!(
        agent.launch_preferences(&account, &defaults, None).unwrap(),
        (&account.models[0], None)
    );
    agent.requested_model = Some("second".into());
    agent.preferences = Some(Preferences {
        model: agent.requested_model.clone(),
        effort: None,
        options: BTreeMap::new(),
        permission: ReadOnly,
        worker_permission: None,
        worker_permission_limit: None,
        providers: vec![],
        permissions: vec![],
        can_reduce_access: false,
        editable: false,
        revision: 1,
        reason: None,
    });
    assert_eq!(
        agent.launch_preferences(&account, &defaults, None).unwrap(),
        (&account.models[1], None)
    );
    agent.preferences.as_mut().unwrap().effort = Some("medium".into());
    account.efforts.clear();
    assert!(agent.launch_preferences(&account, &defaults, None).is_err());
    agent.provider = "other".into();
    assert!(
        host.preference_access(host.store.state(), &agent, &[], None)
            .is_err()
    );
}

#[test]
fn fresh_main_may_choose_a_verified_provider_but_bound_chats_do_not_move() {
    let dir = tempfile::tempdir().unwrap();
    let host = Host::open(&dir.path().join("workspace")).unwrap();
    let mut state = host.store.state().clone();
    let mut p = host
        .provider_info()
        .into_iter()
        .find(|p| p.id == "claude")
        .unwrap();
    p.state = "connected".into();
    p.models = vec!["verified".into()];
    p.account = Some("private-account".into());
    p.version = Some("2.1.332".into());
    state.providers.insert(
        "claude".into(),
        Account {
            identity: "private-account".into(),
            digest: "approved".into(),
            models: p.models.clone(),
            ..Default::default()
        },
    );
    let agent = state.chats[MAIN].agent.clone();
    assert!(state.verified_catalog(&p));
    // Even a matching account is never offered on an unverified build.
    assert!(!state.role_support(&p));
    assert!(state.accepts_binding(&agent, &p));
    let mut child = agent.clone();
    child.role = "researcher".into();
    assert!(!state.accepts_binding(&child, &p));
    child.provider = "claude".into();
    assert!(state.accepts_binding(&child, &p));
    p.models.push("unverified".into());
    assert!(!state.verified_catalog(&p));
    p.models.pop();
    p.account = Some("another".into());
    assert!(!state.verified_catalog(&p));
    p.account = Some("private-account".into());
    state.chat(&agent.target).unwrap().account = Some("codex-pin".into());
    assert!(!state.accepts_binding(&agent, &p));
}

#[test]
fn unapproved_cursor_cannot_accept_a_batch_send_or_recovered_turn() {
    use crate::providers::{Error, Observation};
    let dir = tempfile::tempdir().unwrap();
    let host = Host::open(&dir.path().join("workspace")).unwrap();
    let mut state = host.store.state().clone();
    let target = state.chats[MAIN].agent.target.clone();
    let id = format!("cli:cursor-{}", "a".repeat(64));
    state.providers.insert(
        "cursor".into(),
        Account {
            identity: id.clone(),
            cli_profile: Some("c".repeat(64)),
            digest: "package".into(),
            models: vec!["model".into()],
            ..Default::default()
        },
    );
    let item = BatchItem {
        id: "child".into(),
        name: "Child".into(),
        role: "researcher".into(),
        provider: "cursor".into(),
        model: "model".into(),
        text: "Research".into(),
        project_id: None,
        hold_seconds: 0,
    };
    assert!(
        state
            .batch(&host.home, &target, "request", &[item])
            .is_err()
    );
    assert_eq!(state.chats.len(), 1);
    let chat = state.chat(&target).unwrap();
    chat.agent.provider = "cursor".into();
    chat.account = Some(id.clone());
    let send = Command::Send {
        chat_reference_ids: vec![],
        target,
        text: "prompt".into(),
        mode: BusyMode::Queue,
        attachments: vec![],
    };
    assert!(state.check_intake(MAIN, &send).is_err());
    assert!(state.chats[MAIN].launch_account(&state).is_err());
    assert!(
        state
            .providers
            .get_mut("cursor")
            .unwrap()
            .set_plan(true)
            .is_ok()
    );
    assert!(state.chats[MAIN].launch_account(&state).is_ok());
    let mut changed = state.providers["cursor"].clone();
    assert!(
        changed
            .invalidate_plan(&Observation::Failure(Error::AccountChanged), Some(&id))
            .is_ok_and(|invalidated| invalidated)
    );
    assert!(changed.verification_required);
    assert!(!changed.plan_allowed("cursor"));
    assert_eq!(changed.verification_reason, Some("account_changed"));
    assert!(
        state
            .providers
            .get_mut("cursor")
            .unwrap()
            .invalidate_plan(&Observation::Failure(Error::Auth), Some(&id))
            .is_ok()
    );
    assert!(state.providers["cursor"].verification_required);
    assert!(!state.providers["cursor"].plan_allowed("cursor"));
    assert!(state.verified_account("cursor").is_none());
    assert!(state.chats[MAIN].launch_account(&state).is_err());
}

#[test]
fn old_chats_keep_their_scope_and_new_delegations_respect_explicit_parent_limits() {
    use serde_json::{from_value, json, to_value};
    let dir = tempfile::tempdir().unwrap();
    let host = Host::open(&dir.path().join("workspace")).unwrap();
    let mut state = to_value(host.store.state()).unwrap();
    state.as_object_mut().unwrap().remove("default_permission");
    let row = state["chats"][MAIN].as_object_mut().unwrap();
    row.remove("assigned_permission");
    row.remove("initial_preference_revision");
    let mut prior: State = from_value(state.clone()).unwrap();
    assert!(prior.default_permission.is_none());
    prior.migrate_permissions().unwrap();
    assert_eq!(prior.default_permission, Some(FullAccess));
    let chat = prior.chats.get_mut(MAIN).unwrap();
    assert_eq!(chat.selected_permission(), None);
    assert_eq!(chat.permission(), ReadOnly);
    assert_eq!(chat.delegation_permission(FullAccess), FullAccess);
    chat.agent.role = "implementer".into();
    chat.agent.project_id = Some("project".into());
    assert_eq!(chat.permission(), WorkspaceEdit);
    assert!(chat.check_project(None).is_err());
    let mut choice = host.snapshot().agents.remove(0).preferences.unwrap();
    choice.permission = WorkspaceEdit;
    chat.agent.preferences = Some(choice.clone());
    chat.legacy_model_only = true;
    assert_eq!(chat.delegation_permission(FullAccess), FullAccess);
    chat.legacy_model_only = false;
    for permission in [ReadOnly, WorkspaceEdit, FullAccess] {
        choice.permission = permission;
        chat.agent.preferences = Some(choice.clone());
        assert_eq!(chat.permission(), permission);
        assert_eq!(chat.delegation_permission(FullAccess), permission);
        assert_eq!(chat.delegation_permission(ReadOnly), ReadOnly);
        let mut next = chat.clone();
        next.agent.role = "coordinator".into();
        next.agent.project_id = None;
        next.agent.preferences = None;
        next.assigned_permission = Some(permission);
        assert_eq!(next.delegation_permission(FullAccess), permission);
        assert!(!next.workspace_edit());
    }
    state["default_permission"] = json!("unknown");
    assert!(from_value::<State>(state).is_err());
}

#[test]
fn cursor_cannot_cross_the_full_access_boundary_on_a_saved_session() {
    let dir = tempfile::tempdir().unwrap();
    let host = Host::open(&dir.path().join("workspace")).unwrap();
    let mut chat = host.store.state().chats[MAIN].clone();
    chat.agent.provider = "cursor".into();
    assert_eq!(chat.choices(false), [ReadOnly, FullAccess]);
    chat.agent.target.session_id = Some("saved".into());
    assert_eq!(chat.choices(false), [FullAccess]);
    chat.assigned_permission = None;
    assert_eq!(chat.choices(false), [ReadOnly]);
    chat.agent.role = "implementer".into();
    chat.agent.project_id = Some("project".into());
    assert_eq!(chat.choices(true), [ReadOnly, WorkspaceEdit]);
    chat.agent.provider = "codex".into();
    assert_eq!(chat.choices(true), [ReadOnly, WorkspaceEdit, FullAccess]);
}

#[test]
fn selected_main_uses_scratch_and_only_children_can_hold_matching_checkouts() {
    let dir = tempfile::tempdir().unwrap();
    let host = Host::open(&dir.path().join("workspace")).unwrap();
    let mut chat = host.store.state().chats[MAIN].clone();
    let checkout = crate::projects::Checkout {
        project_id: "project".into(),
        path: dir.path().to_owned(),
        git_common: Default::default(),
        git_dir: Default::default(),
        git_identity: None,
        lease: "lease".into(),
        branch: "branch".into(),
        base: "initial".into(),
        head: "head".into(),
    };
    chat.agent.project_id = Some(checkout.project_id.clone());
    for permission in [Some(FullAccess), Some(ReadOnly), None] {
        chat.assigned_permission = permission;
        chat.check_project(None).unwrap();
        assert!(!chat.workspace_edit());
        assert!(chat.check_project(Some(&checkout)).is_err());
    }
    chat.agent.target.task_id = "work".into();
    assert!(chat.check_project(None).is_err());
    chat.agent.target.conversation_id = "worker".into();
    chat.agent.parent_id = Some(MAIN.into());
    assert!(chat.check_project(Some(&checkout)).is_err());
    for role in ["researcher", "implementer", "reviewer"] {
        chat.agent.role = role.into();
        chat.agent.project_id = Some(checkout.project_id.clone());
        chat.check_project(Some(&checkout)).unwrap();
        assert!(chat.check_project(None).is_err());
        chat.agent.project_id = Some("different".into());
        assert!(chat.check_project(Some(&checkout)).is_err());
        chat.agent.project_id = None;
        assert!(chat.check_project(Some(&checkout)).is_err());
        assert_eq!(chat.check_project(None).is_ok(), role != "implementer");
    }
}

#[test]
fn only_the_pre_permissions_picker_forced_read_only_on_model_saves() {
    use serde_json::{from_value, json, to_value};
    let dir = tempfile::tempdir().unwrap();
    let host = Host::open(&dir.path().join("workspace")).unwrap();
    let mut row = to_value(host.store.state()).unwrap();
    row.as_object_mut().unwrap().remove("default_permission");
    let main = row["chats"][MAIN].as_object_mut().unwrap();
    main.remove("assigned_permission");
    main.remove("initial_preference_revision");
    // Old SetPreferences persisted the sole role option even for model
    // changes. Never consult the projected list as authorization.
    row["chats"][MAIN]["agent"]["preferences"] = json!({
        "model":"chosen","effort":"high","revision":5,
        "permission":"read_only","permissions":[],"editable":false
    });
    for role in ROLES {
        row["chats"][MAIN]["agent"]["role"] = json!(role);
        let mut prior: State = from_value(row.clone()).unwrap();
        // The store rotates its owner and republishes before Host::open
        // reconciles the domain. A crash there must not lose the marker.
        let rotated = to_value(&prior).unwrap();
        assert!(rotated.get("default_permission").is_none());
        prior = from_value(rotated).unwrap();
        let before = prior.chats[MAIN].agent.clone();
        prior.migrate_permissions().unwrap();
        let restored: State = from_value(to_value(&prior).unwrap()).unwrap();
        let chat = &restored.chats[MAIN];
        assert_eq!(chat.agent, before);
        assert_eq!(chat.permission(), ReadOnly);
        assert_eq!(chat.delegation_permission(ReadOnly), ReadOnly);
        let cap = if role == "implementer" {
            ReadOnly
        } else {
            FullAccess
        };
        assert_eq!(chat.delegation_permission(FullAccess), cap);
        assert_eq!(chat.preference_revision(), 5);

        let mut chat = chat.clone();
        let mut choice = chat.agent.preferences.clone().unwrap();
        for (pin, expected) in [(false, cap), (true, ReadOnly), (false, ReadOnly)] {
            choice.revision += 1;
            choice.model = Some(format!("model-{}", choice.revision));
            chat.store_preferences(choice.clone(), pin);
            chat = from_value(to_value(&chat).unwrap()).unwrap();
            assert_eq!(chat.permission(), ReadOnly);
            assert_eq!(chat.delegation_permission(FullAccess), expected);
        }
    }
    // An older model save can look identical to a deliberate restriction
    // made after upgrade. Preserve that restriction at any revision.
    row["chats"][MAIN]["agent"]["role"] = json!("orchestrator");
    row["default_permission"] = json!("full_access");
    let mut upgraded: State = from_value(row.clone()).unwrap();
    upgraded.migrate_permissions().unwrap();
    assert_eq!(
        upgraded.chats[MAIN].delegation_permission(FullAccess),
        ReadOnly
    );
    row["default_permission"] = json!(null);
    assert!(from_value::<State>(row.clone()).is_err());
    row.as_object_mut().unwrap().remove("default_permission");
    row["chats"][MAIN]["assigned_permission"] = json!("read_only");
    let mut incomplete: State = from_value(row).unwrap();
    assert!(incomplete.migrate_permissions().is_err());
}
