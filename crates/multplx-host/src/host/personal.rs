//! Main-window settings only. The read reply travels on the requesting pipe.
//! Store::accept records a request digest and generic receipt, never the text.
use super::*;
use crate::providers::personal::{Document, Issue, LIMIT};
use serde_json::json;

const CODEX: &str = "codex";
const BUSY: &str = "Wait for active Codex work to finish.";
fn unavailable() -> Fault {
    Fault(
        "unavailable",
        "Connect Codex before opening these personal instructions.".into(),
    )
}

fn fault(issue: Issue) -> Fault {
    match issue {
        Issue::Unsafe => Fault(
            "unsafe",
            "Check the instructions file and profile permissions. Overrides, links and incompatible profiles are unsupported.".into(),
        ),
        Issue::Conflict => Fault(
            "conflict",
            "The instructions or account changed. Reload before saving.".into(),
        ),
        Issue::Busy => Fault("busy", BUSY.into()),
        Issue::Unconfirmed => Fault(
            "unconfirmed",
            "The save could not be confirmed. Check the profile and reload before editing.".into(),
        ),
    }
}

impl Host {
    fn personal_document(&self, target: &Target, source: AuthSource) -> Result<Document, Fault> {
        self.store.verify()?;
        let state = self.store.state();
        let account = state.verified_account(CODEX);
        if self.diagnostics.contains_key(CODEX)
            || state.upgrades.blocked(CODEX).is_some()
            || (state.providers.contains_key(CODEX) && account.is_none())
            || account.is_some_and(|a| a.source() != source)
        {
            return Err(unavailable());
        }
        let mut t = target.clone();
        t.turn_id = None;
        // Reuse the scratch directory created at CLI sign-in. Never use a
        // workspace ancestor of a controlled profile as the provider cwd.
        let cwd = if source == AuthSource::Cli {
            self.home.join("artifacts/scratch")
        } else {
            self.home.clone()
        };
        let mut config = self
            .registry
            .prepare(&t, CODEX, "orchestrator", "", &cwd, None, false)
            .map_err(|_| unavailable())?;
        if account.is_some_and(|a| a.digest != config.sha256) {
            return Err(unavailable());
        }
        if source == AuthSource::Cli {
            let active = account
                .filter(|a| a.personal_instructions_approved)
                .ok_or_else(unavailable)?;
            let pin = active.cli_profile.as_deref().ok_or_else(unavailable)?;
            config.personal_instructions_approved = true;
            self.registry
                .use_cli_profile(&mut config, Some(pin))
                .map_err(|_| fault(Issue::Unsafe))?;
        }
        let path = config.codex_home.as_deref().unwrap_or(&config.home);
        let binding = json!([
            target.owner_id,
            source,
            config.sha256,
            account.map(|a| (
                &a.identity,
                &a.cli_profile,
                &a.connection_id,
                a.personal_instructions_approved
            ))
        ]);
        Document::read(path, binding.to_string().as_bytes()).map_err(fault)
    }

    pub(super) fn personal_read(
        &self,
        target: &Target,
        source: AuthSource,
        id: String,
    ) -> Result<Reply, Fault> {
        let doc = self.personal_document(target, source)?;
        let reason = if !doc.editable {
            Some("Personal instructions are read-only.")
        } else if self.require_idle(self.store.state(), CODEX, false).is_err() {
            Some(BUSY)
        } else {
            None
        };
        Ok(Reply::Settings {
            id,
            value: json!({
                "auth_source":source, "revision":doc.revision, "limit_bytes":LIMIT,
                "exists":doc.text().is_some(), "text":doc.text().unwrap_or(""),
                "editable":reason.is_none(), "reason":reason
            }),
        })
    }

    pub(super) fn personal_save(
        &self,
        state: &mut State,
        target: &Target,
        source: AuthSource,
        expected: &str,
        text: &str,
    ) -> Result<(), Fault> {
        self.require_idle(state, CODEX, false)
            .map_err(|_| fault(Issue::Busy))?;
        let doc = self.personal_document(target, source)?;
        if doc.revision != expected {
            return Err(fault(Issue::Conflict));
        }
        doc.save(text, || {
            self.personal_document(target, source)
                .is_ok_and(|now| now.revision == expected)
        })
        .map_err(fault)?;
        if let Some(account) = state.providers.get_mut(CODEX) {
            account.personal_instructions_approved = true;
        }
        Ok(())
    }
}
