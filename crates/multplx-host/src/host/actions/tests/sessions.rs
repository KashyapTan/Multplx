//! Real serialized handler and store. As in the surrounding action tests,
//! only the provider start and verified turn end are synthetic.
use super::*;

fn request(id: &str, command: Command) -> Request {
    let request = Request {
        v: VERSION,
        id: id.into(),
        command,
    };
    Request::decode(&serde_json::to_vec(&request).unwrap()).unwrap()
}

fn create(id: &str, target: &Target) -> Request {
    request(
        id,
        Command::CreateWorkspaceSession {
            expected_workspace_session_id: target.conversation_id.clone(),
            target: target.clone(),
        },
    )
}

fn select(id: &str, target: &Target, destination: &str) -> Request {
    request(
        id,
        Command::SelectWorkspaceSession {
            expected_workspace_session_id: target.conversation_id.clone(),
            workspace_session_id: destination.into(),
            target: target.clone(),
        },
    )
}

fn apply(host: &mut Host, request: &Request) -> Reply {
    host.handle(request)
        .unwrap_or_else(|e| panic!("{}: {}", e.0, e.1))
}

fn current(host: &Host) -> Target {
    host.snapshot().agents.remove(0).target
}

fn delegate(host: &mut Host, actor: &Target) -> Target {
    replay(
        host,
        actor,
        "batch",
        "mx_delegate",
        json!({
            "items":[{"id":"read","role":"researcher","name":"Reader","text":"Read inputs"}]
        }),
    );
    host.store.state().tree.children(actor).unwrap().remove(0)
}

#[test]
fn independent_live_roots_receive_only_their_own_children_and_reports() {
    let (_tmp, mut host, original) = fixture_with_message("Research original");
    let child = delegate(&mut host, &original);
    let child = start(&mut host, child);
    let new = create("new", &original);
    let saved = apply(&mut host, &new);
    let snapshot = host.snapshot();
    let fresh = current(&host);
    assert_eq!(fresh.home_id, original.home_id);
    assert_ne!(fresh.conversation_id, original.conversation_id);
    assert_eq!(fresh.task_id, MAIN);
    assert!(fresh.is_main());
    assert!(fresh.session_id.is_none() && fresh.turn_id.is_none());
    assert_eq!(
        snapshot.workspace_session_id.as_ref(),
        Some(&fresh.conversation_id)
    );
    assert!(
        matches!(&saved, Reply::Receipt { status, message, .. } if status == "saved" && message == &fresh.conversation_id)
    );
    assert_eq!(snapshot.agents.len(), 1);
    assert!(snapshot.agents[0].messages.is_empty() && snapshot.agents[0].queue.is_empty());
    assert!(snapshot.questions.is_empty() && snapshot.evidence.is_empty());
    assert_eq!(snapshot.workspace_sessions[1].active_count, 2);
    assert_eq!(snapshot.workspace_sessions[1].title, "Research original");
    assert_ne!(
        host.scratch(&fresh).unwrap(),
        host.scratch(&original).unwrap()
    );
    assert_ne!(
        host.store.home_lease(fresh.lease_id()).unwrap().token,
        host.store.home_lease(original.lease_id()).unwrap().token
    );
    assert!(host.store.state().thread_in_other_session(
        &fresh,
        "codex",
        original.session_id.as_deref().unwrap()
    ));
    let mut reset = host.store.state().clone();
    reset.retain_thread(&original);
    reset.chat(&original).unwrap().agent.target.session_id = None;
    assert!(reset.thread_in_other_session(
        &fresh,
        "codex",
        original.session_id.as_deref().unwrap()
    ));
    assert!(host.require_drain(host.store.cursor(), true).is_err());

    // Neither a late UI action nor a new parent can affect the old branch.
    assert!(matches!(
        host.handle(&request(
            "late",
            Command::Stop {
                target: child.clone()
            }
        )),
        Err(Fault("stale_target", _))
    ));
    assert!(
        host.store
            .state()
            .tree
            .clone()
            .replace(&child, &fresh, "bad", true)
            .is_err()
    );
    assert_eq!(apply(&mut host, &new), saved);
    assert_eq!(host.snapshot().workspace_sessions.len(), 2);
    let old = replay(&mut host, &original, "inspect", "mx_inspect", json!({}));
    assert_eq!(old["agents"].as_array().unwrap().len(), 2);
    assert!(
        host.snapshot_for(&child.conversation_id)
            .workspace_sessions
            .is_empty()
    );

    let evidence = call(
        &mut host,
        &child,
        "record",
        "mx_record_evidence",
        json!({
            "summary":"Read inputs", "artifact":"Original results"
        }),
    );
    call(
        &mut host,
        &child,
        "done",
        "mx_report_status",
        json!({
            "status":"done", "text":"Original complete", "evidence_id":evidence["evidence_id"]
        }),
    );
    settle(&mut host, &child);
    assert!(host.snapshot().evidence.is_empty());
    assert!(host.snapshot().agents[0].queue.is_empty());
    assert_eq!(host.store.state().chats[MAIN].queue.items().len(), 1);
    let back = select("back", &fresh, MAIN);
    apply(&mut host, &back);
    let restored = host.snapshot();
    assert_eq!(restored.agents.len(), 2);
    assert_eq!(restored.evidence.len(), 1);
    assert_eq!(restored.agents[0].target, original);
    assert_eq!(restored.agents[0].queue.len(), 1);
    // A lost create receipt cannot switch the projection back, or replay a wake.
    let cursor = host.store.cursor();
    assert_eq!(apply(&mut host, &new), saved);
    assert_eq!(host.store.cursor(), cursor);
    assert_eq!(current(&host), original);
    assert_eq!(host.snapshot().agents[0].queue.len(), 1);
}

