//! Serialized user commands and real store/checkout state. No provider launches.
use super::*;

fn thread(id: &str, session: &Target, project: Option<&str>) -> Request {
    request(
        id,
        Command::CreateWorkerThread {
            choice: None,
            target: session.clone(),
            expected_workspace_session_id: session.conversation_id.clone(),
            project_id: project.map(str::to_owned),
        },
    )
}

fn send(id: &str, target: &Target, text: &str) -> Request {
    request(
        id,
        Command::Send {
            target: target.clone(),
            text: text.into(),
            mode: BusyMode::Queue,
            attachments: vec![],
            chat_reference_ids: vec![],
        },
    )
}

#[test]
fn draft_previews_reserve_nothing_and_promote_only_the_chosen_address() {
    let (_tmp, mut host, main) = fixture_with_message("Reference source");
    let cursor = host.store.cursor();
    let preview = |host: &mut Host, id: &str| {
        let req = request(
            id,
            Command::PreviewWorkerThread {
                target: main.clone(),
                expected_workspace_session_id: main.conversation_id.clone(),
                project_id: None,
            },
        );
        let Reply::Settings { value, .. } = apply(host, &req) else {
            panic!()
        };
        assert_eq!(value["workspace_session_id"], MAIN);
        serde_json::from_value::<Agent>(value["agent"].clone()).unwrap()
    };
    let first = preview(&mut host, "draft-first");
    let second = preview(&mut host, "draft-second");
    assert_eq!(preview(&mut host, "draft-first"), first);
    assert_ne!(first.target, second.target);
    assert!(first.preferences.is_some());
    assert_eq!(host.store.cursor(), cursor);
    assert!(host.store.home_lease(first.target.lease_id()).is_none());
    assert_eq!(host.snapshot().agents.len(), 1);
    assert!(
        host.handle(&send("premature", &first.target, "No target"))
            .is_err()
    );
    let mut invalid = thread("draft-second", &main, None);
    let Command::CreateWorkerThread { choice, .. } = &mut invalid.command else {
        panic!()
    };
    *choice = Some(Box::new(WorkerThreadChoice {
        provider: "codex".into(),
        account: "other".into(),
        model: "test".into(),
        options: BTreeMap::new(),
        effort: None,
        permission: FileAccess::ReadOnly,
        pin_read_only: false,
    }));
    assert!(host.handle(&invalid).is_err());
    assert_eq!(host.store.cursor(), cursor);
    apply(&mut host, &thread("draft-second", &main, None));
    let snapshot = host.snapshot();
    assert_eq!(snapshot.agents.len(), 2);
    assert_eq!(snapshot.agents[1].target, second.target);
    assert_eq!(
        snapshot.empty_worker_threads,
        std::slice::from_ref(&second.target.conversation_id)
    );
    let search = json!({"v":VERSION,"op":"search_workspace","id":"find-unused",
                        "target":main,"query":"Thread 1"});
    let lookup = Request::decode(&serde_json::to_vec(&search).unwrap()).unwrap();
    let Reply::Settings { value, .. } = apply(&mut host, &lookup) else {
        panic!()
    };
    assert_eq!(value["rows"], json!([]));
    apply(
        &mut host,
        &send("first-send", &second.target, "Keep the first title"),
    );
    let snapshot = host.snapshot();
    assert_eq!(snapshot.agents[1].name, "Keep the first title");
    assert!(snapshot.empty_worker_threads.is_empty());
    assert!(host.store.home_lease(first.target.lease_id()).is_none());
}

