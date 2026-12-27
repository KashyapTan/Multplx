//! One non-interactive catalog read per eligible older connection.
//! The existing setup owner records the process and verifies its exit.
use super::*;
use crate::providers::Config;
use std::collections::BTreeSet;

#[derive(Default)]
pub(in crate::host) struct Pending(BTreeSet<(String, String)>);

impl Account {
    fn needs_labels(&self, provider: &str) -> bool {
        !self.model_labels_checked
            && !self.models.is_empty()
            && !self.verification_required
            && !self.catalog_refresh_required
            && self.source() == AuthSource::Cli
            && self.matches_source(provider)
            && !self.digest.is_empty()
            && self.plan_allowed(provider)
            && self.check_usage().is_ok()
    }
}

impl Pending {
    // Claim before preparation. A transient failure can retry on another
    // owner attachment or explicit verification, never on an idle timer.
    fn claim(&mut self, provider: &str, account: &Account) -> bool {
        account.needs_labels(provider) && self.0.insert((provider.into(), account.digest.clone()))
    }

    pub(in crate::host) fn refresh_one(&mut self, host: &mut Host) -> Result<(), Fault> {
        let state = host.store.state();
        if host.quitting
            || !host.connected
            || !host.runs.is_empty()
            || !state.pending_quits.is_empty()
            || !state.providers.values().any(|a| !a.model_labels_checked)
            || state.operations.values().any(|op| !op.completed)
            || state
                .chats
                .values()
                .any(|c| c.execution.is_some() || c.queue.active().is_some())
        {
            return Ok(());
        }
        let Some((provider, account)) = state.providers.iter().find(|(id, account)| {
            state.upgrades.blocked(id).is_none()
                && !host.signed_out.contains(*id)
                && self.claim(id, account)
        }) else {
            return Ok(());
        };
        let target = Target {
            turn_id: None,
            session_id: None,
            execution_id: format!("probe-{}", host.store.cursor()),
            ..state.chats[MAIN].agent.target.clone()
        };
        let Ok(config) = host.label_config(&target, provider, account) else {
            return Ok(());
        };
        // Internal keys contain a space, which is invalid in client IDs.
        let id = format!("model labels {provider}");
        let probe = Probe {
            id: id.clone(),
            labels_only: true,
            expected: Some(account.identity.clone()),
            account: Account {
                connection_id: account.connection_id.clone(),
                digest: config.sha256.clone(),
                cli_profile: config
                    .existing_codex
                    .clone()
                    .or_else(|| config.existing_native.clone()),
                ..Default::default()
            },
            ..Default::default()
        };
        let mut next = state.clone();
        next.operations.insert(
            id.clone(),
            Operation {
                provider: provider.clone(),
                labels_only: true,
                ..Default::default()
            },
        );
        host.store.commit(next)?;
        if host.launch(target, config, None, Some(probe)).is_err() {
            let mut next = host.store.state().clone();
            next.operations.remove(&id);
            host.store.commit(next)?;
        }
        Ok(())
    }
}

impl Host {
    fn label_config(
        &self,
        target: &Target,
        provider: &str,
        account: &Account,
    ) -> Result<Config, String> {
        let cwd = self.scratch(target)?;
        let mut config = self
            .registry
            .prepare(target, provider, "orchestrator", "", &cwd, None, false)
            .map_err(|e| e.to_string())?;
        if config.sha256 != account.digest {
            return Err(accounts::VERIFY.into());
        }
        config.probe = true;
        config.model_labels_only = true;
        config.account = Some(account.identity.clone());
        if provider == "codex" {
            config.codex_workspace_approved = account.codex_workspace_approved;
            config.codex_hooks_approved = account.codex_hooks_approved;
            config.personal_instructions_approved = account.personal_instructions_approved;
        }
        // Read the existing profile only. A failed read must not launch
        // login, adopt a different profile or rewrite connection settings.
        let profile = account.cli_profile.as_deref().ok_or(accounts::VERIFY)?;
        self.registry
            .use_cli_profile(&mut config, Some(profile))
            .map_err(|e| e.to_string())?;
        Ok(config)
    }
}

impl Probe {
    pub(super) fn publish_model_labels(
        &mut self,
        state: &mut State,
        provider: &str,
    ) -> Result<(), String> {
        if state.upgrades.blocked(provider).is_some() {
            return Err(accounts::VERIFY.into());
        }
        let active = state.providers.get_mut(provider).ok_or(accounts::VERIFY)?;
        self.merge_model_labels(active, provider)
    }

