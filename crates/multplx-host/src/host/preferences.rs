//! Preferences describe the next intentional turn. Saving them cannot start,
//! approve, interrupt or replace a session. Provider observations stay intact.
use super::*;
use FileAccess::{ReadOnly, WorkspaceEdit};
use setup::Account;

const CONNECT: &str = "Connect the original provider account before changing this conversation.";
const STALE: &str = "These preferences changed. Refresh before saving.";

impl Agent {
    // A preference can narrow an assignment. The caller must separately
    // verify the actual checkout before granting any write access.
    pub(super) fn workspace_edit(&self) -> bool {
        self.role == "implementer"
            && self.project_id.is_some()
            && self
                .preferences
                .as_ref()
                .is_none_or(|p| p.permission == WorkspaceEdit)
    }

    fn next_choice<'a>(
        &'a self,
        account: Option<&'a Account>,
        defaults: &'a settings::Selection,
    ) -> (Option<&'a String>, Option<String>) {
        let model = self
            .requested_model
            .as_ref()
            .or(defaults.model.as_ref())
            .or_else(|| account?.models.first());
        let effort = match &self.preferences {
            Some(choice) => choice.effort.clone(),
            None => defaults.effort.clone().filter(|effort| {
                account
                    .and_then(|a| a.efforts.get(model?))
                    .is_some_and(|allowed| allowed.contains(effort))
            }),
        };
        (model, effort)
    }

    pub(super) fn launch_preferences<'a>(
        &'a self,
        account: &'a Account,
        defaults: &'a settings::Selection,
    ) -> Result<(&'a String, Option<String>), String> {
        let (model, effort) = self.next_choice(Some(account), defaults);
        let model = model.ok_or("No verified model")?;
        verify_choice(account, model, effort.as_ref())?;
        Ok((model, effort))
    }
}

fn verify_choice(account: &Account, model: &String, effort: Option<&String>) -> Result<(), String> {
    if !account.models.contains(model) {
        return Err("Model not verified by this provider".into());
    }
    if effort.is_some_and(|e| {
        e == "ultra"
            || !account
                .efforts
                .get(model)
                .is_some_and(|allowed| allowed.contains(e))
    }) {
        return Err("Choose a verified reasoning effort for this model.".into());
    }
    Ok(())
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

impl State {
    pub(super) fn require_plan(&self, provider: &str) -> Result<(), &'static str> {
        if provider == "cursor"
            && !self
                .verified_account(provider)
                .is_some_and(|a| a.plan_allowed(provider))
        {
            return Err(PLAN);
        }
        Ok(())
    }

    fn role_support(&self, p: &ProviderInfo) -> bool {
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
            && self.upgrades.blocked(&p.id).is_none()
            && account.check_usage().is_ok()
            && self.require_plan(&p.id).is_ok()
            && matches!(
                (p.id.as_str(), p.version.as_deref()),
                ("codex", Some("0.174.0" | "0.177.4"))
                    | ("claude", Some("2.1.332"))
                    | ("cursor", Some("2026.10.01-e373342"))
            )
    }

    fn offers(&self, agent: &Agent, p: &ProviderInfo) -> bool {
        let t = &agent.target;
        let chat = &self.chats[&t.conversation_id];
        if !self.role_support(p) || !ROLES.contains(&agent.role.as_str()) {
            return false;
        }
        if agent.provider == p.id {
            return chat
                .account
                .as_ref()
                .is_none_or(|pin| p.account.as_ref() == Some(pin));
        }
        t.conversation_id == MAIN
            && t.task_id == MAIN
            && agent.role == "orchestrator"
            && t.session_id.is_none()
            && chat.account.is_none()
            && agent.preferences.is_none()
            && agent.messages.is_empty()
            && self.tree.quiescent(t).is_ok()
    }
}

impl Host {
    fn preference_access(
        &self,
        state: &State,
        agent: &Agent,
        providers: &[ProviderInfo],
    ) -> Result<Vec<String>, Fault> {
        self.lifecycle_ready(state, &agent.target)?;
        let allowed: Vec<_> = providers
            .iter()
            .filter(|p| state.offers(agent, p))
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
        Ok(allowed)
    }

