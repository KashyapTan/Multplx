//! Full Access requests trust only for the current assignment's verified
//! launch directory. Restricted sessions require an explicit user review.
use super::{Host, State, Target, accounts};
use crate::providers::{Config, cursor::workspace_approval};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::path::Path;

const CHANGED: &str =
    "The Cursor workspace or profile changed. Review workspace trust in Models before continuing.";

struct Review {
    details: Value,
    approval: String,
}

// Starting a turn assigns a fresh execution ID. Scope the pending grant to
// the assignment, not that volatile ID or any particular queued message.
fn approval(target: &Target, account: &str, digest: &str, pin: &str) -> String {
    let mut assignment = target.clone();
    assignment.execution_id.clear();
    let fields = json!([assignment, account, digest, pin]);
    format!("{:x}", Sha256::digest(fields.to_string()))
}

fn directory_key(cwd: &Path) -> String {
    format!(
        "directory:{:x}",
        Sha256::digest(cwd.as_os_str().as_encoded_bytes())
    )
}

impl State {
    pub(super) fn cancel_pending_workspace_approvals(&mut self) {
        // Disconnect cannot undo an existing native grant. Keep its path
        // identity so a replacement still requires an explicit review.
        self.workspace_approval
            .retain(|key, _| !key.starts_with("pending:"));
    }
}

impl Host {
    fn workspace_review(&self, provider: &str, conversation_id: &str) -> Result<Review, String> {
        let state = self.store.state();
        let chat = state
            .chats
            .get(conversation_id)
            .filter(|chat| {
                state.in_selected_session(conversation_id)
                    && provider == "cursor"
                    && chat.agent.provider == provider
                    && !chat.agent.archived
            })
            .ok_or("Select an open Cursor conversation.")?;
        if chat.queue.active().is_some() || chat.execution.is_some() {
            return Err(
                "Wait for the current turn to finish before reviewing workspace trust.".into(),
            );
        }
        let account = state
            .verified_account(provider)
            .filter(|a| chat.account.as_ref().is_none_or(|id| id == &a.identity))
            .ok_or(accounts::VERIFY)?;
        let profile = account.cli_profile.as_deref().ok_or(accounts::VERIFY)?;
        let target = &chat.agent.target;
        // Mirror Host::prepared. Never accept a path from a client, a
        // project selection, or a provider error message.
        let checkout = state.projects.checkout(target)?;
        chat.check_project(checkout.as_ref())?;
        let scratch = checkout.is_none();
        let cwd = match checkout {
            Some(c) => c.path,
            None => self.scratch(target)?,
        };
        let path = cwd
            .to_str()
            .filter(|p| !p.chars().any(char::is_control))
            .ok_or(CHANGED)?;
        let pin = workspace_approval(profile, &cwd).map_err(|e| e.to_string())?;
        let approval = approval(target, &account.identity, &account.digest, &pin);
        let token = format!(
            "{:x}",
            Sha256::digest(json!([target, account.connection_id, approval]).to_string())
        );
        Ok(Review {
            details: json!({"path":path, "scratch":scratch, "profile":profile,
                "account":account.identity, "token":token}),
            approval,
        })
    }

    pub(super) fn review_workspace(
        &self,
        provider: &str,
        conversation_id: &str,
    ) -> Result<Value, String> {
        Ok(self.workspace_review(provider, conversation_id)?.details)
    }

    pub(super) fn trust_workspace(
        &self,
        next: &mut State,
        provider: &str,
        conversation_id: &str,
        token: &str,
    ) -> Result<(), String> {
        let review = self.workspace_review(provider, conversation_id)?;
        if review.details["token"] != token {
            return Err(CHANGED.into());
        }
        let account = next.verified_account(provider).ok_or(accounts::VERIFY)?;
        if self.registry.digest(provider).ok().as_ref() != Some(&account.digest)
            || !self.cursor_profile_matches(account)
        {
            return Err(accounts::VERIFY.into());
        }
        next.workspace_approval
            .insert(format!("pending:{conversation_id}"), review.approval);
        Ok(())
    }

    // Cursor's native marker can survive path reuse. Keep our own directory
    // identity fence after a grant, without issuing --trust again.
    pub(super) fn check_workspace_identity(&self, config: &Config) -> Result<(), String> {
        if config.provider == "cursor"
            && let Some(pin) = self
                .store
                .state()
                .workspace_approval
                .get(&directory_key(&config.cwd))
        {
            let profile = config.existing_native.as_deref().ok_or(accounts::VERIFY)?;
            if &workspace_approval(profile, &config.cwd).map_err(|_| CHANGED)? != pin {
                return Err(CHANGED.into());
            }
        }
        Ok(())
    }