#[test]
fn selected_session_survives_restart_with_distinct_sender_and_replay_fences() {
    let (tmp, mut host, original) = fixture_with_message("First");
    let original = settle(&mut host, &original);
    apply(
        &mut host,
        &request(
            "change-default",
            Command::Settings {
                target: original.clone(),
                action: SettingsAction::SavePermissions {
                    expected: FileAccess::FullAccess,
                    permission: FileAccess::WorkspaceEdit,
                },
            },
        ),
    );
    assert_eq!(
        host.store.state().chats[MAIN].permission(),
        FileAccess::FullAccess
    );
    let new = create("start", &original);
    let saved = apply(&mut host, &new);
    let fresh = current(&host);
    assert_eq!(
        host.store.state().chats[&fresh.conversation_id].permission(),
        FileAccess::ReadOnly
    );
    let invalid = select("missing", &fresh, "unknown");
    assert!(host.handle(&invalid).is_err());
    let mut stale = select("wrong", &fresh, MAIN);
    let Command::SelectWorkspaceSession {
        expected_workspace_session_id,
        ..
    } = &mut stale.command
    else {
        unreachable!()
    };
    *expected_workspace_session_id = MAIN.into();
    assert!(host.handle(&stale).is_err());
    apply(
        &mut host,
        &request(
            "second",
            Command::Send {
                chat_reference_ids: vec![],
                target: fresh.clone(),
                text: "Second".into(),
                attachments: vec![],
                mode: BusyMode::Queue,
            },
        ),
    );
    let active = start(&mut host, fresh.clone());
    let child = delegate(&mut host, &active);
    let settled = settle(&mut host, &active);
    assert_eq!(
        host.store
            .home_lease(&child.home_id)
            .unwrap()
            .home
            .parent
            .as_deref(),
        Some(fresh.lease_id())
    );
    let stale_child = select("not-root", &settled, &child.conversation_id);
    assert!(host.handle(&stale_child).is_err());
    drop(host);
    let mut host = Host::open(&tmp.path().join("workspace")).unwrap();
    apply(&mut host, &request("hello", Command::Hello));
    let restored = current(&host);
    assert_eq!(restored.conversation_id, fresh.conversation_id);
    assert_ne!(restored.owner_id, fresh.owner_id);
    assert_eq!(host.snapshot().agents.len(), 2);
    assert_eq!(host.snapshot().agents[1].queue.len(), 1);
    assert_eq!(apply(&mut host, &new), saved);
    assert_eq!(host.snapshot().workspace_sessions.len(), 2);
    apply(&mut host, &select("back", &restored, MAIN));
    assert_eq!(host.snapshot().agents.len(), 1);
    assert_eq!(current(&host).session_id, original.session_id);
    assert!(host.snapshot().agents[0].queue.is_empty());
}

