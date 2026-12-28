//! Device activity is distinct from verified account usage. The app supplies
//! only a time range. Selection, scope and directory identities are host-owned.
use super::*;
use crate::{providers::registry::HistoryProfile, store::private_directory_handle};
use std::{collections::BTreeSet, os::unix::fs::MetadataExt};

const LOGS: [&str; 2] = ["codex", "claude"];
type Root = (PathBuf, u64, u64);

pub(super) struct Device {
    profiles: BTreeMap<&'static str, HistoryProfile>,
    threads: Arc<BTreeSet<String>>,
    pub(super) stamp: String,
}

impl Device {
    fn connected<'a>(host: &'a Host, id: &str) -> Option<&'a setup::Account> {
        if host.signed_out.contains(id) {
            return None;
        }
        host.store
            .state()
            .verified_account(id)
            .filter(|a| a.cli_profile.is_some())
    }

    pub(super) fn stamp(host: &Host) -> String {
        Self::stamp_for(host, &host.store.state().usage_threads())
    }

    fn stamp_for(host: &Host, threads: &BTreeSet<String>) -> String {
        // A new provider thread can appear on disk during a read. Never
        // publish it as independent CLI usage if membership changed.
        // Ordinary usage deltas do not invalidate a scan.
        let accounts = LOGS.map(|id| {
            Self::connected(host, id)
                .map(|a| (&a.digest, &a.cli_profile, &a.identity, &a.connection_id))
        });
        crate::tools::digest(&(accounts, threads))
    }

    pub(super) fn capture(host: &Host) -> Self {
        let profiles = LOGS
            .into_iter()
            .filter_map(|id| {
                let account = Self::connected(host, id)?;
                Some((
                    id,
                    host.registry.history_profile(
                        id,
                        &account.digest,
                        account.cli_profile.as_deref()?,
                    ),
                ))
            })
            .collect();
        let threads = host.store.state().usage_threads();
        Self {
            profiles,
            stamp: Self::stamp_for(host, &threads),
            threads: Arc::new(threads),
        }
    }

    pub(super) fn report(
        &self,
        home: &Path,
        days: u16,
        usage: &usage::History,
    ) -> Result<serde_json::Value, String> {
        if !(1..=30).contains(&days) {
            return Err("Invalid usage interval.".into());
        }
        let resolved: BTreeMap<_, _> = self
            .profiles
            .iter()
            .map(|(&id, profile)| (id, profile.resolve()))
            .collect();
        let threads = self.threads.clone();
        let mut report = multplx_core::usage::device_report_with_receipts(
            days,
            time::OffsetDateTime::now_utc(),
            |id| roots(home, id, resolved.get(id)),
            move |provider, session| {
                threads.contains(&crate::coordinator::key("thread", &[provider, session]))
            },
            usage.receipt_lookup(),
        );
        for (id, profile) in &self.profiles {
            if resolved[id] != profile.resolve() {
                return Err("The selected profile changed. Refresh device usage.".into());
            }
        }
        usage.include_in(&mut report);
        settings::bounded(
            serde_json::to_value(report).map_err(|_| "Could not prepare device usage.")?,
        )
    }
}

