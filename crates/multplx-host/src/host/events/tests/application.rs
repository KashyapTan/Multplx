//! Controlled app requests and agent tools exercise the same owner image.
use super::*;
use serde_json::Value;

fn app(host: &Host, id: &str, input: Value) -> Request {
    request(
        id,
        Command::Settings {
            target: host.store.state().chats[MAIN].agent.target.clone(),
            action: SettingsAction::Application {
                request: Box::new(serde_json::from_value(input).unwrap()),
            },
        },
    )
}

fn settings(host: &mut Host) -> Value {
    let command = app(host, "read", json!({"action":"read"}));
    let Reply::Settings { value, .. } = apply(host, &command) else {
        panic!()
    };
    value
}

fn propose(host: &mut Host, actor: &Target, id: &str, input: Value) {
    let mut state = host.store.state().clone();
    let request = crate::application::Request::untrusted(input).unwrap();
    let result = host
        .agent_application(&mut state, actor, id, &request)
        .unwrap();
    assert_eq!(result["status"], "pending", "{result}");
    host.store.commit(state).unwrap();
}

fn decide(host: &mut Host, id: &str, allow: bool) {
    let command = app(
        host,
        &format!("choice-{id}"),
        json!({"action":"decide","id":id,"allow":allow}),
    );
    apply(host, &command);
    let cursor = host.store.cursor();
    apply(host, &command);
    assert_eq!(host.store.cursor(), cursor);
}

#[test]
fn application_review_is_scoped_to_its_subject_and_reuses_one_id_for_resolution() {
    let (tmp, mut host, main, parent, child) = fixture();
    propose(
        &mut host,
        &main,
        "visibility",
        json!({
            "action":"invoke","operation":"hide_from_graph",
            "arguments":{"conversation_id":child.conversation_id}
        }),
    );
    let first = all(&mut host, &main);
    let row = find(&first, "application");
    assert_eq!(first.events[0].timestamp_ms, row.timestamp_ms);
    assert!(
        first
            .events
            .windows(2)
            .all(|pair| pair[0].timestamp_ms >= pair[1].timestamp_ms)
    );
    assert_eq!(row.origin, child);
    assert_eq!(row.target.as_ref(), Some(&main));
    assert_eq!(row.actor_id.as_deref(), Some(MAIN));
    assert_eq!(row.correlation_id.as_deref(), Some("visibility"));
    assert!(row.question_id.is_none());
    let action = row.application_action.as_ref().unwrap();
    assert_eq!(action.target_name.as_deref(), Some("researcher"));
    assert_eq!(action.actor, "Orchestrator");
    assert!(action.validation.is_none() && action.created_at_ms.is_some());
    let mut proposal = settings(&mut host)["pending"][0].clone();
    proposal.as_object_mut().unwrap().remove("arguments");
    assert_eq!(proposal, json!(action));
    assert_eq!(first.counts.approvals, 1);
    assert_eq!(host.snapshot().inbox_counts.as_ref(), Some(&first.counts));
    let approvals = Some(EventCategory::Permission);
    let scoped = page(&mut host, &read(&child, true, approvals, None, 1));
    assert_eq!(scoped.events, vec![row.clone()]);
    assert_eq!(scoped.counts.approvals, 1);
    let unrelated = page(&mut host, &read(&parent, true, approvals, None, 1));
    assert!(unrelated.events.is_empty());
    assert_eq!(unrelated.counts.approvals, 0);
    let query = pinned(read(&main, false, approvals, None, 1), selection(row));
    apply(&mut host, &mark("seen", &main, row, EventMarker::Read));
    assert_eq!(page(&mut host, &query).counts.approvals, 1);
    decide(&mut host, "visibility", true);
    assert!(
        host.store.state().chats[&child.conversation_id]
            .agent
            .graph_hidden
    );
    let resolved = page(&mut host, &query);
    assert_eq!(resolved.counts.approvals, 0);
    let history = find(&resolved, "application");
    assert_eq!(history.id, row.id);
    assert_eq!(history.timestamp_ms, row.timestamp_ms);
    assert_eq!(resolved.selected.as_ref(), Some(history));
    assert!(history.read && history.target.is_none());
    assert_eq!(history.status, "approved");
    let audit = history.application_action.as_ref().unwrap();
    assert_eq!(audit.created_at_ms, action.created_at_ms);
    assert!(audit.decided_at_ms.is_some());
    assert_eq!(settings(&mut host)["pending"], json!([]));
    drop(host);
    let mut host = open(&tmp);
    let current = host.store.state().chats[MAIN].agent.target.clone();
    assert_eq!(find(&all(&mut host, &current), "application"), history);
}