    pub(super) fn apply_workspace_approval(
        &mut self,
        target: &Target,
        config: &mut Config,
    ) -> Result<(), String> {
        config.cursor_workspace_approval = None;
        if config.provider != "cursor" || config.probe || config.verify_checkpoint {
            return Ok(());
        }
        let key = format!("pending:{}", target.conversation_id);
        let state = self.store.state();
        let pending = state.workspace_approval.get(&key);
        if pending.is_none() {
            self.check_workspace_identity(config)?;
            if !crate::providers::policy::McpPolicy::for_config(config).full() {
                return Ok(());
            }
            // Mirror prepared(), including a side chat's inherited workspace.
            // A provider-supplied path or a project selection alone is never a grant.
            let chat = state.chats.get(&target.conversation_id).ok_or(CHANGED)?;
            let workspace = state.workspace_target(target)?;
            let checkout = state.projects.checkout(workspace)?;
            chat.check_project(checkout.as_ref())?;
            let assigned = match checkout {
                Some(checkout) => checkout.path,
                None => self.scratch(workspace)?,
            };
            let account = state.verified_account("cursor").ok_or(accounts::VERIFY)?;
            if &chat.agent.target != target
                || chat.agent.provider != "cursor"
                || config.cwd != assigned
                || config.account.as_ref() != Some(&account.identity)
                || config.existing_native != account.cli_profile
                || config.sha256 != account.digest
            {
                return Err(CHANGED.into());
            }
            if state
                .workspace_approval
                .contains_key(&directory_key(&assigned))
            {
                return Ok(());
            }
        }
        let profile = config.existing_native.as_deref().ok_or(accounts::VERIFY)?;
        let account = config.account.as_deref().ok_or(accounts::VERIFY)?;
        let pin = workspace_approval(profile, &config.cwd).map_err(|_| CHANGED)?;
        if pending
            .is_some_and(|expected| &approval(target, account, &config.sha256, &pin) != expected)
        {
            return Err(CHANGED.into());
        }
        // Consume durably before any launch. A failed or interrupted spawn
        // must never cause a later automatic retry to persist trust again.
        let mut next = state.clone();
        next.workspace_approval.remove(&key);
        next.workspace_approval
            .insert(directory_key(&config.cwd), pin.clone());
        self.store.commit(next).map_err(|e| e.to_string())?;
        config.cursor_workspace_approval = Some(pin);
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::host::{BatchItem, MAIN, setup::Account};
    use std::{fs, os::unix::fs::symlink};
    use tempfile::TempDir;

    fn fixture() -> (TempDir, Host, Target, Config) {
        let temp = TempDir::new().unwrap();
        let mut host = Host::open(&temp.path().join("workspace")).unwrap();
        let mut state = host.store.state().clone();
        let chat = state.chats.get_mut(MAIN).unwrap();
        chat.agent.provider = "cursor".into();
        let target = chat.agent.target.clone();
        let account = Account {
            identity: format!("cli:cursor-{}", "a".repeat(64)),
            cli_profile: Some("b".repeat(64)),
            digest: "package".into(),
            models: vec!["model".into()],
            ..Default::default()
        };
        let config = Config {
            provider: "cursor".into(),
            cwd: host.scratch(&target).unwrap(),
            existing_native: account.cli_profile.clone(),
            account: Some(account.identity.clone()),
            sha256: account.digest.clone(),
            ..Default::default()
        };
        state.providers.insert("cursor".into(), account);
        host.store.commit(state).unwrap();
        (temp, host, target, config)
    }

    // Simulate the grant after native registry verification. The unit test
    // registry has no live provider or native user profile.
    fn grant(host: &mut Host, target: &Target) {
        let review = host
            .workspace_review("cursor", &target.conversation_id)
            .unwrap();
        let mut state = host.store.state().clone();
        state.workspace_approval.insert(
            format!("pending:{}", target.conversation_id),
            review.approval,
        );
        host.store.commit(state).unwrap();
    }

    #[test]
    fn review_only_returns_host_owned_scratch_and_requires_current_cursor_identity() {
        let (tmp, host, _, config) = fixture();
        let mut state = host.store.state().clone();
        let review = host.review_workspace("cursor", MAIN).unwrap();
        assert_eq!(review["scratch"], true);
        assert_eq!(review["path"], json!(config.cwd));
        assert!(state.workspace_approval.is_empty());
        assert!(host.review_workspace("codex", MAIN).is_err());
        assert!(host.review_workspace("cursor", "other").is_err());
        let token = review["token"].as_str().unwrap();
        assert_eq!(token.len(), 64);
        assert_eq!(
            host.trust_workspace(&mut state, "cursor", MAIN, token)
                .unwrap_err(),
            accounts::VERIFY
        );
        fs::rename(&config.cwd, tmp.path().join("old")).unwrap();
        assert_eq!(
            host.trust_workspace(&mut state, "cursor", MAIN, token)
                .unwrap_err(),
            CHANGED
        );
        assert!(state.workspace_approval.is_empty());
        fs::remove_dir(&config.cwd).unwrap();
        symlink(tmp.path().join("old"), &config.cwd).unwrap();
        assert!(host.review_workspace("cursor", MAIN).is_err());
    }

    #[test]
    fn full_access_only_trusts_the_bound_scratch_folder_once() {
        let (tmp, mut host, target, mut config) = fixture();
        config.full_access = true;
        let scratch = config.cwd.clone();
        config.cwd = tmp.path().to_owned();
        assert!(host.apply_workspace_approval(&target, &mut config).is_err());
        assert!(config.cursor_workspace_approval.is_none());
        config.cwd = scratch;
        let account = config.account.take();
        assert!(host.apply_workspace_approval(&target, &mut config).is_err());
        config.account = account;
        host.apply_workspace_approval(&target, &mut config).unwrap();
        assert!(config.cursor_workspace_approval.is_some());
        host.apply_workspace_approval(&target, &mut config).unwrap();
        assert!(config.cursor_workspace_approval.is_none());
        fs::rename(&config.cwd, tmp.path().join("old")).unwrap();
        fs::create_dir(&config.cwd).unwrap();
        assert!(host.apply_workspace_approval(&target, &mut config).is_err());
    }

    #[test]
    fn only_one_matching_turn_can_consume_trust_and_billing_is_independent() {
        let (_tmp, mut host, mut target, mut config) = fixture();
        host.apply_workspace_approval(&target, &mut config).unwrap();
        assert!(config.cursor_workspace_approval.is_none());
        grant(&mut host, &target);
        assert!(host.store.state().require_plan("cursor").is_err());
        config.probe = true;
        host.apply_workspace_approval(&target, &mut config).unwrap();
        assert!(config.cursor_workspace_approval.is_none());
        config.probe = false;
        config.verify_checkpoint = true;
        host.apply_workspace_approval(&target, &mut config).unwrap();
        assert!(config.cursor_workspace_approval.is_none());
        config.verify_checkpoint = false;
        target.execution_id = "new-turn".into();
        host.apply_workspace_approval(&target, &mut config).unwrap();
        assert!(config.cursor_workspace_approval.is_some());
        host.apply_workspace_approval(&target, &mut config).unwrap();
        assert!(config.cursor_workspace_approval.is_none());
        assert!(host.store.state().require_plan("cursor").is_err());
    }

    #[test]
    fn account_profile_revision_and_directory_swaps_do_not_inherit_trust() {
        let (tmp, mut host, target, mut config) = fixture();
        grant(&mut host, &target);
        for mut changed in [
            Config {
                account: Some("other".into()),
                ..config.clone()
            },
            Config {
                existing_native: Some("c".repeat(64)),
                ..config.clone()
            },
            Config {
                sha256: "upgrade".into(),
                ..config.clone()
            },
            Config {
                cwd: tmp.path().canonicalize().unwrap(),
                ..config.clone()
            },
        ] {
            assert!(
                host.apply_workspace_approval(&target, &mut changed)
                    .is_err()
            );
            assert!(changed.cursor_workspace_approval.is_none());
        }
        let mut revised = target.clone();
        revised.revision += 1;
        assert!(
            host.apply_workspace_approval(&revised, &mut config)
                .is_err()
        );
        fs::rename(&config.cwd, tmp.path().join("prior")).unwrap();
        host.scratch(&target).unwrap();
        assert!(host.apply_workspace_approval(&target, &mut config).is_err());
        grant(&mut host, &target);
        host.apply_workspace_approval(&target, &mut config).unwrap();
        fs::rename(&config.cwd, tmp.path().join("replaced")).unwrap();
        host.scratch(&target).unwrap();
        assert!(host.check_workspace_identity(&config).is_err());
        assert!(host.apply_workspace_approval(&target, &mut config).is_err());
    }

    #[test]
    fn disconnect_cancels_unused_approvals_but_keeps_directory_checks() {
        let (tmp, mut host, target, mut config) = fixture();
        grant(&mut host, &target);
        host.apply_workspace_approval(&target, &mut config).unwrap();
        grant(&mut host, &target);
        let mut state = host.store.state().clone();
        let old_review = host.review_workspace("cursor", MAIN).unwrap();
        let mut account = state.providers["cursor"].clone();
        assert!(
            host.disconnect(&mut state, "cursor", config.account.as_deref().unwrap())
                .is_ok()
        );
        account.connection_id = Some("reconnected".into());
        state.providers.insert("cursor".into(), account);
        host.store.commit(state).unwrap();
        let new_review = host.review_workspace("cursor", MAIN).unwrap();
        assert_ne!(old_review["token"], new_review["token"]);
        host.apply_workspace_approval(&target, &mut config).unwrap();
        assert!(config.cursor_workspace_approval.is_none());
        fs::rename(&config.cwd, tmp.path().join("old")).unwrap();
        host.scratch(&target).unwrap();
        assert!(host.check_workspace_identity(&config).is_err());
    }

    #[test]
    fn project_trust_is_limited_to_the_assigned_checkout() {
        let (tmp, mut host, main, mut config) = fixture();
        let source = tmp.path().canonicalize().unwrap().join("source");
        fs::create_dir(&source).unwrap();
        for args in [
            &["init", "-b", "main"][..],
            &[
                "-c",
                "user.name=Test",
                "-c",
                "user.email=test@example.invalid",
                "commit",
                "--allow-empty",
                "-m",
                "base",
            ],
        ] {
            let git =
                std::process::Command::new(crate::projects::git_directory().unwrap().join("git"))
                    .env_clear()
                    .env("GIT_CONFIG_NOSYSTEM", "1")
                    .env("GIT_CONFIG_GLOBAL", "/dev/null")
                    .current_dir(&source)
                    .args(args)
                    .output()
                    .unwrap();
            assert!(git.status.success());
        }
        let mut state = host.store.state().clone();
        assert!(
            state
                .providers
                .get_mut("cursor")
                .unwrap()
                .set_plan(true)
                .is_ok()
        );
        let project = state.projects.add(&host.home, &source).unwrap();
        let item = BatchItem {
            id: "task".into(),
            name: "Project".into(),
            text: "Review".into(),
            role: "researcher".into(),
            provider: "cursor".into(),
            model: "model".into(),
            project_id: Some(project.id),
            hold_seconds: 0,
        };
        let target = state
            .batch(&host.home, &main, "batch", &[item])
            .unwrap()
            .remove(0);
        host.store.commit(state.clone()).unwrap();
        let id = &target.conversation_id;
        assert!(host.review_workspace("cursor", id).is_err());
        let checkout = state.projects.prepare(&target).unwrap().unwrap();
        host.store.commit(state).unwrap();
        let details = host.review_workspace("cursor", id).unwrap();
        assert_eq!(details["scratch"], false);
        assert_eq!(details["path"], json!(checkout.path));
        config.cwd = checkout.path.clone();
        host.apply_workspace_approval(&target, &mut config).unwrap();
        assert!(config.cursor_workspace_approval.is_none());
        config.full_access = true;
        config.cwd = source.clone();
        assert!(host.apply_workspace_approval(&target, &mut config).is_err());
        config.cwd = checkout.path.parent().unwrap().to_owned();
        assert!(host.apply_workspace_approval(&target, &mut config).is_err());
        config.cwd = checkout.path.clone();
        host.apply_workspace_approval(&target, &mut config).unwrap();
        assert!(config.cursor_workspace_approval.is_some());
        host.apply_workspace_approval(&target, &mut config).unwrap();
        assert!(config.cursor_workspace_approval.is_none());

        config.full_access = false;
        grant(&mut host, &target);
        config.cwd = source;
        assert!(host.apply_workspace_approval(&target, &mut config).is_err());
        config.cwd = checkout.path;
        host.apply_workspace_approval(&target, &mut config).unwrap();
        assert!(config.cursor_workspace_approval.is_some());
    }
}
