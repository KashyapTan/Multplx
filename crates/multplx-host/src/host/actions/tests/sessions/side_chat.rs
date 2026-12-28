//! Exercise owner transactions, durable state and authenticated tools. The
//! surrounding fixture simulates provider start and verified settlement.
use super::*;

fn open(id: &str, target: &Target) -> Request {
    request(
        id,
        Command::StartSideChat {
            target: target.clone(),
            text: "What does that mean?".into(),
        },
    )
}

fn inspect(host: &mut Host, target: &Target, id: &str, expected: &str) {
    let req = request(
        &format!("inspect-{id}"),
        Command::InspectSend {
            target: target.clone(),
            request_id: id.into(),
        },
    );
    assert!(matches!(apply(host,&req), Reply::Receipt{status,..} if status == expected));
}

fn message(id: &str, role: &str, status: &str, text: &str) -> Message {
    Message {
        id: id.into(),
        role: role.into(),
        text: text.into(),
        status: status.into(),
        timestamp_ms: Some(now()),
        actual_model: Some("private-model".into()),
        attachments: vec!["private-file".into()],
        images: vec![],
    }
}

fn read(host: &mut Host, actor: &Target, handle: &str) -> Result<Value, Fault> {
    let cursor = host.store.cursor();
    let request =
        json!({"action":"inspect","operation":"read_chat_reference","arguments":{"handle":handle}});
    let result = host.call(
        actor,
        "read",
        "mx_application",
        json!({"request":request.to_string()}),
    );
    assert_eq!(cursor, host.store.cursor());
    result.map(|reply| reply.unwrap())
}

#[test]
fn atomic_first_send_is_replayable_and_separate_from_its_busy_source() {
    let (tmp, mut host, main) = fixture();
    let original = host.snapshot().agents[0].clone();
    inspect(&mut host, &main, "missing", "not_saved");
    assert!(host.handle(&open("missing", &main)).is_err());
    assert!(host.snapshot().side_chats.is_empty());
    let req = open("ask", &main);
    let accepted = apply(&mut host, &req);
    let cursor = host.store.cursor();
    assert_eq!(accepted, apply(&mut host, &req));
    inspect(&mut host, &main, "ask", "saved");
    assert_eq!(host.store.cursor(), cursor);
    let mut snapshot = host.snapshot();
    assert_eq!(snapshot.agents, vec![original]);
    assert_eq!(snapshot.workspace_sessions.len(), 1);
    assert_eq!(snapshot.side_chats.len(), 1);
    let chat = snapshot.side_chats.remove(0);
    assert_eq!(chat.parent_id.as_deref(), Some(MAIN));
    assert_eq!(chat.role, "side_chat");
    assert_eq!(chat.target.conversation_id, "side-ask");
    assert_eq!(chat.queue[0].client_message_id.as_deref(), Some("ask"));
    assert_eq!(chat.target.home_id, main.home_id);
    assert_ne!(chat.target.lease_id(), main.lease_id());
    assert!(chat.target.turn_id.is_none() && chat.target.session_id.is_none());
    assert!(host.snapshot_for(MAIN).side_chats.is_empty());
    let state = host.store.state();
    assert!(state.tree.parent(&chat.target).unwrap().is_none());
    assert!(state.tree.task(&chat.target).unwrap().is_none());
    assert!(state.tree.children(&main).unwrap().is_empty());
    assert!(state.thread_in_other_session(
        &chat.target,
        "codex",
        main.session_id.as_deref().unwrap()
    ));
    assert_eq!(state.workspace_target(&chat.target).unwrap(), &main);
    assert!(host.handle(&open("nested", &chat.target)).is_err());
    assert!(
        host.handle(&request(
            "hide",
            Command::HideFromGraph {
                target: chat.target.clone()
            }
        ))
        .is_err()
    );
    let active = start(&mut host, chat.target);
    let idle = settle(&mut host, &active);
    assert!(host.store.state().thread_in_other_session(
        &main,
        "codex",
        idle.session_id.as_deref().unwrap()
    ));
    apply(&mut host, &create("next", &main));
    assert!(host.snapshot().side_chats.is_empty());
    let next = current(&host);
    apply(&mut host, &select("back", &next, MAIN));
    assert_eq!(host.snapshot().side_chats[0].target, idle);
    drop(host);
    let mut host = Host::open(&tmp.path().join("workspace")).unwrap();
    apply(&mut host, &request("hello-again", Command::Hello));
    let after = host.snapshot();
    assert_eq!(after.side_chats.len(), 1);
    let reopened = &after.side_chats[0].target;
    assert_ne!(reopened.owner_id, idle.owner_id);
    assert_eq!(reopened.session_id, idle.session_id);
    assert_eq!(reopened.conversation_id, idle.conversation_id);
}

