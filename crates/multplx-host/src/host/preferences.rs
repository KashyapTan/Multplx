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

impl Host {
    fn preference_access(
        &self,
        state: &State,
        agent: &Agent,
        providers: &[ProviderInfo],
    ) -> Result<(), Fault> {
        let t = &agent.target;
        if agent.provider != "codex" {
            return Err(Fault(
                "blocked",
                "This provider does not support conversation preferences.".into(),
            ));
        }
        self.lifecycle_ready(state, t)?;
        if let Some(reason) = state.upgrades.blocked(&agent.provider) {
            return Err(Fault("blocked", reason));
        }
        let account = state
            .verified_account(&agent.provider)
            .ok_or_else(|| Fault("blocked", CONNECT.into()))?;
        if !providers.iter().any(|p| {
            p.id == agent.provider
                && p.state == "connected"
                && p.account.as_ref() == Some(&account.identity)
        }) || state.chats[&t.conversation_id]
            .account
            .as_ref()
            .is_some_and(|pin| pin != &account.identity)
        {
            return Err(Fault("stale_target", CONNECT.into()));
        }
        Ok(())
    }

    pub(super) fn project_preferences(&self, snapshot: &mut Snapshot) {
        let state = self.store.state();
        // One read for the whole projection. No Git, provider or setup
        // operations on read. A save and a launch both recheck the lease.
        let defaults = settings::defaults(&self.home);
        for agent in &mut snapshot.agents {
            let selection = defaults
                .as_ref()
                .map(|d| settings::selected(d, &agent.role, &agent.provider))
                .unwrap_or_default();
            let account = state.verified_account(&agent.provider);
            let (model, effort) = agent.next_choice(account, &selection);
            let reason = self
                .preference_access(state, agent, &snapshot.providers)
                .err()
                .map(|f| f.1)
                .or_else(|| defaults.as_ref().err().cloned());
            let mut permissions = vec![ReadOnly];
            if agent.provider == "codex"
                && agent.role == "implementer"
                && agent.project_id.is_some()
                && state.projects.retained(&agent.target)
            {
                permissions.push(WorkspaceEdit);
            }
            agent.preferences = Some(Preferences {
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
        self.preference_access(state, agent, &self.provider_info())?;
        let account = &state.providers[&agent.provider];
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
                if provider != &agent.provider
                    || expected != &account.identity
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
                chat.agent.requested_model = Some(model.clone());
                // Availability is computed on each projection, never persisted
                // as authority to perform a future write.
                chat.agent.preferences = Some(Preferences {
                    model: Some(model.clone()),
                    effort: effort.clone(),
                    permission: permission.clone(),
                    revision,
                    editable: false,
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