#[test]
fn legacy_queue_survives_restarts_once_without_leaking_arguments_or_inventing_dates() {
    let (tmp, mut host, main, _, child) = fixture();
    propose(
        &mut host,
        &main,
        "server",
        json!({
            "action":"invoke","operation":"add_mcp",
            "arguments":{"server":{"name":"archive","targets":["codex"],"transport":"stdio","command":"/private/never-run"}}
        }),
    );
    propose(
        &mut host,
        &main,
        "skill",
        json!({
            "action":"invoke","operation":"import_skill",
            "arguments":{"path":"/private/example-skill"}
        }),
    );
    let mut legacy = json!(host.store.state());
    for p in legacy["application"]["pending"].as_array_mut().unwrap() {
        p.as_object_mut().unwrap().remove("review");
    }
    let mut state: State = serde_json::from_value(legacy).unwrap();
    state
        .tree
        .report(&child, "progress", "progress", "A new update", None)
        .unwrap();
    host.store.commit(state).unwrap();
    drop(host);
    let mut host = open(&tmp);
    let main = host.store.state().chats[MAIN].agent.target.clone();
    // Untimed legacy approvals sort after dated activity. They are still
    // reachable in the unfiltered feed and through the approvals filter.
    let feed = all(&mut host, &main);
    assert_eq!(feed.events[0].kind, "progress");
    assert_eq!(feed.counts.approvals, 2);
    assert!(feed.events[..3].iter().all(|e| e.timestamp_ms.is_some()));
    let first = page(
        &mut host,
        &read(&main, false, Some(EventCategory::Permission), None, 2),
    );
    assert_eq!(first.events, feed.events[3..]);
    assert_eq!(first.events.len(), 2);
    assert_eq!(first.counts.approvals, 2);
    assert!(
        first
            .events
            .iter()
            .all(|r| r.kind == "application" && r.timestamp_ms.is_none())
    );
    assert!(!json!(first).to_string().contains("/private/"));
    assert!(
        settings(&mut host)["pending"]
            .to_string()
            .contains("/private/never-run")
    );
    drop(host);
    let mut host = open(&tmp);
    let main = host.store.state().chats[MAIN].agent.target.clone();
    let second = page(
        &mut host,
        &read(&main, false, Some(EventCategory::Permission), None, 40),
    );
    assert_eq!(second.events.len(), 2);
    for (old, current) in first.events.iter().zip(&second.events) {
        assert_eq!(old.id, current.id);
        assert_eq!(old.origin, current.origin);
        assert_eq!(current.target.as_ref(), Some(&main));
    }
    decide(&mut host, "server", false);
    decide(&mut host, "skill", false);
    let closed = page(
        &mut host,
        &read(&main, false, Some(EventCategory::Permission), None, 40),
    );
    assert_eq!(closed.counts.approvals, 0);
    assert_eq!(closed.events.len(), 2);
    assert!(
        closed
            .events
            .iter()
            .all(|r| r.status == "denied" && r.target.is_none())
    );
    assert!(!json!(closed).to_string().contains("/private/"));
}

#[test]
fn sensitive_worker_changes_follow_current_validation_and_access_revocation() {
    let (_tmp, mut host, main, _, worker) = fixture();
    let register = app(
        &host,
        "register",
        json!({"action":"register",
        "schema":{"alerts.enabled":{"type":"boolean","sensitive":true,"default":true}},
        "values":{}}),
    );
    apply(&mut host, &register);
    let access = app(
        &host,
        "access",
        json!({"action":"set","revision":1,"values":{"application.worker_access":true}}),
    );
    apply(&mut host, &access);
    propose(
        &mut host,
        &worker,
        "alerts",
        json!({"action":"set","revision":2,"values":{"alerts.enabled":false}}),
    );
    let waiting = all(&mut host, &main);
    let row = find(&waiting, "application");
    assert_eq!(row.origin, worker);
    assert_eq!(row.actor_id.as_ref(), Some(&worker.conversation_id));
    assert!(
        row.application_action
            .as_ref()
            .unwrap()
            .validation
            .is_none()
    );
    let edit = app(
        &host,
        "edited",
        json!({"action":"set","revision":3,"values":{"alerts.enabled":false}}),
    );
    apply(&mut host, &edit);
    let stale = all(&mut host, &main);
    assert!(
        find(&stale, "application")
            .application_action
            .as_ref()
            .unwrap()
            .validation
            .is_some()
    );
    let submit = app(
        &host,
        "late",
        json!({"action":"decide","allow":true,"id":"alerts"}),
    );
    assert!(host.handle(&submit).is_err());
    let disable = app(
        &host,
        "disable",
        json!({"action":"set","revision":4,"values":{"application.worker_access":false}}),
    );
    apply(&mut host, &disable);
    let closed = all(&mut host, &main);
    assert_eq!(closed.counts.approvals, 0);
    let revoked = find(&closed, "application");
    assert_eq!(revoked.id, row.id);
    assert_eq!(revoked.status, "revoked");
    assert!(revoked.target.is_none());
}