#[test]
fn side_reads_are_live_bounded_and_pinned_to_the_one_source() {
    let (_tmp, mut host, main) = fixture_with_message("First turn");
    let mut state = host.store.state().clone();
    let chat = state.chat(&main).unwrap();
    chat.agent.messages = vec![
        message("request", "user", "sent", "First turn"),
        message("hidden", "system", "completed", "private-tool"),
        message(
            "bad",
            "assistant",
            "completed",
            "password: private-credential",
        ),
        message("private", "user", "completed", "private-routed"),
        message("wrong:delta", "assistant", "sent", "private-other-run"),
        message("old", "assistant", "completed", &"🧪".repeat(12000)),
        message(
            &format!("{}:part", main.execution_id),
            "assistant",
            "sent",
            "Working on tests",
        ),
    ];
    chat.routed.insert("private".into());
    host.store.commit(state).unwrap();
    apply(
        &mut host,
        &request(
            "future",
            Command::Send {
                target: main.clone(),
                text: "private-draft".into(),
                mode: BusyMode::Queue,
                attachments: vec![],
                chat_reference_ids: vec![],
            },
        ),
    );
    apply(&mut host, &open("side", &main));
    let side = host.snapshot().side_chats.remove(0).target;
    let input = host.store.state().side_input(&side, "Question?").unwrap();
    assert!(input.len() < 34 * 1024);
    assert!(input.contains("Working on tests") && input.contains("First turn"));
    assert!(!input.contains("private-"));
    let json: Value = serde_json::from_str(&input).unwrap();
    assert_eq!(json["question"], "Question?");
    assert!(read(&mut host, &side, "source").is_err());
    let actor = start(&mut host, side);
    assert!(read(&mut host, &actor, "another").is_err());
    let mut state = host.store.state().clone();
    state.chat(&main).unwrap().agent.messages.push(message(
        &format!("{}:more", main.execution_id),
        "assistant",
        "sent",
        "Latest progress",
    ));
    host.store.commit(state).unwrap();
    let result = read(&mut host, &actor, "source").unwrap_or_else(|e| panic!("{}", e.1));
    assert!(result["next_before"].is_string());
    assert!(result.to_string().contains("Latest progress"));
    assert!(!result.to_string().contains("private-"));
    let mut state = host.store.state().clone();
    state.chat(&main).unwrap().account = Some("cli:other".into());
    host.store.commit(state).unwrap();
    assert!(read(&mut host, &actor, "source").is_err());
    assert!(host.store.state().side_input(&actor, "again").is_err());
}

#[test]
fn side_worker_has_the_same_permissions_without_a_reporting_route_or_inbox_entry() {
    let (_tmp, mut host, main) = fixture();
    let worker = delegate(&mut host, &main);
    let mut state = host.store.state().clone();
    state.chat(&worker).unwrap().assigned_permission = Some(FileAccess::ReadOnly);
    host.store.commit(state).unwrap();
    let facts = host.store.state().tree.facts().count();
    apply(&mut host, &open("ask", &worker));
    let side = host.snapshot().side_chats.remove(0);
    assert_eq!(side.parent_id.as_ref(), Some(&worker.conversation_id));
    let prefs = side.preferences.unwrap();
    assert!(!prefs.editable);
    assert_eq!(prefs.permission, FileAccess::ReadOnly);
    assert_eq!(prefs.model.as_deref(), Some("test"));
    let actor = start(&mut host, side.target);
    let mut state = host.store.state().clone();
    assert!(state.check_side_work(&worker).is_err());
    let approval = Question {
        id: "permission".into(),
        target: actor.clone(),
        kind: "permission".into(),
        text: "Read this file?".into(),
        status: "pending".into(),
        choices: vec![],
    };
    state.request_permission(approval.clone()).unwrap();
    host.store.commit(state).unwrap();
    let snapshot = host.snapshot();
    assert_eq!(snapshot.side_questions, vec![approval]);
    assert!(snapshot.questions.is_empty());
    assert_eq!(snapshot.inbox_counts.unwrap().approvals, 0);
    assert!(host.snapshot_for(MAIN).side_questions.is_empty());
    assert_eq!(host.store.state().tree.facts().count(), facts);
    assert!(
        host.store
            .state()
            .tree
            .children(&worker)
            .unwrap()
            .is_empty()
    );
}