#[test]
fn draft_model_requires_the_reviewed_verified_account_and_a_fresh_thread() {
    let (_tmp, mut host, main) = fixture();
    apply(&mut host, &thread("draft-choice", &main, None));
    let mut state = host.store.state().clone();
    let target = state.chats["thread-draft-choice"].agent.target.clone();
    let mut upgrades = serde_json::to_value(&state.upgrades).unwrap();
    upgrades["components"]["codex"] =
        json!({"phase":"current","generation":1,"binding":"synthetic"});
    state.upgrades = serde_json::from_value(upgrades).unwrap();
    let account = state.providers.get_mut("codex").unwrap();
    account.models.push("compact".into());
    let mut provider = host
        .provider_info()
        .into_iter()
        .find(|p| p.id == "codex")
        .unwrap();
    provider.state = "connected".into();
    provider.version = Some("0.174.0".into());
    provider.account = Some(account.identity.clone());
    provider.models.clone_from(&account.models);
    let providers = [provider];
    let mut choice = WorkerThreadChoice {
        provider: "codex".into(),
        account: "stale".into(),
        model: "compact".into(),
        options: BTreeMap::new(),
        effort: None,
        permission: FileAccess::ReadOnly,
        pin_read_only: true,
    };
    assert!(
        host.apply_worker_choice(&mut state, &target, &choice, &providers)
            .is_err()
    );
    choice
        .account
        .clone_from(&state.providers["codex"].identity);
    assert!(
        host.apply_worker_choice(&mut state, &target, &choice, &providers)
            .is_ok()
    );
    let chat = &state.chats["thread-draft-choice"];
    assert_eq!(chat.agent.requested_model.as_deref(), Some("compact"));
    assert_eq!(chat.account.as_ref(), Some(&choice.account));
    assert!(state.empty_worker_thread(chat));
    assert!(
        host.apply_worker_choice(&mut state, &target, &choice, &providers)
            .is_err()
    );
}

#[test]
fn empty_thread_is_a_replayable_session_member_with_no_assignment_or_turn() {
    let (_tmp, mut host, main) = fixture();
    let original = host.snapshot().agents.remove(0);
    let create = thread("ABC-1", &main, None);
    let saved = apply(&mut host, &create);
    assert!(matches!(&saved, Reply::Receipt { status, message, .. }
        if status == "saved" && message == "thread-ABC-1"));
    let cursor = host.store.cursor();
    assert_eq!(apply(&mut host, &create), saved);
    assert!(host.handle(&thread("ABC-1", &main, Some("other"))).is_err());
    assert_eq!(host.store.cursor(), cursor);
    let snapshot = host.snapshot();
    assert_eq!(snapshot.agents.len(), 2);
    assert_eq!(snapshot.empty_worker_threads, ["thread-ABC-1"]);
    assert_eq!(snapshot.agents[0], original);
    assert_eq!(snapshot.workspace_sessions.len(), 1);
    assert_eq!(snapshot.workspace_sessions[0].active_count, 1);
    assert!(snapshot.side_chats.is_empty());
    let worker = &snapshot.agents[1];
    let target = &worker.target;
    assert!(target.is_worker_thread());
    assert_eq!(target.task_id, "thread-ABC-1");
    assert_eq!(worker.role, "worker");
    assert_eq!(worker.name, "Thread 1");
    assert_eq!(worker.state, "idle");
    assert!(worker.messages.is_empty() && worker.queue.is_empty());
    assert!(worker.parent_id.is_none() && worker.parent_delivered.is_none());
    assert!(worker.completed_at_ms.is_none() && worker.reporting_blocker.is_none());
    assert!(worker.context_window.is_none() && worker.prompt_suggestion.is_none());
    assert!(target.turn_id.is_none() && target.session_id.is_none());
    assert!(worker.can_archive && !worker.can_handoff);
    assert!(host.runs.is_empty());
    let state = host.store.state();
    assert!(state.same_session(&main, target));
    assert!(state.tree.parent(target).unwrap().is_none());
    assert!(state.tree.task(target).unwrap().is_none());
    assert!(state.tree.children(&main).unwrap().is_empty());
    assert!(state.tree.assignments().next().is_none());
    assert!(!state.tree.brief(target).unwrap().contains("orchestrator"));
    assert_eq!(state.tree.active(), 1);
    assert_eq!(state.workspace_target(target).unwrap(), target);
    assert_ne!(host.scratch(target).unwrap(), host.scratch(&main).unwrap());
    assert_ne!(
        host.store.home_lease(target.lease_id()).unwrap().token,
        host.store.home_lease(main.lease_id()).unwrap().token
    );
    apply(&mut host, &thread("second", &main, None));
    let snapshot = host.snapshot();
    let second = &snapshot.agents[2];
    assert_eq!(second.name, "Thread 2");
    assert_ne!(
        host.scratch(target).unwrap(),
        host.scratch(&second.target).unwrap()
    );
    apply(&mut host, &send("user", target, "  Review\nthis sample  "));
    let snapshot = host.snapshot();
    assert_eq!(snapshot.agents[1].name, "Review this sample");
    assert_eq!(snapshot.agents[1].queue.len(), 1);
    assert!(snapshot.agents[2].queue.is_empty());
    assert_eq!(snapshot.agents[0], original);
    assert_eq!(host.snapshot_for(MAIN).agents[1].name, "Thread 1");
}

