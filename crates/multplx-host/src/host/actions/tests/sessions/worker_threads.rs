//! Serialized user commands and real store/checkout state. No provider launches.
use super::*;

fn thread(id: &str, session: &Target, project: Option<&str>) -> Request {
    request(
        id,
        Command::CreateWorkerThread {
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
fn worker_creation_fails_closed_and_only_conversation_actions_are_available() {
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
    assert!(tree.batch(&target, "attempt", &[item], now()).is_err());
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
    assert_eq!(prefs.worker_permission, None);
    assert_eq!(prefs.worker_permission_limit, None);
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
