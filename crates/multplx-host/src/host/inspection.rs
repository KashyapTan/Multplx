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
            DetectProvider { provider } => Ok(serde_json::json!(
                crate::providers::registry::detect(provider)
            )),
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
        let changes = matches!(req.command, Command::ReadChanges { .. });
        // A cold Models & accounts sheet asks about all three providers.
        // Keep Git changes capped at two and retain the four-reader total.
        let bounded = changes
            || matches!(
                req.command,
                Command::Settings {
                    action: SettingsAction::DetectProvider { .. },
                    ..
                }
            );
        let deadline = Instant::now() + Duration::from_secs(10);
        if self.readers.len() >= 4
            || self.readers.contains_key(&req.id)
            || (changes && self.change_deadlines.len() >= 2)
        {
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
            Command::ReadChanges {
                target,
                project_id,
                comparison,
                file,
            } => {
                self.check_project(&target, &project_id)?;
                let projects = self.store.state().projects.clone();
                let id = req.id.clone();
                let main = target.conversation_id == MAIN;
                Box::new(move || {
                    let changes =
                        projects.read_changes(&target, main, project_id, comparison, file)?;
                    Ok(Reply::Changes {
                        id,
                        changes: Box::new(changes),
                    })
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
        if bounded {
            self.change_deadlines.insert(req.id.clone(), Some(deadline));
        }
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

    fn check_project(&self, target: &Target, project_id: &str) -> Result<(), Fault> {
        if self
            .store
            .state()
            .chats
            .get(&target.conversation_id)
            .is_some_and(|chat| {
                !chat.agent.archived && chat.agent.project_id.as_deref() == Some(project_id)
            })
        {
            Ok(())
        } else {
            Err(Fault(
                "stale_target",
                "The selected project changed. Refresh to continue.".into(),
            ))
        }
    }

    // A slow mount or signature check can stall outside Git's process
    // deadline. Return one local failure before the app's pipe times out.
    pub(super) fn expire_change_reads(&mut self, now: Instant) {
        for (id, deadline) in &mut self.change_deadlines {
            if deadline.is_some_and(|end| end <= now) {
                *deadline = None;
                self.results.push(Reply::Error {
                    id: id.clone(),
                    code: "inspection_timeout".into(),
                    message: "Local inspection timed out. Check access to the requested files and try again.".into(),
                    retryable: true,
                });
            }
        }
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
        if self.change_deadlines.remove(&id) == Some(None) {
            // The app already received the failure. A second reply with the
            // same ID would disconnect every conversation on the pipe.
            return Ok(());
        }
        let mut reply = self
            .store
            .state()
            .check(&target)
            .and_then(|_| {
                let reply = result.map_err(Fault::from)?;
                if let Reply::Changes { changes, .. } = &reply {
                    self.check_project(&target, &changes.project_id)?;
                }
                Ok(reply)
            })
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

#[test]
fn widget_changes_timeout_retains_reader_and_discards_late_result() {
    let tmp = tempfile::tempdir().unwrap();
    let mut host = Host::open(&tmp.path().join("Workspace")).unwrap();
    let target = host.store.state().chats[MAIN].agent.target.clone();
    let start = Instant::now();
    host.readers.insert("git".into(), target.clone());
    host.readers.insert("settings".into(), target);
    host.change_deadlines.insert("git".into(), Some(start));
    host.expire_change_reads(start);
    host.expire_change_reads(start);
    assert_eq!(host.readers.len(), 2);
    assert!(matches!(&host.results[..], [Reply::Error { id, code, .. }]
        if id == "git" && code == "inspection_timeout"));
    host.finish_inspection("git".into(), false, Err("late".into()))
        .unwrap_or_else(|e| panic!("{}", e.1));
    assert_eq!(host.results.len(), 1);
    assert!(host.change_deadlines.is_empty());
    assert_eq!(host.readers.len(), 1);
    assert!(host.readers.contains_key("settings"));
}

#[test]
fn cold_start_and_refresh_accept_all_three_detections_before_any_reply() {
    let tmp = tempfile::tempdir().unwrap();
    let mut host = Host::open(&tmp.path().join("workspace")).unwrap();
    let target = host.store.state().chats[MAIN].agent.target.clone();
    for batch in ["cold", "refresh"] {
        for name in ["codex", "claude", "cursor"] {
            let request = Request {
                v: VERSION,
                id: format!("{batch}-{name}"),
                command: Command::Settings {
                    target: target.clone(),
                    action: SettingsAction::DetectProvider {
                        provider: name.into(),
                    },
                },
            };
            assert!(
                matches!(host.inspect(&request,&target),Ok(Reply::Receipt {status,..}) if status=="pending")
            );
        }
        assert_eq!(host.readers.len(), 3);
        for _ in 0..3 {
            let Update::Inspection(id, mcp, reply) =
                host.inbox.recv_timeout(Duration::from_secs(5)).unwrap()
            else {
                panic!()
            };
            assert!(matches!(&reply,Ok(Reply::Settings {id:actual,..}) if *actual==id));
            assert!(host.finish_inspection(id, mcp, reply).is_ok());
        }
        assert!(host.readers.is_empty() && host.change_deadlines.is_empty());
    }
    assert_eq!(host.results.len(), 6);
}