    pub(super) fn project_preferences(&self, snapshot: &mut Snapshot) {
        let state = self.store.state();
        // One read for the whole projection. No Git, provider or setup
        // operations on read. A save and a launch both recheck the lease.
        let defaults = settings::defaults(&self.home);
        for p in &mut snapshot.providers {
            if state.role_support(p) {
                p.roles = ROLES.map(String::from).into();
            }
        }
        for agent in &mut snapshot.agents {
            let selection = defaults
                .as_ref()
                .map(|d| settings::selected(d, &agent.role, &agent.provider))
                .unwrap_or_default();
            let account = state.verified_account(&agent.provider);
            let (model, effort) = agent.next_choice(account, &selection);
            let access = self.preference_access(state, agent, &snapshot.providers);
            let providers = access.as_ref().cloned().unwrap_or_default();
            let reason = access
                .err()
                .map(|f| f.1)
                .or_else(|| defaults.as_ref().err().cloned());
            let mut permissions = vec![ReadOnly];
            if agent.role == "implementer"
                && agent.project_id.is_some()
                && state.projects.retained(&agent.target)
            {
                permissions.push(WorkspaceEdit);
            }
            agent.preferences = Some(Preferences {
                providers,
                model: model.cloned(),
                effort,
                permission: if agent.workspace_edit() {
                    WorkspaceEdit
                } else {
                    ReadOnly
                },
                permissions,
                editable: reason.is_none(),
                revision: agent.preferences.as_ref().map_or(0, |p| p.revision),
                reason,
            });
        }
    }

    pub(super) fn save_preferences(
        &self,
        state: &mut State,
        target: &Target,
        command: &Command,
    ) -> Result<(), Fault> {
        let agent = &state.chats[&target.conversation_id].agent;
        let allowed = self.preference_access(state, agent, &self.provider_info())?;
        let provider = match command {
            Command::SetModel { provider, .. } | Command::SetPreferences { provider, .. } => {
                provider
            }
            _ => unreachable!(),
        };
        if !allowed.contains(provider) {
            return Err(Fault("stale_target", STALE.into()));
        }
        let account = state
            .verified_account(provider)
            .ok_or_else(|| Fault("stale_target", CONNECT.into()))?;
        match command {
            // Compatibility for old clients. Never clear or override an
            // account-bound explicit choice through the old unversioned op.
            Command::SetModel {
                provider, model, ..
            } => {
                if provider != &agent.provider || agent.preferences.is_some() {
                    return Err(Fault("stale_target", STALE.into()));
                }
                verify_choice(account, model, None)?;
                state.chat(target)?.agent.requested_model = Some(model.clone());
            }
            Command::SetPreferences {
                provider,
                account: expected,
                model,
                effort,
                permission,
                revision,
                ..
            } => {
                if expected != &account.identity
                    || *revision != agent.preferences.as_ref().map_or(0, |p| p.revision)
                {
                    return Err(Fault("stale_target", STALE.into()));
                }
                verify_choice(account, model, effort.as_ref())?;
                if *permission == WorkspaceEdit
                    && !(agent.role == "implementer"
                        && agent.project_id.is_some()
                        && state
                            .projects
                            .checkout(target)?
                            .is_some_and(|c| Some(&c.project_id) == agent.project_id.as_ref()))
                {
                    return Err(Fault(
                        "blocked",
                        "Editing requires this implementer's verified project checkout.".into(),
                    ));
                }
                let revision = revision.checked_add(1).ok_or(STALE.to_owned())?;
                let chat = state.chat(target)?;
                chat.account.get_or_insert_with(|| expected.clone());
                chat.agent.provider = provider.clone();
                chat.agent.requested_model = Some(model.clone());
                // Availability is computed on each projection, never persisted
                // as authority to perform a future write.
                chat.agent.preferences = Some(Preferences {
                    model: Some(model.clone()),
                    effort: effort.clone(),
                    permission: permission.clone(),
                    revision,
                    editable: false,
                    providers: vec![],
                    permissions: vec![],
                    reason: None,
                });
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
    };
    assert!(!agent.preferences.take().unwrap().editable);
    assert_eq!(
        agent.launch_preferences(&account, &defaults).unwrap(),
        (&account.models[1], Some("medium".to_owned()))
    );
    agent.requested_model = Some("first".into());
    assert_eq!(
        agent.launch_preferences(&account, &defaults).unwrap(),
        (&account.models[0], None)
    );
    agent.requested_model = Some("second".into());
    agent.preferences = Some(Preferences {
        model: agent.requested_model.clone(),
        effort: None,
        permission: ReadOnly,
        providers: vec![],
        permissions: vec![],
        editable: false,
        revision: 1,
        reason: None,
    });
    assert_eq!(
        agent.launch_preferences(&account, &defaults).unwrap(),
        (&account.models[1], None)
    );
    agent.preferences.as_mut().unwrap().effort = Some("medium".into());
    account.efforts.clear();
    assert!(agent.launch_preferences(&account, &defaults).is_err());
    agent.provider = "other".into();
    assert!(
        host.preference_access(host.store.state(), &agent, &[])
            .is_err()
    );
}