#[test]
fn workspace_switch_and_restart_restore_exact_threads_and_fence_other_contexts() {
    let (tmp, mut host, main) = fixture();
    let main = settle(&mut host, &main);
    apply(&mut host, &create("other-session", &main));
    let session = current(&host);
    let create = thread("mine", &session, None);
    let saved = apply(&mut host, &create);
    let t = host.snapshot().agents[1].target.clone();
    apply(&mut host, &send("user", &t, "Private work"));
    let active = start(&mut host, t);
    let idle = settle(&mut host, &active);
    let id = idle.session_id.as_deref().unwrap();
    let mut state = host.store.state().clone();
    assert!(state.thread_in_other_session(&session, "codex", id));
    assert!(!state.thread_in_other_session(&idle, "codex", id));
    state.retain_thread(&idle);
    state.chat(&idle).unwrap().agent.target.session_id = None;
    assert!(state.thread_in_other_session(&session, "codex", id));
    apply(&mut host, &select("leave", &session, MAIN));
    assert_eq!(host.snapshot().agents.len(), 1);
    assert!(host.handle(&thread("late", &session, None)).is_err());
    assert!(host.handle(&send("wrong", &idle, "stale")).is_err());
    assert_eq!(apply(&mut host, &create), saved);
    assert_eq!(current(&host), main);
    apply(
        &mut host,
        &select("return", &main, &session.conversation_id),
    );
    drop(host);
    let mut host = Host::open(&tmp.path().join("workspace")).unwrap();
    apply(&mut host, &request("hello-again", Command::Hello));
    assert_eq!(apply(&mut host, &create), saved);
    let snapshot = host.snapshot();
    assert_eq!(snapshot.workspace_sessions.len(), 2);
    assert_eq!(snapshot.agents.len(), 2);
    let fresh = &snapshot.agents[1].target;
    assert_eq!(current(&host).conversation_id, session.conversation_id);
    assert_ne!(fresh.owner_id, idle.owner_id);
    assert_eq!(fresh.session_id, idle.session_id);
    assert_eq!(fresh.conversation_id, idle.conversation_id);
    assert_eq!(fresh.attempt_id, idle.attempt_id);
    assert!(host.store.state().same_session(&current(&host), fresh));
    assert!(host.handle(&send("stale", &idle, "old owner")).is_err());
    assert!(snapshot.agents[1].queue.is_empty());
}

#[test]
fn worker_creation_fails_closed_and_rejects_assignment_or_main_only_commands() {
    let (_tmp, mut host, main) = fixture();
    let mut create = thread("fresh", &main, None);
    let cursor = host.store.cursor();
    create.id = "../broken".into();
    assert!(create.validate().is_err());
    create.id = "fresh".into();
    let Command::CreateWorkerThread {
        expected_workspace_session_id,
        ..
    } = &mut create.command
    else {
        unreachable!()
    };
    *expected_workspace_session_id = "wrong".into();
    assert!(host.handle(&create).is_err());
    assert!(
        host.handle(&thread("unknown", &main, Some("missing")))
            .is_err()
    );
    assert_eq!(host.store.cursor(), cursor);
    apply(&mut host, &thread("fresh", &main, None));
    let target = host.snapshot().agents.remove(1).target;
    let Command::CreateWorkerThread { target: root, .. } = &mut create.command else {
        unreachable!()
    };
    *root = target.clone();
    assert!(create.validate().is_err());
    assert!(host.handle(&create).is_err());
    for command in [
        Command::Retire {
            target: target.clone(),
        },
        Command::Cancel {
            target: target.clone(),
        },
        Command::Complete {
            target: target.clone(),
        },
    ] {
        assert!(host.handle(&request("denied", command)).is_err());
    }
    apply(
        &mut host,
        &request(
            "hide",
            Command::HideFromGraph {
                target: target.clone(),
            },
        ),
    );
    assert!(host.snapshot().agents[1].graph_hidden);
    apply(
        &mut host,
        &request(
            "show",
            Command::RestoreToGraph {
                target: target.clone(),
            },
        ),
    );
    assert!(!host.snapshot().agents[1].graph_hidden);
    apply(
        &mut host,
        &request(
            "archive",
            Command::Archive {
                target: target.clone(),
            },
        ),
    );
    assert!(host.snapshot().agents[1].archived);
    assert!(host.handle(&send("blocked", &target, "No")).is_err());
    apply(
        &mut host,
        &request(
            "reopen",
            Command::Open {
                target: target.clone(),
            },
        ),
    );
    assert!(!host.snapshot().agents[1].archived);

    let mut state = host.store.state().clone();
    let child = delegate(&mut host, &main);
    let mut tree = host.store.state().tree.clone();
    let item = tree.item(&child).unwrap().unwrap().clone();
    let batch = request(
        "attempt",
        Command::Batch {
            target: target.clone(),
            items: vec![item],
        },
    );
    assert!(host.handle(&batch).is_err());
    assert!(
        host.store
            .state()
            .tree
            .children(&target)
            .unwrap()
            .is_empty()
    );
    assert!(tree.replace(&child, &target, "attempt", true).is_err());
    state.chat(&target).unwrap().agent.role = "orchestrator".into();
    assert!(state.validate_sessions().is_err());
    let mut row = serde_json::to_value(host.store.state()).unwrap();
    row["tree"]["nodes"]["thread-fresh"]
        .as_object_mut()
        .unwrap()
        .remove("worker_session");
    let damaged: State = serde_json::from_value(row).unwrap();
    assert!(damaged.validate_sessions().is_err());
}

