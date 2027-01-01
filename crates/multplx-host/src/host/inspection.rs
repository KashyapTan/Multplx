//! Bounded background readers. Copy the exact requested settings roots at
//! dispatch, never a writer lease or the provider execution capability.
use super::*;

mod device;
#[cfg(test)]
mod library_tests;

pub(super) struct Settings {
    native: native::Inventory,
    usage: usage::History,
    device: Option<device::Device>,
    home: PathBuf,
    main: String,
    projects: Vec<multplx_domain::project_registry::ProjectBinding>,
}

impl Settings {
    pub(super) fn capture(host: &Host) -> Self {
        let projects = host.store.state().projects.bindings();
        Self {
            home: host.home.clone(),
            main: host.store.state().selected_session().to_owned(),
            native: native::Inventory::display(host),
            usage: Default::default(),
            device: None,
            projects,
        }
    }

    pub(super) fn inventory_binding(&self) -> String {
        crate::tools::digest(&(&self.projects, self.native.stamp()))
    }

    pub(super) fn for_read(host: &Host, action: &SettingsAction) -> Self {
        use SettingsAction::*;
        match action {
            NativeProgress {}
            | NativePage { .. }
            | LibraryList { .. }
            | LibraryScan { .. }
            | Mcp
            | McpRefresh {}
            | McpPage { .. } => Self::capture(host),
            _ => Self {
                home: host.home.clone(),
                main: host.store.state().selected_session().to_owned(),
                native: Default::default(),
                device: matches!(action, DeviceUsage { .. }).then(|| device::Device::capture(host)),
                usage: if matches!(
                    action,
                    DeviceUsage { .. }
                        | Usage {
                            cursor_csv: None,
                            ..
                        }
                ) {
                    host.store.state().usage_history.clone()
                } else {
                    Default::default()
                },
                projects: if matches!(action, DeviceUsage { .. }) {
                    Vec::new()
                } else {
                    host.store.state().projects.bindings()
                },
            },
        }
    }

    pub(super) fn execute(
        &self,
        action: &SettingsAction,
        id: &str,
    ) -> Result<serde_json::Value, String> {
        use SettingsAction::*;
        match action {
            NativeProgress {} => Ok(self.native.progress()),
            DeviceUsage { days } => self
                .device
                .as_ref()
                .ok_or("No device usage selection.")?
                .report(&self.home, *days, &self.usage),
            Usage {
                days,
                cursor_csv: None,
            } => {
                let mut report = settings::local_usage(&self.home, *days)?;
                self.usage.include_in(&mut report);
                settings::bounded(
                    serde_json::to_value(report)
                        .map_err(|_| "Could not prepare local activity.")?,
                )
            }
            Mcp | McpRefresh {} | McpPage { .. } => {
                if matches!(action, McpRefresh {}) {
                    self.native.invalidate_files();
                }
                let cursor = match action {
                    McpPage { cursor } => Some(cursor.as_str()),
                    _ => None,
                };
                let scopes = self
                    .projects
                    .iter()
                    .map(crate::library::Scope::registered)
                    .collect::<Vec<_>>();
                self.native.integrations(&self.home, &scopes, cursor)
            }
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
            ViewSkill {
                library: true,
                skill_id,
                revision: Some(revision),
                project_id,
            } => crate::library::view_skill(
                &self.home,
                &self.projects,
                project_id.as_deref(),
                skill_id,
                revision,
            ),
            LibraryPreviewLocal { .. }
            | LibraryAddLocal { .. }
            | LibraryReadLocal { .. }
            | LibraryPreviewEditLocal { .. }
            | LibraryEditLocal { .. } => crate::library::execute(&self.home, None, action),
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
                if matches!(action, LibraryScan { .. }) {
                    self.native.invalidate_files();
                }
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
            _ => settings::execute_for_session(
                &self.home,
                &self.home.join("artifacts/providers"),
                &self
                    .projects
                    .iter()
                    .filter(|p| {
                        !matches!(action, Skills | ViewSkill { .. }) || p.at_registered_location()
                    })
                    .map(|p| p.canonical_path.clone())
                    .collect::<Vec<_>>(),
                action,
                &self.main,
            ),
        }
    }
}

