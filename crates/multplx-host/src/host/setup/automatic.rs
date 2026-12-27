//! One serial, receipted step per snapshot. Never choose a first installation,
//! switch accounts, authorize a hook, start a login or resume the user's queue.
use super::*;

impl State {
    pub(in crate::host) fn sync_account(&self, provider: &str) -> Option<&Account> {
        self.providers.get(provider).filter(|a| {
            !a.verification_required
                && a.matches_source(provider)
                && a.source() == AuthSource::Cli
                && a.plan_allowed(provider)
                && !a.digest.is_empty()
        })
    }
}

impl Host {
    pub(super) fn project_update(&self, info: &mut ProviderInfo) {
        let state = self.store.state();
        let id = &info.id;
        if self.quitting || state.setup_pending(id, false) || !state.pending_quits.is_empty() {
            return;
        }
        info.automatic_update = state
            .sync_account(id)
            .and_then(|a| {
                state.upgrades.automatic_step(
                    id,
                    &a.digest,
                    a.catalog_refresh_required,
                    info.state == "installed",
                )
            })
            .filter(|step| id != "cursor" || *step != "adopt" || !self.registry.cursor_paused())
            .map(str::to_owned);
        if info.automatic_update.is_none()
            && info.state == "installed"
            && state.upgrades.blocked(id).is_none()
            && !self.runs.values().any(|r| &r.provider == id)
        {
            info.provider_update = self.registry.cached_update_offer(id);
        }
    }

    pub(in crate::host) fn automatic_command(
        &self,
        req: &Request,
    ) -> Result<Option<Box<Request>>, Fault> {
        let Command::SyncProvider {
            target,
            provider,
            account,
        } = &req.command
        else {
            return Ok(None);
        };
        let state = self.store.state();
        let stale = || {
            Fault(
                "stale_target",
                "Check the selected CLI and account again.".into(),
            )
        };
        if !target.is_main() {
            return Err(stale());
        }
        let saved = state
            .sync_account(provider)
            .filter(|a| &a.identity == account)
            .ok_or_else(stale)?;
        if self.quitting
            || !state.pending_quits.is_empty()
            || self.require_idle(state, provider, false).is_err()
            || state.require_update_idle(provider).is_err()
            || state.upgrades.recovery.is_some()
        {
            return Err(Fault(
                "busy",
                "Wait for provider work to settle before checking the CLI.".into(),
            ));
        }
        let installation = self.registry.installation(provider);
        let step = state.upgrades.automatic_step(
            provider,
            &saved.digest,
            saved.catalog_refresh_required,
            installation.is_some(),
        );
        let command = match step {
            Some("adopt") => return Ok(None),
            Some("recover") => {
                let (_, Some(expected)) = state
                    .upgrades
                    .installation_hold(provider)
                    .ok_or_else(stale)?
                else {
                    return Err(stale());
                };
                Command::Update {
                    target: target.clone(),
                    action: UpdateAction::Recover {
                        component: provider.clone(),
                        expected,
                        approve_codex_hooks: false,
                    },
                }
            }
            Some("verify") => Command::VerifyAccount {
                target: target.clone(),
                provider: provider.clone(),
                account: account.clone(),
            },
            _ => return Err(stale()),
        };
        Ok(Some(Box::new(Request {
            id: req.id.clone(),
            v: req.v,
            command,
        })))
    }