#[test]
fn reopening_uses_creation_order_and_cannot_bypass_a_permission_reduction() {
    let (_tmp, mut host, main) = fixture();
    apply(&mut host, &open("z", &main));
    apply(&mut host, &open("a", &main));
    let sides = host.snapshot().side_chats;
    assert_eq!(sides[0].target.conversation_id, "side-z");
    assert_eq!(sides[1].target.conversation_id, "side-a");
    let mut state = host.store.state().clone();
    assert!(!sides[0].side_source_unavailable);
    let first = &sides[0].target;
    assert_eq!(state.chats["side-z"].permission(), FileAccess::FullAccess);
    state.chat(&main).unwrap().agent.project_id = Some("delegation-default".into());
    assert!(state.side_source(first).is_ok());
    state.chat(&main).unwrap().assigned_permission = Some(FileAccess::ReadOnly);
    assert!(state.side_source(first).is_err());
    assert!(state.check_submission_workspace(first).is_err());
    host.store.commit(state).unwrap();
    assert!(host.snapshot().side_chats[0].side_source_unavailable);
    assert!(
        host.handle(&request(
            "retry",
            Command::Resume {
                target: first.clone(),
                account: None
            }
        ))
        .is_err()
    );
    apply(&mut host, &open("read-only", &main));
    assert_eq!(
        host.store.state().chats["side-read-only"].permission(),
        FileAccess::ReadOnly
    );
    let mut state = host.store.state().clone();
    state
        .providers
        .get_mut("codex")
        .unwrap()
        .verification_required = true;
    host.store.commit(state).unwrap();
    assert!(host.handle(&open("unverified", &main)).is_err());
    assert!(!host.store.state().chats.contains_key("side-unverified"));
}

#[test]
fn pre_submission_progress_includes_counts_without_input_or_queued_drafts() {
    let (_tmp, mut host, main) = fixture_with_message("Visible first request");
    let mut state = host.store.state().clone();
    let source = state.chat(&main).unwrap();
    source.execution.as_mut().unwrap().submitted = false;
    source.agent.messages.push(message(
        &format!("{}:tool:one", main.execution_id),
        "system",
        "sent",
        "private-command",
    ));
    host.store.commit(state).unwrap();
    apply(
        &mut host,
        &request(
            "next",
            Command::Send {
                target: main.clone(),
                text: "private-draft".into(),
                mode: BusyMode::Queue,
                attachments: vec![],
                chat_reference_ids: vec![],
            },
        ),
    );
    apply(&mut host, &open("question", &main));
    let side = host.snapshot().side_chats.remove(0);
    let input = host
        .store
        .state()
        .side_input(&side.target, "Explain")
        .unwrap();
    assert!(!input.contains("Visible first request"));
    assert!(!input.contains("private-"));
    let context: Value = serde_json::from_str(&input).unwrap();
    assert_eq!(context["current_progress"]["running_steps"], 1);
}

#[test]
fn side_waits_for_checkout_adoption_but_not_for_the_worker_to_finish() {
    let (_tmp, mut host, main) = fixture();
    let worker = delegate(&mut host, &main);
    let active = start(&mut host, worker);
    let mut state = host.store.state().clone();
    let source = state.chat(&active).unwrap();
    source.agent.project_id = Some("project".into());
    source.execution.as_mut().unwrap().prelaunch = true;
    host.store.commit(state).unwrap();
    apply(&mut host, &open("early", &active));
    let mut state = host.store.state().clone();
    let side = state.chats["side-early"].agent.target.clone();
    assert_eq!(state.workspace_target(&side).unwrap(), &active);
    assert!(state.preparing_side_checkout(&side));
    state
        .chat(&active)
        .unwrap()
        .execution
        .as_mut()
        .unwrap()
        .prelaunch = false;
    assert!(!state.preparing_side_checkout(&side));
    assert!(state.chats[&active.conversation_id].execution.is_some());
}