#[test]
fn project_and_worker_defaults_are_frozen_before_any_checkout_or_launch() {
    let (tmp, mut host, main) = fixture();
    let project = reports::project(&tmp, &mut host, "sample");
    let mut state = host.store.state().clone();
    state.default_permission = Some(FileAccess::WorkspaceEdit);
    host.store.commit(state).unwrap();
    let defaults = json!({"worker":{"harness":"codex","model":"chosen","effort":"medium"}});
    settings::execute(
        &host.home,
        &host.home.join("artifacts/providers"),
        &[],
        &SettingsAction::SaveModels {
            expected: json!({}),
            defaults: defaults.clone(),
        },
    )
    .unwrap();
    apply(&mut host, &thread("project", &main, Some(&project)));
    settings::execute(
        &host.home,
        &host.home.join("artifacts/providers"),
        &[],
        &SettingsAction::SaveModels {
            expected: defaults,
            defaults: json!({}),
        },
    )
    .unwrap();
    let worker = host.snapshot().agents.remove(1);
    let target = &worker.target;
    let prefs = worker.preferences.unwrap();
    assert_eq!(prefs.permission, FileAccess::WorkspaceEdit);
    assert_eq!(prefs.worker_permission, Some(FileAccess::WorkspaceEdit));
    assert_eq!(
        prefs.worker_permission_limit,
        Some(FileAccess::WorkspaceEdit)
    );
    assert_eq!(prefs.model.as_deref(), Some("chosen"));
    assert_eq!(prefs.effort.as_deref(), Some("medium"));
    assert_eq!(worker.project_id.as_ref(), Some(&project));
    let mut state = host.store.state().clone();
    assert!(state.projects.unallocated(target).unwrap());
    assert!(state.chat(target).unwrap().check_project(None).is_err());
    let checkout = state.projects.prepare(target).unwrap().unwrap();
    assert_eq!(checkout.project_id, project);
    assert_ne!(checkout.path, tmp.path().join("sample"));
    state
        .chat(target)
        .unwrap()
        .check_project(Some(&checkout))
        .unwrap();
    state.validate_sessions().unwrap();
    state.chat(target).unwrap().agent.project_id = None;
    assert!(state.validate_sessions().is_err());
}

#[test]
fn only_active_workers_consume_background_capacity() {
    let (_tmp, mut host, main) = fixture();
    let main = settle(&mut host, &main);
    apply(&mut host, &thread("first", &main, None));
    apply(&mut host, &thread("second", &main, None));
    let snapshot = host.snapshot();
    let first = &snapshot.agents[1].target;
    let second = &snapshot.agents[2].target;
    let mut tree = host.store.state().tree.clone();
    tree.set_concurrency(1).unwrap();
    assert_eq!(tree.active_background(), 0);
    assert!(tree.admit(first, now()).unwrap());
    assert_eq!(tree.active_background(), 1);
    assert!(!tree.admit(second, now()).unwrap());
    assert!(tree.admit(&main, now()).unwrap());
    assert_eq!(tree.active_background(), 1);
    tree.release(first).unwrap();
    assert_eq!(
        tree.next(&[first.clone(), second.clone()], now()).as_ref(),
        Some(second)
    );
    assert!(tree.admit(second, now()).unwrap());
}

