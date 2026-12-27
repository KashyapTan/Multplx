//! Run the reviewed updater under the same durable exclusion as CLI selection.
//! Completion leaves registration and every account binding untouched. Changed
//! installations go through normal rediscovery and session verification.
use super::*;
use crate::providers::Error;

impl Host {
    pub(super) fn stage_cli_update(
        &self,
        state: &State,
        provider: &str,
        expected: &str,
    ) -> Result<(), Fault> {
        state.require_update_idle(provider)?;
        self.require_idle(state, provider, false)?;
        if state.session_needs_original_login(provider) {
            return Err(Fault("blocked", RESTORE_SESSION.into()));
        }
        if let Some(reason) = state.upgrades.blocked(provider) {
            return Err(Fault("blocked", reason));
        }
        state.upgrades.can_adopt(provider, &state.inventory())?;
        self.can_upgrade(state, provider)?;
        let offer = self.registry.update_offer(provider).ok_or_else(|| {
            Fault(
                "unsupported",
                "Use the original installer to update this CLI.".into(),
            )
        })?;
        if offer.expected != expected {
            return Err(Fault(
                "stale_target",
                "The installation changed. Review the CLI again.".into(),
            ));
        }
        Ok(())
    }

    pub(super) fn begin_cli_update(&self, id: String, provider: String, expected: String) {
        let registry = self.registry.clone();
        let tx = self.updates.clone();
        thread::spawn(move || {
            let started = Instant::now();
            let outcome = registry.update_cli(&provider, &expected);
            let failure = outcome
                .as_ref()
                .err()
                .map(|e| diagnostics::Failure::installation(e).measured("package", started));
            let result = outcome.map_err(|error| {
                match error {
                    Error::Stale | Error::Unsupported => "The CLI or its installer changed. Check the installation again.",
                    Error::Busy => "Another provider installation is in progress. Wait for it to finish.",
                    Error::Uncertain => "The update could not be confirmed. Check the installation before trying again.",
                    _ => "The CLI updater failed. Check the installation with its original installer.",
                }.into()
            });
            let _ = tx.send(Update::Setup(Finished {
                archive_offline: false,
                id,
                result,
                failure,
            }));
        });
    }
}

#[test]
fn neither_busy_nor_unverified_providers_can_start_an_update() {
    let tmp = tempfile::tempdir().unwrap();
    let host = Host::open(&tmp.path().join("workspace")).unwrap();
    let mut state = host.store.state().clone();
    let expected = "a".repeat(64);
    for provider in ["claude", "cursor", "codex"] {
        assert!(host.registry.update_offer(provider).is_none());
        assert!(host.stage_cli_update(&state, provider, &expected).is_err());
        state.operations.insert(
            "other".into(),
            Operation {
                provider: provider.into(),
                ..Default::default()
            },
        );
        assert!(host.stage_cli_update(&state, provider, &expected).is_err());
        assert_eq!(state.operations.len(), 1);
        state.operations.clear();
    }
}