#[test]
fn cli_proposal_and_provider_permissions_are_distinct_approval_routes() {
    let (_tmp, mut host, main, _, _) = fixture();
    let access = app(
        &host,
        "access",
        json!({"action":"set","revision":0,"values":{"application.cli_access":true}}),
    );
    apply(&mut host, &access);
    let cli = app(
        &host,
        "request",
        json!({"action":"external",
        "request":{"action":"invoke","operation":"open_settings","arguments":{"section":"graph"}}}),
    );
    apply(&mut host, &cli);
    let mut state = host.store.state().clone();
    let chat = state.chat(&main).unwrap();
    chat.apply(
        "start",
        &Command::Send {
            chat_reference_ids: vec![],
            target: main.clone(),
            text: "Check".into(),
            mode: BusyMode::Queue,
            attachments: vec![],
        },
    )
    .unwrap_or_else(|e| panic!("{}", e.1));
    let Some(QueueEffect::Start { turn_id, .. }) = chat.queue.release().unwrap() else {
        panic!()
    };
    chat.queue
        .observe(
            &turn_id,
            TurnEvent::Started {
                provider_turn_id: "active".into(),
            },
        )
        .unwrap();
    let current = Target {
        turn_id: Some("active".into()),
        session_id: Some("session".into()),
        ..main
    };
    chat.agent.target = current.clone();
    state.tree.update_target(&current).unwrap();
    let question = serde_json::from_value(json!({
        "id":"app:request","text":"Allow?","kind":"permission","target":current,"status":"pending"
    }))
    .unwrap();
    assert!(state.request_permission(question).unwrap());
    host.store.commit(state).unwrap();
    let waiting = all(&mut host, &current);
    assert_eq!(waiting.counts.approvals, 2);
    let request = find(&waiting, "application");
    let provider = find(&waiting, "permission");
    assert_ne!(provider.id, request.id);
    assert!(request.question_id.is_none());
    assert_eq!(request.actor, "cli");
    assert_eq!(request.correlation_id, provider.question_id);
    decide(&mut host, "app:request", true);
    let complete = all(&mut host, &current);
    assert_eq!(find(&complete, "application").status, "handoff");
    assert_eq!(find(&complete, "permission"), provider);
    assert_eq!(complete.counts.approvals + 1, waiting.counts.approvals);
}

#[test]
fn a_changed_lifecycle_binding_can_be_declined_but_never_executed() {
    let (tmp, mut host, main, _, child) = fixture();
    propose(
        &mut host,
        &main,
        "review",
        json!({
            "action":"invoke","operation":"hide_from_graph",
            "arguments":{"conversation_id":child.conversation_id}
        }),
    );
    let before = all(&mut host, &main);
    let row = find(&before, "application");
    assert!(
        row.application_action
            .as_ref()
            .unwrap()
            .validation
            .is_none()
    );
    drop(host);
    let mut host = open(&tmp);
    let current = host.store.state().chats[MAIN].agent.target.clone();
    let restart = all(&mut host, &current);
    let stale = find(&restart, "application");
    assert_eq!(stale.id, row.id);
    assert_eq!(stale.origin, row.origin);
    assert!(
        stale
            .application_action
            .as_ref()
            .unwrap()
            .validation
            .is_some()
    );
    let submit = app(
        &host,
        "late",
        json!({"action":"decide","allow":true,"id":"review"}),
    );
    assert!(host.handle(&submit).is_err());
    assert!(
        !host.store.state().chats[&child.conversation_id]
            .agent
            .graph_hidden
    );
    decide(&mut host, "review", false);
    assert_eq!(all(&mut host, &current).counts.approvals, 0);
}

#[test]
fn board_approval_uses_the_pending_subject_and_clears_on_resolution_or_revision() {
    let (_tmp, mut host, main, parent, child) = fixture();
    propose(
        &mut host,
        &main,
        "review",
        json!({
            "action":"invoke","operation":"hide_from_graph",
            "arguments":{"conversation_id":child.conversation_id}
        }),
    );
    let pending = |snapshot: Snapshot| {
        snapshot
            .agents
            .into_iter()
            .filter_map(|agent| {
                agent
                    .pending_application_approval
                    .unwrap()
                    .then_some(agent.target.conversation_id)
            })
            .collect::<Vec<_>>()
    };
    assert_eq!(
        pending(host.snapshot()),
        std::slice::from_ref(&child.conversation_id)
    );
    let next = sessions::create(&mut host, &main);
    assert!(pending(host.snapshot()).is_empty());
    assert_eq!(
        pending(host.snapshot_for(&child.conversation_id)),
        std::slice::from_ref(&child.conversation_id)
    );
    sessions::restore(&mut host, &next);
    let old = host.store.state().clone();
    let mut revised = old.clone();
    let new = revised
        .tree
        .revise(&parent, &child, "revise", "Recheck")
        .unwrap();
    revised.chat(&child).unwrap().agent.target = new;
    host.store.commit(revised).unwrap();
    assert!(pending(host.snapshot()).is_empty());
    assert_eq!(host.snapshot().inbox_counts.unwrap().approvals, 1);
    host.store.commit(old).unwrap();
    decide(&mut host, "review", false);
    assert!(pending(host.snapshot()).is_empty());
    assert_eq!(host.snapshot().inbox_counts.unwrap().approvals, 0);
}