#[test]
fn legacy_selection_and_stale_navigation_are_checked_without_provider_activity() {
    let (_tmp, mut host, main) = fixture();
    let before = serde_json::to_value(host.store.state()).unwrap();
    assert!(before.get("selected_session").is_none());
    let legacy: State = serde_json::from_value(before).unwrap();
    assert_eq!(legacy.selected_session(), MAIN);
    let child = delegate(&mut host, &main);
    let mut forged = create("forged", &main);
    let Command::CreateWorkspaceSession { target, .. } = &mut forged.command else {
        unreachable!()
    };
    *target = child;
    assert!(forged.validate().is_err());
    assert!(host.handle(&forged).is_err());
    let mut invalid = legacy;
    invalid.selected_session = Some("unknown".into());
    assert!(invalid.validate_sessions().is_err());
    let cursor = host.store.cursor();
    let new = create("new", &main);
    apply(&mut host, &new);
    assert_eq!(host.store.cursor(), cursor + 1);
    assert!(host.handle(&create("late", &main)).is_err());
    assert_eq!(host.store.cursor(), cursor + 1);
}

#[test]
fn large_retained_queues_do_not_spend_the_new_sessions_frame_budget() {
    let (_tmp, mut host, main) = fixture();
    let main = settle(&mut host, &main);
    let mut state = host.store.state().clone();
    let chat = state.chat(&main).unwrap();
    for index in 0..12 {
        let id = format!("queued-{index}");
        chat.queue
            .apply(
                &format!("command:{id}"),
                QueueCommand::Send {
                    message: queue::Message {
                        id: id.clone(),
                        text: "x".repeat(60 * 1024),
                        attachments: vec![],
                    },
                    mode: BusyMode::Queue,
                    expected_turn: None,
                },
            )
            .unwrap();
    }
    assert!(state.check_space().is_err());
    host.store.commit(state).unwrap();
    apply(&mut host, &create("fresh", &main));
    let fresh = current(&host);
    assert!(host.store.state().check_space().is_ok());
    assert!(host.store.state().check_space_for(MAIN).is_err());
    apply(
        &mut host,
        &request(
            "message",
            Command::Send {
                chat_reference_ids: vec![],
                target: fresh.clone(),
                text: "New work".into(),
                attachments: vec![],
                mode: BusyMode::Queue,
            },
        ),
    );
    let current = host.snapshot();
    assert_eq!(current.agents[0].queue[0].text, "New work");
    assert_eq!(current.workspace_sessions[1].title, "x".repeat(80));
    assert_eq!(host.store.state().chats[MAIN].queue.items().len(), 12);
    let foreign = Command::Settings {
        target: fresh,
        action: SettingsAction::NativeApply {
            project_id: None,
            choices: vec![NativeChoice {
                id: "fixture".into(),
                revision: "one".into(),
                providers: vec!["codex".into()],
                roles: vec![],
                enabled: true,
                conversation_id: Some(MAIN.into()),
                remove: false,
            }],
        },
    };
    assert!(matches!(
        host.store.state().verify_session_inputs(&foreign),
        Err(Fault("stale_target", _))
    ));
}