pub(super) fn background(command: &Command, main: bool) -> bool {
    use SettingsAction::*;
    match command {
        Command::PreparePromptSuggestion { .. }
        | Command::ReadPromptSuggestion { .. }
        | Command::ReadWork { .. }
        | Command::ReadChanges { .. }
        | Command::ReadChatImage { .. }
        | Command::ReadSentAttachment { .. } => true,
        Command::Settings { action, .. } if main && action.is_read() => !matches!(
            action,
            PersonalInstructions { .. }
                | Permissions
                | Concurrency
                | ReviewWorkspace { .. }
                | ProviderDiagnostics { .. }
        ),
        _ => false,
    }
}

// Separate small bounded pools prevent stalled processes or filesystem
// mounts from consuming every slot needed by other parts of the app.
// No waiting queue. A failed admission has no effect and can be retried.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum ReadClass {
    Local,
    Image,
    Git,
    Detect,
    Catalog,
    Mcp,
    Progress,
    History,
    Device,
    Suggestion,
    Access,
}

impl ReadClass {
    fn of(command: &Command) -> Self {
        use SettingsAction::*;
        match command {
            Command::ReadPromptSuggestion { .. } => Self::Suggestion,
            Command::ReadChanges { .. } => Self::Git,
            Command::ReadChatImage { .. } | Command::ReadSentAttachment { .. } => Self::Image,
            Command::Settings { action, .. } => match action {
                DetectProvider { .. } => Self::Detect,
                LibraryList { .. } | LibraryScan { .. } | NativePage { .. } => Self::Catalog,
                Mcp
                | McpRefresh {}
                | McpPage { .. }
                | ReadMcp { .. }
                | ReviewMcp { .. }
                | LibraryReadLocal { .. }
                | LibraryPreviewEditLocal { .. }
                | LibraryPreviewLocal { .. } => Self::Mcp,
                NativeProgress {} => Self::Progress,
                HistoryReview { .. }
                | HistoryList { .. }
                | HistoryRead { .. }
                | InspectLegacy { .. }
                | LegacyStatus { .. }
                | Usage { .. } => Self::History,
                DeviceUsage { .. } => Self::Device,
                LibraryEnvironment { .. } | LibraryAuth { .. } => Self::Access,
                _ => Self::Local,
            },
            _ => Self::Local,
        }
    }

    fn limit(self) -> usize {
        match self {
            Self::Local => 4,
            Self::Detect => 3, // one request per supported provider at startup
            Self::Progress | Self::Device => 1,
            _ => 2,
        }
    }

    fn budget(self) -> Option<Duration> {
        Some(Duration::from_secs(match self {
            Self::Catalog | Self::Mcp | Self::History => 85,
            Self::Detect => 110,
            Self::Suggestion => crate::providers::driver::CURSOR_BUDGET.as_secs() + 5,
            Self::Device => 20, // 8s + 4s scan budgets, plus validation and aggregation
            // These can change session state. The auth owner handles
            // cancellation and deadlines. Never suggest replay on expiry.
            Self::Access => return None,
            _ => 10,
        }))
    }

    fn timeout(self) -> &'static str {
        match self {
            Self::Catalog => {
                "Tool Library discovery timed out. Keep your selections and refresh the library."
            }
            Self::Mcp => "MCP discovery timed out. Check the integration and refresh its status.",
            Self::Detect => {
                "CLI detection timed out. Check access to the installation and try again."
            }
            Self::Device => "Device usage timed out. Refresh to try again.",
            Self::Progress => "The tool status check timed out. Refresh the Tool Library.",
            Self::Git => "Git inspection timed out. Check access to the project and try again.",
            _ => "Local inspection timed out. Check access to the requested files and try again.",
        }
    }
}