    pub(super) fn follow_installation(&mut self, provider: &str, id: String) -> Result<(), Fault> {
        let previous = self
            .store
            .state()
            .upgrades
            .prior_installation(provider)
            .ok_or_else(|| Fault("stale_target", "Check the original CLI.".into()))?
            .clone();
        let registry = self.registry.clone();
        let provider = provider.to_owned();
        let tx = self.updates.clone();
        thread::spawn(move || {
            let started = Instant::now();
            let result = registry.follow_installation(&provider, &previous);
            let failure = result.as_ref().err().map(|error| {
                diagnostics::Failure::installation(error).measured("package", started)
            });
            let _ = tx.send(Update::Setup(Finished {
                archive_offline: provider == "cursor"
                    && result == Err(crate::providers::Error::Outage),
                id,
                failure,
                result: result.map_err(|e| adoption_error(&provider, None, e)),
            }));
        });
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn automatic_offline_is_scoped_to_a_completed_cursor_comparison() {
        let tmp = tempfile::tempdir().unwrap();
        let workspace = tmp.path().join("Workspace");
        let mut host = Host::open(&workspace).unwrap();
        let mut state = host.store.state().clone();
        let target = state.chats[MAIN].agent.target.clone();
        let req = Request {
            v: VERSION,
            id: "probe".into(),
            command: Command::SyncProvider {
                target: target.clone(),
                provider: "cursor".into(),
                account: "cli:saved".into(),
            },
        };
        let prior = || Receipt {
            cursor: 1,
            status: "saved".into(),
            message: "saved".into(),
        };
        state.operations.insert(
            req.id.clone(),
            Operation {
                provider: "cursor".into(),
                ..Default::default()
            },
        );
        host.store.commit(state).unwrap();
        host.setup_done(Finished {
            id: req.id.clone(),
            result: Err("unavailable".into()),
            archive_offline: true,
            failure: None,
        })
        .map_err(|e| e.1)
        .unwrap();
        assert_eq!(
            host.recover_receipt(&req, prior()).unwrap_err().0,
            "verification_offline"
        );
        let mut manual = req.clone();
        manual.command = Command::UpdateProviderCli {
            target,
            provider: "cursor".into(),
            expected: "b".repeat(64),
        };
        assert_eq!(
            host.recover_receipt(&manual, prior()).unwrap_err().0,
            "invalid_state"
        );
        let mut state = host.store.state().clone();
        state.operations.get_mut(&req.id).unwrap().completed = false;
        host.store.commit(state).unwrap();
        assert_eq!(
            host.recover_receipt(&req, prior()).unwrap_err().0,
            "invalid_state"
        );
        drop(host);
        let restored = Host::open(&workspace).unwrap();
        assert_eq!(
            restored.recover_receipt(&req, prior()).unwrap_err().0,
            "invalid_state"
        );
    }

    #[test]
    fn automatic_linked_successor_after_rotation_preserves_the_connection_and_claims_once() {
        let tmp = tempfile::tempdir().unwrap();
        let prefix = tmp.path().canonicalize().unwrap();
        let workspace = prefix.join("Workspace");
        let rotate = Host::open(&workspace)
            .unwrap()
            .registry
            .linked_fixture(&prefix);
        let mut host = Host::open(&workspace).unwrap();
        host.handle(&Request {
            v: VERSION,
            id: "hello".into(),
            command: Command::Hello,
        })
        .map_err(|e| e.1)
        .unwrap();
        let mut state = host.store.state().clone();
        let account = Account {
            identity: "cli:bound-user".into(),
            digest: host.registry.digest("codex").unwrap(),
            cli_profile: Some("original-profile".into()),
            models: vec!["current".into()],
            model_labels_checked: true,
            ..Default::default()
        };
        let saved = serde_json::to_value(&account).unwrap();
        let mut request = Request {
            v: VERSION,
            id: "sync".into(),
            command: Command::SyncProvider {
                target: state.chats[MAIN].agent.target.clone(),
                provider: "codex".into(),
                account: account.identity.clone(),
            },
        };
        state.providers.insert("codex".into(), account);
        host.store.commit(state).unwrap();
        let info = |host: &Host| {
            host.provider_info()
                .into_iter()
                .find(|p| p.id == "codex")
                .unwrap()
        };
        let original = info(&host);
        assert_eq!(original.version.as_deref(), Some("0.174.0"));
        assert!(original.automatic_update.is_none());
        rotate();
        assert_eq!(info(&host).automatic_update.as_deref(), Some("adopt"));
        let mut wrong = request.clone();
        if let Command::SyncProvider { account, .. } = &mut wrong.command {
            *account = "cli:different-user".into();
        }
        assert_eq!(host.handle(&wrong).unwrap_err().0, "stale_target");
        let mut busy = host.store.state().clone();
        busy.operations
            .insert("still-checking".into(), Operation::default());
        host.store.commit(busy).unwrap();
        assert_eq!(host.handle(&request).unwrap_err().0, "busy");
        let mut idle = host.store.state().clone();
        idle.operations.remove("still-checking");
        host.store.commit(idle).unwrap();
        assert!(
            matches!(host.handle(&request), Ok(Reply::Receipt {status,..}) if status == "pending")
        );
        let Update::Setup(done) = host.inbox.recv_timeout(Duration::from_secs(5)).unwrap() else {
            panic!()
        };
        assert!(done.result.is_ok(), "{:?}", done.result);
        host.setup_done(done).map_err(|e| e.1).unwrap();
        let updated = info(&host);
        assert_eq!(updated.version.as_deref(), Some("0.180.0"));
        assert_eq!(updated.automatic_update.as_deref(), Some("verify"));
        assert!(updated.models.is_empty());
        assert!(updated.execution_blocked);
        assert_eq!(
            serde_json::to_value(&host.store.state().providers["codex"]).unwrap(),
            saved
        );
        assert!(
            matches!(host.handle(&request), Ok(Reply::Receipt {status,..}) if status == "saved")
        );
        assert!(host.inbox.try_recv().is_err());
        drop(host);
        let reopened = Host::open(&workspace).unwrap();
        assert_eq!(info(&reopened).automatic_update.as_deref(), Some("verify"));
        request.id = "verify".into();
        if let Command::SyncProvider { target, .. } = &mut request.command {
            *target = reopened.store.state().chats[MAIN].agent.target.clone();
        }
        assert!(
            matches!(reopened.automatic_command(&request).map_err(|e|e.1).unwrap().unwrap().command, Command::VerifyAccount {account, ..} if account == "cli:bound-user")
        );
        assert!(reopened.runs.is_empty());
    }
}