#[test]
fn hidden_requests_count_one_model_batch_without_disclosing_question_or_model_details() {
    let (_tmp, mut host, main) = fixture();
    replay(
        &mut host,
        &main,
        "batch",
        "mx_delegate",
        json!({"items":[
            {"id":"a","role":"researcher","name":"One","text":"Review first"},
            {"id":"b","role":"researcher","name":"Two","text":"Review second"}
        ]}),
    );
    let mut state = host.store.state().clone();
    for child in state.tree.children(&main).unwrap() {
        state.chat(&child).unwrap().awaiting_model = Some(model_routes::Pending::unavailable(
            "one-group",
            "fixture",
            "Pick models",
        ));
    }
    state.tree.ask(&main, "priority", "Which order?").unwrap();
    host.store.commit(state).unwrap();
    let before = host.snapshot();
    assert_eq!(before.questions.len(), 1);
    assert_eq!(before.model_requests[0].items.len(), 2);
    assert_eq!(before.workspace_sessions[0].pending_count, 2);
    apply(&mut host, &create("fresh", &main));
    let fresh = host.snapshot();
    assert!(fresh.questions.is_empty() && fresh.model_requests.is_empty());
    assert_eq!(fresh.workspace_background_pending_count, Some(2));
    assert_eq!(fresh.workspace_sessions[1].pending_count, 2);
    let old = host.snapshot_for(MAIN);
    assert_eq!(old.questions, before.questions);
    assert_eq!(old.model_requests, before.model_requests);
}

fn save_primary(host: &mut Host, id: &str, provider: &str, model: &str) {
    let defaults = settings::defaults(&host.home).unwrap();
    let target = current(host);
    let command = request(
        id,
        Command::Settings {
            target,
            action: SettingsAction::SaveModels {
                expected: serde_json::to_value(defaults).unwrap(),
                defaults: json!({"primary":{"harness":provider,"model":model,"effort":"high"}}),
            },
        },
    );
    apply(host, &command);
    let saved = settings::defaults(&host.home).unwrap().primary.unwrap();
    assert_eq!(saved.model, model);
    assert_eq!(saved.harness, provider);
    assert!(saved.binding.is_some());
}

#[test]
fn future_orchestrator_default_keeps_current_override_and_permission_separate() {
    let (_tmp, mut host, original) = fixture();
    let original = settle(&mut host, &original);
    let mut prefs = host.snapshot().agents.remove(0).preferences.unwrap();
    let mut state = host.store.state().clone();
    let account = state.providers.get_mut("codex").unwrap();
    account.models.extend(["current".into(), "future".into()]);
    account.efforts.insert("future".into(), vec!["high".into()]);
    let chat = state.chat(&original).unwrap();
    prefs.model = Some("current".into());
    prefs.revision = 9;
    chat.agent.requested_model = prefs.model.clone();
    chat.agent.preferences = Some(prefs);
    state.default_permission = Some(FileAccess::WorkspaceEdit);
    host.store.commit(state).unwrap();

    save_primary(&mut host, "future", "codex", "future");
    let previous = host.snapshot().agents.remove(0).preferences.unwrap();
    assert_eq!(previous.model.as_deref(), Some("current"));
    assert_eq!(previous.permission, FileAccess::FullAccess);
    assert_eq!(previous.revision, 9);
    apply(&mut host, &create("new", &original));
    let new = current(&host);
    let agent = host.snapshot().agents.remove(0);
    let prefs = agent.preferences.unwrap();
    assert_eq!(agent.requested_model.as_deref(), Some("future"));
    assert_eq!(prefs.model.as_deref(), Some("future"));
    assert_eq!(prefs.effort.as_deref(), Some("high"));
    assert_eq!(prefs.revision, 0);
    assert_eq!(prefs.permission, FileAccess::ReadOnly);
    assert_eq!(
        host.store.state().chats[&new.conversation_id]
            .account
            .as_deref(),
        Some("cli:fixture")
    );
    apply(&mut host, &select("return", &new, MAIN));
    assert_eq!(
        host.snapshot().agents[0].preferences.as_ref(),
        Some(&previous)
    );
    assert_eq!(current(&host), original);
    assert!(host.runs.is_empty());
}

