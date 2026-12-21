//! Bounded background readers. Copy the exact requested settings roots at
//! dispatch, never a writer lease or the provider execution capability.
use super::*;

#[cfg(test)]
mod library_tests;

pub(super) struct Settings {
    native: native::Inventory,
    home: PathBuf,
    projects: Vec<multplx_domain::project_registry::ProjectBinding>,
}

impl Settings {
    pub(super) fn capture(host: &Host) -> Self {
        let projects = host.store.state().projects.bindings();
        Self {
            home: host.home.clone(),
            native: native::Inventory::capture(host.store.state()),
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
            LibraryAuth { id, revision, step } => {
                if !matches!(
                    step,
                    ServiceSignIn::Disconnect | ServiceSignIn::Cancel { .. }
                ) {
                    crate::library::auth_scope(&self.home, id, &self.projects)?;
                }
                crate::library::auth::request(&self.home, id, revision, step)
            }
            LibraryPreviewLocal { .. } | LibraryAddLocal { .. } => {
                crate::library::execute(&self.home, None, action)
            }
            NativePage { project_id, .. }
            | LibraryList { project_id }
            | LibraryScan { project_id }
            | LibraryApply { project_id, .. }
            | LibraryRemove { project_id, .. } => {
                let project = project_id
                    .as_ref()
                    .map(|id| {
                        self.projects
                            .iter()
                            .find(|p| p.checkout_id == *id)
                            .map(crate::library::Scope::registered)
                            .ok_or("Select a registered project.")
                    })
                    .transpose()?;
                if let NativePage { cursor, .. } = action {
                    return self.native.append(
                        serde_json::json!({"items":[],"warnings":[]}),
                        project_id.as_deref(),
                        Some(cursor),
                    );
                }
                let local = crate::library::execute(&self.home, project, action);
                if !action.is_read() {
                    return local;
                }
                let value = match local {
                    Ok(view) => view,
                    Err(_) if self.native.has_items() => serde_json::json!({
                        "items":[],
                        "warnings":["The file library is unavailable. Check workspace access and refresh. Only provider items are shown."]
                    }),
                    Err(error) => return Err(error),
                };
                self.native.append(value, project_id.as_deref(), None)
            }
            _ => settings::execute(
                &self.home,
                &self.home.join("artifacts/providers"),
                &self
                    .projects
                    .iter()
                    .map(|p| p.canonical_path.clone())
                    .collect::<Vec<_>>(),
                action,
            ),
        }
    }
}