#[test]
fn first_project_send_accepts_only_reviewed_skills_and_rechecks_the_worker_checkout() {
    use std::fs;

    let (tmp, mut host, main) = fixture();
    let project = reports::project(&tmp, &mut host, "sample");
    crate::store::private_directory(&host.home.join("artifacts")).unwrap();
    fs::create_dir_all(host.home.join("artifacts/test-user")).unwrap();
    fs::write(
        tmp.path().join("sample/.mcp.json"),
        r#"{"mcpServers":{"project-server":{"url":"https://example.org/mcp"}}}"#,
    )
    .unwrap();
    let source = tmp.path().join("sample/.agents/skills/reviewed");
    fs::create_dir_all(&source).unwrap();
    fs::write(
        source.join("SKILL.md"),
        "---\nname: reviewed\ndescription: Test\ndisable-model-invocation: true\n---\nUse this reviewed skill.",
    ).unwrap();
    apply(&mut host, &thread("project", &main, Some(&project)));
    let target = host.snapshot().agents.remove(1).target;
    let catalog = |action| {
        inspection::Settings::capture(&host)
            .execute(&action, "tools")
            .unwrap()
    };
    let local = catalog(SettingsAction::Skills)["skills"][0]["invocation"]
        .as_str()
        .unwrap()
        .to_owned();
    assert!(
        host.store
            .state()
            .clone()
            .pin_human(&host.home, &target, "Use local", &[local])
            .is_err()
    );
    let project_id = Some(project);
    let scan = catalog(SettingsAction::LibraryScan {
        project_id: project_id.clone(),
    });
    let choice = |row: &Value, enabled| SettingsAction::LibraryApply {
        project_id: project_id.clone(),
        choices: vec![LibraryChoice {
            id: row["id"].as_str().unwrap().into(),
            revision: row["revision"].as_str().unwrap().into(),
            conversation_id: Some(target.conversation_id.clone()),
            providers: vec!["codex".into()],
            roles: vec!["worker".into()],
            enabled,
            approve_environment: false,
            approve_env_file: None,
            autostart: false,
        }],
    };
    let items = scan["items"].as_array().unwrap();
    assert_eq!(items.len(), 2, "{scan}");
    for item in items {
        catalog(choice(item, true));
    }
    let list = catalog(SettingsAction::LibraryList {
        project_id: project_id.clone(),
    });
    let item = |kind| {
        list["items"]
            .as_array()
            .unwrap()
            .iter()
            .find(|item| item["kind"] == kind)
            .unwrap()
    };
    assert_eq!(
        item("mcp")["effective"]["unknown"],
        json!([target.conversation_id]),
        "{list}"
    );
    let row = item("skill");
    assert_eq!(
        row["effective"]["assigned"],
        json!([target.conversation_id]),
        "{row}"
    );
    let reference = crate::library::skills::invocation(
        row["id"].as_str().unwrap(),
        row["revision"].as_str().unwrap(),
        "reviewed",
    );
    let mut first = send("first", &target, "Review this");
    let Command::Send { attachments, .. } = &mut first.command else {
        unreachable!()
    };
    attachments.push(reference);
    apply(&mut host, &first);
    let mut state = host.store.state().clone();
    let message = state.chats[&target.conversation_id]
        .queue
        .pending_messages()
        .next()
        .unwrap()
        .clone();
    assert!(state.projects.unallocated(&target).unwrap());
    let deliver = |state: &State| state.turn_attachments(&host.home, &target, &message);
    assert!(deliver(&state).is_err());
    let checkout = state.projects.prepare(&target).unwrap().unwrap();
    let parts = deliver(&state).unwrap();
    assert!(String::from_utf8_lossy(&parts[0].bytes).contains("Use this reviewed skill."));
    let deny = checkout.path.join(".claude/settings.local.json");
    fs::create_dir_all(deny.parent().unwrap()).unwrap();
    fs::write(&deny, r#"{"skillOverrides":{"reviewed":"off"}}"#).unwrap();
    assert!(deliver(&state).is_err());
    fs::remove_file(deny).unwrap();
    assert!(deliver(&state).is_ok());
    inspection::Settings::capture(&host)
        .execute(&choice(row, false), "disable")
        .unwrap();
    assert!(deliver(&state).is_err());
}

#[path = "worker_threads/delegation.rs"]
mod delegation;

#[path = "worker_threads/secret_use.rs"]
mod secret_use;

#[path = "worker_threads/widgets.rs"]
mod widgets;