impl Host {
    pub(super) fn inspect(&mut self, req: &Request, target: &Target) -> Result<Reply, Fault> {
        // Session credentials are never staged, journaled, or replayed.
        // Forget immediately, including while all background readers are busy.
        if let Command::Settings { action, .. } = &req.command
            && target.is_main()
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
            && target.is_main()
        {
            return Ok(Reply::Settings {
                id: req.id.clone(),
                value: crate::library::auth::cancel(&self.home, id, revision, attempt)?,
            });
        }
        if let Command::PreparePromptSuggestion { target } = &req.command {
            self.prepare_cursor(target);
            return Ok(Reply::Settings {
                id: req.id.clone(),
                value: serde_json::json!({}),
            });
        }
        let class = self.admit_inspection(&req.id, &req.command)?;
        let read: Box<dyn FnOnce() -> Result<Reply, String> + Send> = match req.command.clone() {
            Command::Settings {
                action:
                    SettingsAction::LibraryEnvironment {
                        id,
                        revision,
                        values,
                    },
                ..
            } if target.is_main() => {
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
            Command::Settings { action, .. } if target.is_main() && action.is_read() => {
                let settings = Settings::for_read(self, &action);
                let id = req.id.clone();
                Box::new(move || {
                    let mut value = settings.execute(&action, &id)?;
                    if let Some(device) = settings.device {
                        value["device_usage_stamp"] = device.stamp.into();
                    }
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
                let main = target.is_main();
                Box::new(move || {
                    let changes =
                        projects.read_changes(&target, main, project_id, comparison, file)?;
                    Ok(Reply::Changes {
                        id,
                        changes: Box::new(changes),
                    })
                })
            }
            Command::ReadSentAttachment {
                target,
                message_id,
                attachment_id,
            } => {
                let file =
                    self.store
                        .state()
                        .sent_attachment(&target, &message_id, &attachment_id)?;
                let home = self.home.clone();
                let id = req.id.clone();
                Box::new(move || file.read(&home, id, message_id))
            }
            Command::ReadChatImage {
                target,
                image_id,
                offset,
            } => {
                let state = self.store.state();
                let image = state.image_for_app(&target, &image_id)?;
                let reader = state.images.reader(image, offset)?;
                let home = self.home.clone();
                let id = req.id.clone();
                Box::new(move || reader.read(&home, id))
            }
            Command::ReadPromptSuggestion { target, answer_id } => {
                let prediction = self.prepare_prediction(&target, &answer_id)?;
                let id = req.id.clone();
                Box::new(move || {
                    let (text, retryable) = prediction.map(|p| p.run()).unwrap_or_default();
                    Ok(Reply::Settings {
                        id,
                        value: serde_json::json!({"text":text,"retryable":retryable}),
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
                action: SettingsAction::Mcp
                    | SettingsAction::McpRefresh {}
                    | SettingsAction::McpPage { .. },
                ..
            }
        );
        self.launch_inspection(&req.id, target, class, mcp, read)
    }

    pub(super) fn admit_inspection(&self, id: &str, command: &Command) -> Result<ReadClass, Fault> {
        let class = ReadClass::of(command);
        let occupied = self
            .readers
            .keys()
            .filter(|id| {
                self.read_classes
                    .get(*id)
                    .is_none_or(|other| *other == class)
            })
            .count();
        if occupied >= class.limit() || self.readers.contains_key(id) {
            return Err(Fault(
                "busy",
                "Another inspection is in progress. Try again shortly.".into(),
            ));
        }
        Ok(class)
    }

    pub(super) fn launch_inspection(
        &mut self,
        id: &str,
        target: &Target,
        class: ReadClass,
        mcp: bool,
        read: impl FnOnce() -> Result<Reply, String> + Send + 'static,
    ) -> Result<Reply, Fault> {
        let tx = self.updates.clone();
        let reader = id.to_owned();
        std::thread::Builder::new()
            .name("host-inspection".into())
            .spawn(move || {
                let _ = tx.send(Update::Inspection(reader, mcp, read()));
            })
            .map_err(|_| Fault("busy", "Could not start inspection.".into()))?;
        self.read_classes.insert(id.to_owned(), class);
        if let Some(budget) = class.budget() {
            self.change_deadlines
                .insert(id.to_owned(), Some(Instant::now() + budget));
        }
        self.readers.insert(id.to_owned(), target.clone());
        // The transport suppresses this internal marker and forwards the
        // actual result after it returns through the owner.
        Ok(Reply::Receipt {
            id: id.to_owned(),
            status: "pending".into(),
            cursor: self.store.cursor(),
            message: "Reading".into(),
            attachment_id: None,
            submission_state: None,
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
    pub(super) fn expire_change_reads(&mut self, now: Instant) -> Result<(), Fault> {
        let mut expired = Vec::new();
        for (id, deadline) in &mut self.change_deadlines {
            if deadline.is_some_and(|end| end <= now) {
                *deadline = None;
                expired.push(id.clone());
            }
        }
        for id in expired {
            let class = self
                .read_classes
                .get(&id)
                .copied()
                .unwrap_or(ReadClass::Local);
            let message = class.timeout().to_owned();
            if let Some(read) = self.application_reads.remove(&id)
                && let Some(call) = read.call()
            {
                self.submit_read(
                    &self.readers[&id].clone(),
                    call,
                    Err(Fault("inspection_timeout", message)),
                )?;
                continue;
            }
            self.results.push(Reply::Error {
                id,
                code: "inspection_timeout".into(),
                message,
                retryable: true,
            });
        }
        Ok(())
    }

    pub(super) fn finish_inspection(
        &mut self,
        id: String,
        mcp: bool,
        result: Result<Reply, String>,
    ) -> Result<(), Fault> {
        self.store.verify()?;
        self.expire_change_reads(Instant::now())?;
        self.read_classes.remove(&id);
        let Some(target) = self.readers.remove(&id) else {
            return Ok(());
        };
        if self.change_deadlines.remove(&id) == Some(None) {
            // Exactly one terminal response per request. In particular do
            // not apply stale results after a newer refresh has completed.
            return Ok(());
        }
        let result = if let Some(read) = self.application_reads.remove(&id) {
            if let Some(call) = read.call() {
                if !self.active_read_target(&target) {
                    return Ok(());
                }
                let value = read.accept(self, &target, result);
                return self.submit_read(&target, call, value);
            }
            read.validate(self, &target).and(result)
        } else {
            result
        };
        let mut reply = self
            .store
            .state()
            .check(&target)
            .and_then(|_| {
                if !self
                    .store
                    .state()
                    .in_selected_session(&target.conversation_id)
                {
                    return Err(Fault(
                        "stale_target",
                        "The selected session changed.".into(),
                    ));
                }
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
                if let Reply::Settings { value, .. } = &mut reply
                    && let Some(stamp) = value
                        .as_object_mut()
                        .and_then(|v| v.remove("device_usage_stamp"))
                    && stamp != device::Device::stamp(self)
                {
                    return Err(Fault(
                        "stale_target",
                        "The connection changed. Refresh device usage.".into(),
                    ));
                }
                if let Reply::SentAttachment {
                    message_id,
                    attachment_id,
                    ..
                } = &reply
                {
                    self.store
                        .state()
                        .sent_attachment(&target, message_id, attachment_id)?;
                }
                if let Reply::ChatImage {
                    image_id, sha256, ..
                } = &reply
                    && self.store.state().image_for_app(&target, image_id)?.sha256 != *sha256
                {
                    return Err(Fault("stale_target", "The image changed.".into()));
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
        main: MAIN.into(),
        usage: Default::default(),
        device: None,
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
    host.expire_change_reads(start)
        .unwrap_or_else(|e| panic!("{}", e.1));
    host.expire_change_reads(start)
        .unwrap_or_else(|e| panic!("{}", e.1));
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