impl Host {
    pub(super) fn inspect(&mut self, req: &Request, target: &Target) -> Result<Reply, Fault> {
        // Session credentials are never staged, journaled, or replayed.
        // Forget immediately, including while all background readers are busy.
        if let Command::Settings { action, .. } = &req.command
            && target.conversation_id == MAIN
            && let SettingsAction::LibraryForgetEnvironment { id, revision } = action
        {
            crate::library::secrets::revoke(&self.home, id, revision);
            self.interrupt_library_io(action);
            return Ok(Reply::Settings {
                id: req.id.clone(),
                value: serde_json::json!({"supplied":false}),
            });
        }
        if let Command::Settings {
            action:
                SettingsAction::LibraryAuth {
                    id,
                    revision,
                    step: ServiceSignIn::Cancel { attempt },
                },
            ..
        } = &req.command
            && target.conversation_id == MAIN
        {
            return Ok(Reply::Settings {
                id: req.id.clone(),
                value: crate::library::auth::cancel(&self.home, id, revision, attempt)?,
            });
        }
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
            Command::Settings {
                action:
                    SettingsAction::LibraryEnvironment {
                        id,
                        revision,
                        values,
                    },
                ..
            } if target.conversation_id == MAIN => {
                let check = crate::library::secrets::prepare(
                    &self.home,
                    id,
                    revision,
                    values,
                    self.store.state().projects.bindings(),
                )?;
                let id = req.id.clone();
                Box::new(move || {
                    check()?;
                    Ok(Reply::Settings {
                        id,
                        value: serde_json::json!({"supplied":true}),
                    })
                })
            }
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
                let mut reply = result.map_err(Fault::from)?;
                if let Reply::Settings { value, .. } = &mut reply
                    && let Some(stamp) =
                        value.as_object_mut().and_then(|v| v.remove("native_stamp"))
                    && stamp != native::Inventory::capture(self.store.state()).stamp()
                {
                    return Err(Fault(
                        "stale_target",
                        "Tool availability changed. Refresh the library.".into(),
                    ));
                }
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
        native: Default::default(),
    };
    for provider in ["codex", "claude", "cursor", "unknown"] {
        let action: SettingsAction = serde_json::from_value(serde_json::json!({
            "kind":"detect_provider","provider":provider
        }))
        .unwrap();
        assert!(action.is_read());
        assert_eq!(
            settings.execute(&action, "read").unwrap(),
            serde_json::json!({"candidate":null,"homebrew":false})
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

#[test]
fn credential_requests_avoid_journal() {
    use serde_json::json;
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path().canonicalize().unwrap().join("workspace");
    let mut host = Host::open(&home).unwrap();
    let target = host.store.state().chats[MAIN].agent.target.clone();
    crate::store::private_directory(&home.join("artifacts")).unwrap();
    let user = home.join("artifacts/test-user/.codex");
    std::fs::create_dir_all(&user).unwrap();
    std::fs::write(
        user.join("config.toml"),
        "[mcp_servers.docs]\nurl='https://example.org/mcp'\nbearer_token_env_var='SERVICE_TOKEN'\n",
    )
    .unwrap();
    let run =
        |v| crate::library::execute(&home, None, &serde_json::from_value(v).unwrap()).unwrap();
    let scan = || run(json!({"kind":"library_scan"}))["items"][0].clone();
    let row = scan();
    run(
        json!({"kind":"library_apply","choices":[{"id":row["id"],"revision":row["revision"],
        "providers":["codex"],"roles":["researcher"],"enabled":true,"approve_environment":true}]}),
    );
    let item = scan();
    let cursor = host.store.cursor();
    let secret = "synthetic-credential-only";
    let request = |id: &str, action| {
        Request::decode(
            &serde_json::to_vec(&json!({
                "v":VERSION,"op":"settings","target":target,"id":id,"action":action
            }))
            .unwrap(),
        )
        .unwrap()
    };
    let submit = request(
        "entry",
        json!({"kind":"library_environment","id":item["id"],
        "revision":item["revision"],"values":{"SERVICE_TOKEN":secret}}),
    );
    assert!(!format!("{submit:?}").contains(secret));
    assert!(serde_json::to_vec(&submit).is_err());
    assert!(matches!(
        host.handle(&submit),
        Err(Fault("hello_required", _))
    ));
    host.connected = true;
    assert!(matches!(host.handle(&submit), Ok(Reply::Receipt {status,..}) if status=="pending"));
    let Update::Inspection(id, mcp, reply) =
        host.inbox.recv_timeout(Duration::from_secs(5)).unwrap()
    else {
        panic!()
    };
    assert!(matches!(&reply, Ok(Reply::Settings {value,..}) if value == &json!({"supplied":true})));
    assert!(host.finish_inspection(id, mcp, reply).is_ok());
    assert!(scan()["authentication"].is_null());
    // An already supplied session cannot be silently replaced or replayed.
    assert!(host.handle(&submit).is_err());
    assert!(host.readers.is_empty());
    let forget = request(
        "forget",
        json!({"kind":"library_forget_environment","id":item["id"],
        "revision":item["revision"]}),
    );
    assert!(
        matches!(host.handle(&forget), Ok(Reply::Settings {value,..}) if value == json!({"supplied":false}))
    );
    assert!(scan()["authentication"].is_string());
    assert_eq!(host.store.cursor(), cursor);
    assert!(host.store.lookup("app:entry", &submit).unwrap().is_none());
    assert!(host.store.lookup("app:forget", &forget).unwrap().is_none());
}
