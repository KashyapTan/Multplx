//! Bounded background readers. Copy the exact requested settings roots at
//! dispatch, never a writer lease or the provider execution capability.
use super::*;

pub(super) struct Settings {
    home: PathBuf,
    projects: Vec<PathBuf>,
}

impl Settings {
    pub(super) fn capture(host: &Host) -> Self {
        let projects = host
            .store
            .state()
            .projects
            .list()
            .into_iter()
            .map(|p| PathBuf::from(p.path))
            .collect();
        Self {
            home: host.home.clone(),
            projects,
        }
    }

    pub(super) fn execute(
        &self,
        action: &SettingsAction,
        id: &str,
    ) -> Result<serde_json::Value, String> {
        use SettingsAction::*;
        match action {
            DetectProvider { provider } => Ok(serde_json::json!({
                "candidate": crate::providers::registry::detect(provider)
            })),
            InspectLegacy { .. }
            | LegacyStatus { .. }
            | ImportLegacy { .. }
            | RollbackLegacy { .. } => crate::migration::control(&self.home, action, id),
            _ => settings::execute(
                &self.home,
                &self.home.join("artifacts/providers"),
                &self.projects,
                action,
            ),
        }
    }
}

impl Host {
    pub(super) fn inspect(&mut self, req: &Request, target: &Target) -> Result<Reply, Fault> {
        if self.readers.len() >= 4 || self.readers.contains_key(&req.id) {
            return Err(Fault(
                "busy",
                "Another inspection is in progress. Try again shortly.".into(),
            ));
        }
        let read: Box<dyn FnOnce() -> Result<Reply, String> + Send> = match req.command.clone() {
            Command::Settings { action, .. }
                if target.conversation_id == MAIN && action.is_read() =>
            {
                let settings = Settings::capture(self);
                let id = req.id.clone();
                Box::new(move || {
                    let value = settings.execute(&action, &id)?;
                    Ok(Reply::Settings { id, value })
                })
            }
            Command::ReadWork { target } => {
                let projects = self.store.state().projects.clone();
                let id = req.id.clone();
                Box::new(move || {
                    let (text, truncated) = projects.read_work(&target)?;
                    Ok(Reply::Artifact {
                        id,
                        evidence_id: "work".into(),
                        text,
                        truncated,
                    })
                })
            }
            _ => return Err(Fault("unsupported", "Unsupported inspection.".into())),
        };
        let mcp = matches!(
            &req.command,
            Command::Settings {
                action: SettingsAction::Mcp,
                ..
            }
        );
        let tx = self.updates.clone();
        let id = req.id.clone();
        std::thread::Builder::new()
            .name("host-inspection".into())
            .spawn(move || {
                let _ = tx.send(Update::Inspection(id, mcp, read()));
            })
            .map_err(|_| Fault("busy", "Could not start inspection.".into()))?;
        self.readers.insert(req.id.clone(), target.clone());
        // The transport suppresses this internal marker and forwards the
        // actual result after it returns through the owner.
        Ok(Reply::Receipt {
            id: req.id.clone(),
            status: "pending".into(),
            cursor: self.store.cursor(),
            message: "Reading".into(),
            attachment_id: None,
        })
    }

    pub(super) fn finish_inspection(
        &mut self,
        id: String,
        mcp: bool,
        result: Result<Reply, String>,
    ) -> Result<(), Fault> {
        self.store.verify()?;
        let Some(target) = self.readers.remove(&id) else {
            return Ok(());
        };
        let mut reply = self
            .store
            .state()
            .check(&target)
            .and_then(|_| result.map_err(Fault::from))
            .unwrap_or_else(|Fault(code, message)| Reply::Error {
                id,
                code: code.into(),
                message,
                retryable: code == "stale_target",
            });
        if mcp && let Reply::Settings { value, .. } = &mut reply {
            settings::apply_mcp_status(value, &self.live_servers());
        }
        self.results.push(reply);
        Ok(())
    }
}

#[test]
fn detection_is_a_read_without_an_install_or_a_client_supplied_search_path() {
    let temp = tempfile::tempdir().unwrap();
    let settings = Settings {
        home: temp.path().join("absent"),
        projects: vec![],
    };
    for provider in ["codex", "claude", "cursor", "unknown"] {
        let action: SettingsAction = serde_json::from_value(serde_json::json!({
            "kind":"detect_provider","provider":provider
        }))
        .unwrap();
        assert!(action.is_read());
        assert_eq!(
            settings.execute(&action, "read").unwrap(),
            serde_json::json!({"candidate":null})
        );
    }
    assert!(
        serde_json::from_value::<SettingsAction>(serde_json::json!({
            "kind":"detect_provider","provider":"codex","path":"/tmp"
        }))
        .is_err()
    );
    assert!(!settings.home.exists());
}