fn roots(home: &Path, id: &str, connected: Option<&Option<Root>>) -> (Vec<Root>, bool) {
    // Cursor's CSV is a separate explicit import, even in a private profile.
    if !LOGS.contains(&id) {
        return (vec![], false);
    }
    let mut roots = Vec::new();
    let mut partial = false;
    match connected {
        Some(Some(root)) => roots.push(root.clone()),
        Some(None) => partial = true,
        None => {}
    }
    let private = home.join("artifacts/providers").join(id).join("profile");
    match private_directory_handle(&private, false) {
        Ok(dir) => match dir.metadata() {
            Ok(meta) => roots.push((private, meta.dev(), meta.ino())),
            Err(_) => partial = true,
        },
        Err(StoreError::Io(e)) if e.kind() == std::io::ErrorKind::NotFound => {}
        Err(_) => partial = true,
    }
    (roots, partial)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use std::fs;

    fn fixture() -> (tempfile::TempDir, Host, Target) {
        let temp = tempfile::tempdir().unwrap();
        let host = Host::open(&temp.path().join("Workspace")).unwrap();
        let target = host.store.state().chats[MAIN].agent.target.clone();
        (temp, host, target)
    }

    fn request(target: &Target) -> Request {
        Request {
            v: VERSION,
            id: "device".into(),
            command: Command::Settings {
                target: target.clone(),
                action: SettingsAction::DeviceUsage { days: 30 },
            },
        }
    }

    fn finish(host: &mut Host) {
        let Update::Inspection(id, mcp, reply) =
            host.inbox.recv_timeout(Duration::from_secs(5)).unwrap()
        else {
            panic!()
        };
        assert!(host.finish_inspection(id, mcp, reply).is_ok());
    }

    #[test]
    fn device_history_background_read_excludes_unselected_profiles_and_private_fields() {
        use time::{OffsetDateTime, format_description::well_known::Rfc3339};
        let (_temp, mut host, target) = fixture();
        let at = OffsetDateTime::now_utc().format(&Rfc3339).unwrap();
        let base = host.home.join("artifacts/providers/codex");
        for (folder, input) in [("profile", 100), ("cli-profile", 200)] {
            let logs = base.join(folder).join("sessions");
            crate::store::private_directory(&logs).unwrap();
            let sample = json!({"timestamp":at, "type":"event_msg","payload":{
                "type":"token_count","info":{"last_token_usage":{"input_tokens":input,"output_tokens":11}},
                "rate_limits":{"plan_type":"plus","primary":{"window_minutes":300,"used_percent":30}}
            }});
            fs::write(logs.join("hidden-name.jsonl"), format!("{}\n{}\n", json!({
                "type":"session_meta","payload":{"id":format!("hidden-id-{folder}"),"instructions":"hidden-text"}
            }), sample)).unwrap();
        }
        let req = request(&target);
        assert!(background(&req.command, true));
        assert!(matches!(
            host.inspect(&req, &target),
            Ok(Reply::Receipt { .. })
        ));
        assert!(matches!(
            host.admit_inspection("second", &req.command),
            Err(Fault("busy", _))
        ));
        assert!(
            host.admit_inspection(
                "other",
                &Command::Settings {
                    target: target.clone(),
                    action: SettingsAction::Usage {
                        days: 30,
                        cursor_csv: None
                    }
                }
            )
            .is_ok()
        );
        finish(&mut host);
        let [Reply::Settings { value, .. }] = &host.results[..] else {
            panic!()
        };
        let codex = &value["providers"][0];
        assert_eq!(codex["daily"][0]["total_tokens"], 111);
        assert_eq!(codex["limits"], json!([]));
        assert!(codex["plan"].is_null());
        let wire = value.to_string();
        for forbidden in ["device_usage_stamp", "hidden-", host.home.to_str().unwrap()] {
            assert!(!wire.contains(forbidden));
        }
        assert!(host.admit_inspection("second", &req.command).is_ok());
    }

    #[test]
    fn device_history_stalled_read_does_not_delay_prompts_or_publish_after_timeout() {
        let (_temp, mut host, target) = fixture();
        host.connected = true;
        let request = request(&target);
        let class = ReadClass::of(&request.command);
        assert!(matches!(class, ReadClass::Device));
        // A blocked filesystem read must never hold the writer. Explicitly
        // release the reader only after the prompt has entered the queue.
        let (release, gate) = mpsc::channel();
        assert!(
            host.launch_inspection(&request.id, &target, class, false, move || {
                gate.recv_timeout(Duration::from_secs(5)).unwrap();
                Ok(Reply::Settings {
                    id: "device".into(),
                    value: json!({"late":true}),
                })
            })
            .is_ok()
        );
        let send = Request {
            v: VERSION,
            id: "prompt".into(),
            command: Command::Send {
                chat_reference_ids: vec![],
                target,
                text: "synthetic prompt".into(),
                attachments: vec![],
                mode: BusyMode::Queue,
            },
        };
        assert!(matches!(host.handle(&send), Ok(Reply::Receipt { .. })));
        assert_eq!(host.store.state().chats[MAIN].queue.items().len(), 1);
        let deadline = host.change_deadlines["device"].unwrap();
        assert!(host.expire_change_reads(deadline).is_ok());
        assert!(matches!(
            host.admit_inspection("other", &request.command),
            Err(Fault("busy", _))
        ));
        release.send(()).unwrap();
        finish(&mut host);
        assert!(
            matches!(&host.results[..], [Reply::Error {code,retryable:true,..}] if code=="inspection_timeout")
        );
        assert!(host.admit_inspection("other", &request.command).is_ok());
    }

    #[test]
    fn device_history_rechecks_thread_membership_but_not_ordinary_usage_deltas() {
        let (_temp, mut host, _) = fixture();
        let initial = Device::capture(&host);
        let mut state = host.store.state().clone();
        state.usage_revision = Some(5);
        host.store.commit(state).unwrap();
        assert_eq!(Device::stamp(&host), initial.stamp);
        let mut state = host.store.state().clone();
        let target = &mut state.chats.get_mut(MAIN).unwrap().agent.target;
        target.session_id = Some("new-thread".into());
        state.tree.update_target(target).unwrap();
        host.store.commit(state).unwrap();
        assert_ne!(Device::stamp(&host), initial.stamp);
    }

    #[test]
    fn device_history_rechecks_selection_before_publishing_a_background_result() {
        let (_temp, mut host, target) = fixture();
        let mut state = host.store.state().clone();
        let account = state.providers.entry("codex".into()).or_default();
        account.identity = "cli:fixture-account".into();
        account.digest = "a".repeat(64);
        account.cli_profile = Some("b".repeat(64));
        host.store.commit(state).unwrap();
        let device = Device::capture(&host);
        assert_eq!(device.profiles.len(), 1);
        let report = device
            .report(&host.home, 30, &usage::History::default())
            .unwrap();
        assert_eq!(report["providers"][0]["read_incomplete"], true);
        let req = request(&target);
        assert!(matches!(
            host.inspect(&req, &target),
            Ok(Reply::Receipt { .. })
        ));
        host.signed_out.insert("codex".into());
        assert!(Device::capture(&host).profiles.is_empty());
        finish(&mut host);
        assert!(
            matches!(&host.results[..], [Reply::Error { code, retryable:true, .. }] if code=="stale_target")
        );
        host.signed_out.clear();
        let mut state = host.store.state().clone();
        state
            .providers
            .get_mut("codex")
            .unwrap()
            .verification_required = true;
        host.store.commit(state).unwrap();
        assert!(Device::capture(&host).profiles.is_empty());
    }

    #[test]
    fn device_history_rejects_unsupported_roots_and_partial_private_links() {
        let (temp, host, _) = fixture();
        let base = host.home.join("artifacts/providers/claude");
        crate::store::private_directory(&base).unwrap();
        std::os::unix::fs::symlink(temp.path(), base.join("profile")).unwrap();
        let (selected, partial) = roots(&host.home, "claude", None);
        assert!(partial && selected.is_empty());
        let external = Some((temp.path().to_owned(), 1, 2));
        for invalid in ["cursor", "../other"] {
            assert_eq!(roots(&host.home, invalid, Some(&external)), (vec![], false));
        }
        let device = Device::capture(&host);
        for invalid in [0, 31] {
            assert!(
                device
                    .report(&host.home, invalid, &usage::History::default())
                    .is_err()
            );
        }
    }
    fn idle_session() -> (tempfile::TempDir, Host, Target) {
        use crate::owner::{ExitProof, ProcessProof};
        let (temp, mut host, mut target) = fixture();
        host.connected = true;
        // An eligible idle session with a synthetic catalog and proved exit.
        let mut state = host.store.state().clone();
        let mut upgrades = serde_json::to_value(&state.upgrades).unwrap();
        // Unit tests run without an app bundle. Model a current pair so the
        // upgrade drain assertion exercises the active reader specifically.
        upgrades["components"]["app"] = upgrades["components"]["runtime"].clone();
        upgrades["components"]["codex"] =
            json!({"phase":"current","generation":1,"binding":"synthetic"});
        state.upgrades = serde_json::from_value(upgrades).unwrap();
        state.providers.insert(
            "codex".into(),
            setup::Account {
                identity: "cli:verified".into(),
                cli_profile: Some("a".repeat(64)),
                digest: "fixture".into(),
                models: vec!["fixture".into()],
                ..Default::default()
            },
        );
        target.session_id = Some("thread".into());
        state.tree.update_target(&target).unwrap();
        let chat = state.chats.get_mut(MAIN).unwrap();
        chat.agent.target = target.clone();
        chat.account = Some("cli:verified".into());
        chat.exits.insert(
            target.execution_id.clone(),
            ExitProof {
                process: ProcessProof {
                    guard_pid: 100,
                    child_pid: 101,
                    guard_lifetime: "g".into(),
                    child_lifetime: "c".into(),
                    launch_id: "proof".into(),
                    executable: "/fixture".into(),
                    group: 100,
                    session: 100,
                },
                code: Some(0),
                signal: None,
                escalated: false,
                output_closed: true,
            },
        );
        host.store.commit(state).unwrap();
        (temp, host, target)
    }

    fn image_session() -> (tempfile::TempDir, Host, Target, Vec<ChatImage>) {
        let (temp, mut host, target) = idle_session();
        let candidate = temp.path().join("inert-provider");
        fs::write(&candidate, b"inert test data").unwrap();
        host.registry.adopt("codex", &candidate).unwrap();
        let mut state = host.store.state().clone();
        let account = state.providers.get_mut("codex").unwrap();
        account.digest = host.registry.digest("codex").unwrap();
        account.models.push("next".into());
        account.efforts.insert("next".into(), vec!["high".into()]);
        let mut images = vec![];
        for suffix in [1, 2] {
            let mut bytes = b"\x89PNG\r\n\x1a\n".to_vec();
            bytes.push(suffix);
            let payload = crate::media::ImagePayload::from_bytes(bytes, None).unwrap();
            let image = payload.describe(&target);
            state
                .images
                .store(
                    &host.home,
                    BTreeMap::from([(image.sha256.clone(), payload)]),
                )
                .unwrap();
            images.push(image);
        }
        state.chat(&target).unwrap().agent.messages.push(Message {
            timestamp_ms: Some(now()),
            actual_model: None,
            id: format!("{}:tool:images", target.execution_id),
            role: "system".into(),
            text: "Integration tool".into(),
            status: "completed".into(),
            attachments: vec![],
            images: images.clone(),
        });
        host.store.commit(state).unwrap();
        (temp, host, target, images)
    }

    #[test]
    fn image_reads_preserve_model_and_effort_without_releasing_other_guards() {
        let (_temp, mut host, target, images) = image_session();
        let preferences = |host: &Host| host.snapshot().agents.remove(0).preferences.unwrap();
        let before = preferences(&host);
        assert!(before.editable, "{before:?}");
        assert_eq!(before.providers, ["codex"]);
        let change = Command::SetPreferences {
            target: target.clone(),
            provider: "codex".into(),
            account: "cli:verified".into(),
            model: "next".into(),
            effort: Some("high".into()),
            options: BTreeMap::new(),
            permission: before.permission,
            pin_read_only: false,
            permission_only: false,
            revision: before.revision,
        };

        // Hold both completions in the owner's inbox until after projection and save.
        for image in images {
            let req = Request {
                v: VERSION,
                id: image.id.clone(),
                command: Command::ReadChatImage {
                    target: target.clone(),
                    image_id: image.id,
                    offset: 0,
                },
            };
            assert!(
                matches!(host.handle(&req), Ok(Reply::Receipt { status, .. }) if status=="pending")
            );
        }
        assert_eq!(host.readers.len(), 2);
        assert_eq!(preferences(&host), before);
        assert!(host.lifecycle_ready(host.store.state(), &target).is_err());
        assert!(host.reduction_ready(host.store.state(), &target).is_err());
        assert!(host.require_update_drain().is_err());
        let mut access = change.clone();
        if let Command::SetPreferences { permission, .. } = &mut access {
            *permission = FileAccess::ReadOnly;
        }
        let mut state = host.store.state().clone();
        assert!(matches!(
            host.save_preferences(&mut state, &target, &access),
            Err(Fault("blocked", _))
        ));

        let blocked = |host: &Host| {
            assert!(!preferences(host).editable);
            let mut state = host.store.state().clone();
            assert!(host.save_preferences(&mut state, &target, &change).is_err());
        };
        host.readers.insert("other".into(), target.clone());
        blocked(&host);
        host.read_classes.insert("other".into(), ReadClass::Access);
        blocked(&host);
        host.readers.remove("other");
        host.read_classes.remove("other");
        for status in ["pending", "uncertain", "completed"] {
            let mut state = host.store.state().clone();
            state.chat(&target).unwrap().agent.messages[0].status = status.into();
            host.store.commit(state).unwrap();
            if status != "completed" {
                blocked(&host);
            }
        }

        let mut state = host.store.state().clone();
        host.save_preferences(&mut state, &target, &change)
            .map_err(|e| e.1)
            .unwrap();
        host.store.commit(state).unwrap();
        let after = preferences(&host);
        assert_eq!(after.model.as_deref(), Some("next"));
        assert_eq!(after.effort.as_deref(), Some("high"));
        assert_eq!(after.revision, before.revision + 1);
        assert_eq!(after.permission, before.permission);
        let state = host.store.state();
        let chat = &state.chats[MAIN];
        let defaults = settings::Selection::default();
        let choice = chat
            .agent
            .launch_preferences(&state.providers["codex"], &defaults, None)
            .unwrap();
        assert_eq!(
            (choice.0.as_str(), choice.1.as_deref()),
            ("next", Some("high"))
        );
        let cursor = host.store.cursor();
        for _ in 0..2 {
            finish(&mut host);
            assert!(matches!(host.results.pop(), Some(Reply::ChatImage { .. })));
            assert_eq!(host.store.cursor(), cursor);
            assert_eq!(preferences(&host), after);
        }
        assert!(host.lifecycle_ready(host.store.state(), &target).is_ok());
    }

    #[test]
    fn device_history_lifecycle_preserves_model_controls_and_compaction_until_switch() {
        let (_temp, mut host, target) = idle_session();
        let preferences = |host: &Host| {
            let mut snapshot = host.snapshot();
            let p = snapshot
                .providers
                .iter_mut()
                .find(|p| p.id == "codex")
                .unwrap();
            p.state = "connected".into();
            p.version = Some("0.177.4".into());
            p.models = vec!["fixture".into()];
            host.project_preferences(&mut snapshot);
            snapshot.agents.remove(0).preferences.unwrap()
        };
        let baseline = preferences(&host);
        assert!(baseline.editable);
        assert_eq!(baseline.providers, ["codex"]);
        assert!(host.require_drain(host.store.cursor(), true).is_ok());

        let (release, gate) = mpsc::channel();
        let stamp = Device::stamp(&host);
        let class = ReadClass::of(&request(&target).command);
        assert!(
            host.launch_inspection("device", &target, class, false, move || {
                gate.recv_timeout(Duration::from_secs(5))
                    .map_err(|_| "gate closed")?;
                Ok(Reply::Settings {
                    id: "device".into(),
                    value: json!({"device_usage_stamp":stamp,"late":true}),
                })
            })
            .is_ok()
        );
        assert_eq!(preferences(&host), baseline);
        assert!(host.lifecycle_ready(host.store.state(), &target).is_ok());
        let mut next = host.store.state().clone();
        assert!(next.reserve_compaction(&target, "manual").is_ok());
        assert!(next.chats[MAIN].compacting());
        assert!(host.require_drain(host.store.cursor(), true).is_err());
        host.readers.insert("other".into(), target.clone());
        for other in [None, Some(ReadClass::History), Some(ReadClass::Access)] {
            if let Some(other) = other {
                host.read_classes.insert("other".into(), other);
            }
            assert!(host.lifecycle_ready(host.store.state(), &target).is_err());
            assert!(!preferences(&host).editable);
        }
        host.readers.remove("other");
        host.read_classes.remove("other");

        let switch = Request {
            v: VERSION,
            id: "new-session".into(),
            command: Command::CreateWorkspaceSession {
                expected_workspace_session_id: target.conversation_id.clone(),
                target,
            },
        };
        assert!(matches!(host.handle(&switch), Ok(Reply::Receipt { .. })));
        release.send(()).unwrap();
        finish(&mut host);
        assert!(
            matches!(&host.results[..],[Reply::Error {code,retryable:true,..}] if code=="stale_target")
        );
        assert!(host.readers.is_empty());
    }
}