#[test]
fn implicit_current_model_and_bound_old_sessions_survive_changes_to_future_defaults() {
    let (_tmp, mut host, original) = fixture();
    let mut state = host.store.state().clone();
    let account = state.providers.get_mut("codex").unwrap();
    account.models.extend(["first".into(), "later".into()]);
    for name in ["first", "later"] {
        account.efforts.insert(name.into(), vec!["high".into()]);
    }
    host.store.commit(state).unwrap();
    save_primary(&mut host, "save-first", "codex", "first");
    assert_eq!(
        host.snapshot().agents[0]
            .preferences
            .as_ref()
            .unwrap()
            .model
            .as_deref(),
        Some("test")
    );
    apply(&mut host, &create("first", &original));
    let first = current(&host);
    save_primary(&mut host, "save-later", "codex", "later");
    let state = host.store.state();
    let chat = &state.chats[&first.conversation_id];
    let choice = chat.launch_defaults(&settings::defaults(&host.home).unwrap());
    let (model, effort) = chat
        .agent
        .launch_preferences(chat.launch_account(state).unwrap(), &choice, None)
        .unwrap();
    assert_eq!(model, "first");
    assert_eq!(effort.as_deref(), Some("high"));
    apply(&mut host, &create("second", &first));
    assert_eq!(
        host.snapshot().agents[0].requested_model.as_deref(),
        Some("later")
    );
    assert_eq!(
        host.snapshot_for(MAIN).agents[0]
            .preferences
            .as_ref()
            .unwrap()
            .model
            .as_deref(),
        Some("test")
    );
}

#[test]
fn unavailable_or_stale_future_provider_never_substitutes_another_model_or_account() {
    let (_tmp, mut host, main) = fixture();
    let mut ready = host.store.state().clone();
    let mut account = ready.providers["codex"].clone();
    account.identity = "cli:team".into();
    account.models = vec!["other".into(), "intended".into()];
    account
        .efforts
        .insert("intended".into(), vec!["high".into()]);
    ready.providers.insert("claude".into(), account);
    host.store.commit(ready).unwrap();
    save_primary(&mut host, "future", "claude", "intended");
    let ready = host.store.state().clone();
    let create = create("new", &main);
    for fault in ["disconnected", "account", "model", "effort", "verification"] {
        let mut stale = ready.clone();
        let account = stale.providers.get_mut("claude").unwrap();
        match fault {
            "disconnected" => {
                stale.providers.remove("claude");
            }
            "account" => account.identity = "cli:different".into(),
            "model" => account.models.truncate(1),
            "effort" => account.efforts.clear(),
            _ => account.verification_required = true,
        }
        let cursor = host.store.commit(stale).unwrap();
        assert!(host.handle(&create).is_err(), "{fault}");
        assert_eq!(host.store.cursor(), cursor);
        assert_eq!(current(&host), main);
        assert_eq!(host.store.state().chats.len(), 1);
    }
    host.store.commit(ready).unwrap();
    apply(&mut host, &create);
    let fresh = host.snapshot().agents.remove(0);
    assert_eq!(fresh.provider, "claude");
    assert_eq!(fresh.requested_model.as_deref(), Some("intended"));
    assert!(host.runs.is_empty());
}

#[test]
fn automatic_uses_the_verified_provider_default_and_leaves_the_old_override_alone() {
    let (_tmp, mut host, main) = fixture();
    let mut state = host.store.state().clone();
    state
        .providers
        .get_mut("codex")
        .unwrap()
        .models
        .push("override".into());
    state.chat(&main).unwrap().agent.requested_model = Some("override".into());
    host.store.commit(state).unwrap();
    apply(&mut host, &create("automatic", &main));
    let snapshot = host.snapshot();
    let agent = &snapshot.agents[0];
    assert_eq!(agent.provider, "codex");
    assert_eq!(agent.requested_model, None);
    assert_eq!(
        agent.preferences.as_ref().unwrap().model.as_deref(),
        Some("test")
    );
    assert_eq!(
        host.snapshot_for(MAIN).agents[0].requested_model.as_deref(),
        Some("override")
    );
    assert!(host.runs.is_empty());
}

#[path = "sessions/references.rs"]
mod references;

#[path = "sessions/side_chat.rs"]
mod side_chat;

#[path = "sessions/worker_threads.rs"]
mod worker_threads;