    fn merge_model_labels(&mut self, active: &mut Account, provider: &str) -> Result<(), String> {
        let candidate = &mut self.account;
        if !self.completed
            || !active.needs_labels(provider)
            || self.expected.as_ref() != Some(&active.identity)
            || candidate.identity != active.identity
            || candidate.digest != active.digest
            || candidate.cli_profile != active.cli_profile
            || candidate.connection_id != active.connection_id
        {
            return Err(accounts::VERIFY.into());
        }
        // Preserve the reviewed model set, preferences and grant identity.
        let ids: BTreeSet<_> = active.models.iter().collect();
        let shared: BTreeSet<_> = candidate
            .models
            .iter()
            .filter(|id| ids.contains(*id))
            .collect();
        if shared.is_empty() {
            return Err(accounts::VERIFY.into());
        }
        // A newly offered, unreviewed ID or label must not turn into a
        // uniquely routable name just because that ID is outside the pin.
        use crate::providers::common::model_spelling;
        let outside: BTreeSet<_> = candidate
            .models
            .iter()
            .filter(|id| !shared.contains(*id))
            .flat_map(|id| std::iter::once(id).chain(candidate.model_labels.get(id)))
            .map(|label| model_spelling(label))
            .collect();
        candidate
            .model_labels
            .retain(|id, label| shared.contains(id) && !outside.contains(&model_spelling(label)));
        active.model_labels = std::mem::take(&mut candidate.model_labels);
        active.model_labels_checked = true;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn saved() -> Account {
        serde_json::from_value(serde_json::json!({
            "identity":"cli:original","cli_profile":"profile","digest":"installed",
            "connection_id":"first","verified_at_ms":234,"display":"masked",
            "models":["preferred","alternate"],"efforts":{"preferred":["high"]},
            "personal_instructions_approved":true,"codex_hooks_approved":true,
            "codex_workspace_approved":true,"plan_approval":"unchanged"
        }))
        .unwrap()
    }

    fn read() -> Probe {
        let mut account = saved();
        account.models = vec!["new".into(), "preferred".into()];
        account.model_labels = [
            ("new".into(), "New".into()),
            ("preferred".into(), "GPT-6.3 Astra".into()),
        ]
        .into();
        account.display = Some("different".into());
        account.efforts.clear();
        Probe {
            expected: Some(account.identity.clone()),
            account,
            labels_only: true,
            completed: true,
            ..Default::default()
        }
    }

    #[test]
    fn model_labels_upgrade_only_updates_labels_on_reviewed_ids() {
        let mut account = saved();
        assert!(!account.model_labels_checked && account.model_labels.is_empty());
        let mut expected = serde_json::to_value(&account).unwrap();
        expected["model_labels"] = serde_json::json!({"preferred":"GPT-6.3 Astra"});
        expected["model_labels_checked"] = serde_json::json!(true);
        read().merge_model_labels(&mut account, "codex").unwrap();
        assert_eq!(serde_json::to_value(&account).unwrap(), expected);
        let reloaded: Account = serde_json::from_value(expected).unwrap();
        assert!(!Pending::default().claim("codex", &reloaded));
    }

    #[test]
    fn model_labels_new_unreviewed_id_or_label_cannot_create_a_unique_match() {
        for shadow in ["New", "other"] {
            let mut probe = read();
            probe
                .account
                .model_labels
                .insert("new".into(), "Other".into());
            probe
                .account
                .model_labels
                .insert("preferred".into(), shadow.into());
            let mut account = saved();
            probe.merge_model_labels(&mut account, "codex").unwrap();
            assert!(account.model_labels.is_empty());
        }
    }

    #[test]
    fn model_labels_empty_success_survives_restore_and_failures_cannot_loop() {
        let mut account = saved();
        let mut owner = Pending::default();
        assert!(owner.claim("codex", &account));
        // A failed launch leaves the persisted account untouched.
        assert!(!owner.claim("codex", &account));
        assert!(Pending::default().claim("codex", &account));
        let mut probe = read();
        probe.account.model_labels.clear();
        probe.merge_model_labels(&mut account, "codex").unwrap();
        let reloaded: Account =
            serde_json::from_value(serde_json::to_value(account).unwrap()).unwrap();
        assert!(reloaded.model_labels_checked && reloaded.model_labels.is_empty());
        assert!(!Pending::default().claim("codex", &reloaded));
    }

    #[test]
    fn model_labels_upgrade_fences_stale_or_blocked_connections() {
        for fault in 0..8 {
            let mut account = saved();
            let mut probe = read();
            match fault {
                0 => probe.account.identity = "cli:other".into(),
                1 => probe.account.cli_profile = Some("different".into()),
                2 => probe.account.digest = "changed".into(),
                3 => probe.account.connection_id = None,
                4 => probe.expected = None,
                5 => account.verification_required = true,
                6 => probe.completed = false,
                _ => probe.account.models = vec!["new".into()],
            }
            let before = serde_json::to_value(&account).unwrap();
            assert!(probe.merge_model_labels(&mut account, "codex").is_err());
            assert_eq!(serde_json::to_value(&account).unwrap(), before);
        }
        let mut account = saved();
        account.plan_approval = None;
        let mut owner = Pending::default();
        assert!(!owner.claim("cursor", &account));
        account.verification_required = true;
        assert!(!owner.claim("codex", &account));
        let mut probe = read();
        assert!(!probe.can_publish(false, false));
        assert!(!probe.can_publish(true, true));
        assert!(probe.can_publish(true, false));
        probe.cancel_id = Some("cancel".into());
        assert!(!probe.can_publish(true, false));
    }

    #[test]
    fn model_labels_pending_read_keeps_turns_and_discovery_available() {
        let mut state = State::initial(&Lease {
            root_id: "root".into(),
            owner_id: "owner".into(),
            epoch: 1,
        });
        state.providers.insert("codex".into(), saved());
        state.operations.insert(
            "model labels codex".into(),
            Operation {
                labels_only: true,
                provider: "codex".into(),
                ..Default::default()
            },
        );
        assert!(!state.setup_pending("codex", true));
        assert!(state.setup_pending("codex", false));
        assert!(!state.conflicts_with_read("codex", true));
        assert!(!state.conflicts_with_read("codex", false));
        // An unverified installation cannot publish even a matching account.
        assert!(read().publish_model_labels(&mut state, "codex").is_err());
        assert!(!state.providers["codex"].model_labels_checked);
    }
}
