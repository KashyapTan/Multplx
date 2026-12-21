use super::*;

fn live_prompt(id: &str) -> (TempDir, Host, Target, Target, Target) {
    let (tmp, mut host, _, parent, child) = fixture();
    let mut state = host.store.state().clone();
    let live = Target {
        session_id: Some("thread".into()),
        turn_id: Some("turn".into()),
        ..child.clone()
    };
    let chat = state.chat(&child).unwrap();
    let Some(QueueEffect::Start { turn_id, .. }) = chat.queue.release().unwrap() else {
        panic!()
    };
    chat.queue
        .observe(
            &turn_id,
            TurnEvent::Started {
                provider_turn_id: "turn".into(),
            },
        )
        .unwrap();
    chat.agent.provider = "codex".into();
    chat.agent.target = live.clone();
    state.tree.update_target(&live).unwrap();
    let prompt = serde_json::from_value(json!({
        "id":id,"kind":"permission","target":live,"text":"Choose a team","status":"pending"
    }))
    .unwrap();
    assert!(state.request_permission(prompt).unwrap());
    host.store.commit(state).unwrap();
    (tmp, host, parent, child, live)
}

#[test]
fn codex_live_answer_is_not_chat() {
    let id = "codex-input.fixture.1";
    let (_tmp, mut host, parent, child, live) = live_prompt(id);
    let answer = |key: &str, t: &Target| {
        request(
            key,
            Command::Answer {
                target: t.clone(),
                question_id: id.into(),
                text: "synthetic ephemeral response".into(),
            },
        )
    };
    assert!(host.handle(&answer("parent", &parent)).is_err());
    assert!(host.handle(&answer("stale", &child)).is_err());
    let binary = request(
        "allow",
        Command::Decide {
            target: live.clone(),
            question_id: id.into(),
            allow: true,
        },
    );
    assert!(host.handle(&binary).is_err());
    // This fixture has no live delivery endpoint. An accepted response is
    // consumed once and never added to the conversation or saved history.
    apply(&mut host, &answer("submit", &live));
    assert!(host.handle(&answer("repeat", &live)).is_err());
    let state = host.store.state();
    assert_eq!(
        state.chats[&child.conversation_id].permissions[0].status,
        "saved"
    );
    assert!(
        !serde_json::to_string(state)
            .unwrap()
            .contains("synthetic ephemeral response")
    );
}

fn scope_prompt() -> String {
    format!("codex-input.mcp-scope.{}.1", "a2".repeat(32))
}

fn choice(key: &str, target: &Target, id: &str, answer: Option<&str>) -> Request {
    request(
        key,
        match answer {
            Some(text) => Command::Answer {
                target: target.clone(),
                question_id: id.into(),
                text: text.into(),
            },
            None => Command::Decide {
                target: target.clone(),
                question_id: id.into(),
                allow: false,
            },
        },
    )
}

fn approvals(host: &mut Host) -> EventPage {
    let main = host.store.state().chats[MAIN].agent.target.clone();
    page(
        host,
        &read(&main, false, Some(EventCategory::Permission), None, 40),
    )
}

#[test]
fn codex_scope_choices_survive_filtering_replay_closure_and_restart() {
    let id = scope_prompt();
    for (answer, expected) in [
        (Some("once"), PermissionChoice::Once),
        (Some("session"), PermissionChoice::Session),
        (None, PermissionChoice::Denied),
    ] {
        let (tmp, mut host, _, _, live) = live_prompt(&id);
        let original = approvals(&mut host);
        let prompt = find(&original, "permission");
        assert_eq!(original.counts.approvals, 1);
        assert!(prompt.permission_audit.unwrap().choice.is_none());
        let submit = choice("save", &live, &id, answer);
        apply(&mut host, &submit);
        let cursor = host.store.cursor();
        apply(&mut host, &submit);
        assert_eq!(cursor, host.store.cursor());
        assert!(host.handle(&choice("another", &live, &id, answer)).is_err());
        let saved = approvals(&mut host);
        assert_eq!(saved.counts.approvals, 0);
        let event = find(&saved, "permission");
        assert_eq!(event.id, prompt.id);
        assert!(event.target.is_none() && !event.verified);
        let audit = event.permission_audit.unwrap();
        assert_eq!(audit.choice, Some(expected));
        assert!(audit.decided_at_ms.is_some() && audit.closed_at_ms.is_none());
        let main = host.store.state().chats[MAIN].agent.target.clone();
        let activity = all(&mut host, &main);
        let decision = find(&activity, "decision");
        assert_eq!(decision.permission_audit, Some(audit));
        assert_eq!(decision.correlation_id, event.correlation_id);
        assert_eq!(decision.timestamp_ms, audit.decided_at_ms);
        assert!(decision.text.contains(answer.unwrap_or("decline")));
        let mut state = host.store.state().clone();
        state.history.resolved(&live, &id);
        state.chat(&live).unwrap().permissions.clear();
        host.store.commit(state).unwrap();
        drop(host);
        let mut host = open(&tmp);
        let cursor = host.store.cursor();
        apply(&mut host, &submit);
        assert_eq!(cursor, host.store.cursor());
        let filtered = approvals(&mut host);
        let closed = find(&filtered, "permission");
        assert_eq!(closed.status, "resolved");
        assert_eq!(closed.id, prompt.id);
        let durable = closed.permission_audit.unwrap();
        assert_eq!(durable.choice, Some(expected));
        assert_eq!(durable.decided_at_ms, audit.decided_at_ms);
        assert!(durable.closed_at_ms.is_some());
        assert!(!closed.delivered && !closed.verified);
        let current = host.store.state().chats[MAIN].agent.target.clone();
        assert_eq!(
            find(&all(&mut host, &current), "decision").permission_audit,
            Some(durable)
        );
    }
}

#[test]
fn invalid_scope_is_rejected_without_consuming_or_recording_consent() {
    let id = scope_prompt();
    let (_tmp, mut host, _, _, live) = live_prompt(&id);
    let cursor = host.store.cursor();
    for bad in ["always", "once ", "Session", "ephemeral response"] {
        assert!(host.handle(&choice("bad", &live, &id, Some(bad))).is_err());
    }
    assert_eq!(cursor, host.store.cursor());
    assert_eq!(approvals(&mut host).counts.approvals, 1);
    assert!(
        !json!(host.store.state())
            .to_string()
            .contains("ephemeral response")
    );
    let mut state = host.store.state().clone();
    assert!(state.resolve_permission(&live, &id).unwrap());
    host.store.commit(state).unwrap();
    assert!(
        host.handle(&choice("late", &live, &id, Some("once")))
            .is_err()
    );
    let expired = approvals(&mut host);
    let audit = find(&expired, "permission").permission_audit.unwrap();
    assert!(
        audit.choice.is_none() && audit.decided_at_ms.is_none() && audit.closed_at_ms.is_some()
    );
    let main = host.store.state().chats[MAIN].agent.target.clone();
    assert!(
        all(&mut host, &main)
            .events
            .iter()
            .all(|e| e.kind != "decision")
    );
}

#[test]
fn codex_form_answers_and_invalid_scope_ids_cannot_manufacture_a_tool_grant() {
    let id = "codex-input.fixture.1";
    let (tmp, mut host, _, _, live) = live_prompt(id);
    let submit = choice("answer", &live, id, Some("session"));
    apply(&mut host, &submit);
    drop(host);
    let mut host = open(&tmp);
    apply(&mut host, &submit);
    let rows = approvals(&mut host);
    let form = find(&rows, "permission");
    assert!(form.permission_audit.unwrap().choice.is_none());
    assert_eq!(form.status, "uncertain");
    for invalid in [
        "codex-input.mcp-scope.fake.1".to_owned(),
        format!("{}.2", scope_prompt()),
    ] {
        let (_tmp, mut host, _, _, live) = live_prompt(&invalid);
        let cursor = host.store.cursor();
        assert!(
            host.handle(&choice("bad", &live, &invalid, Some("session")))
                .is_err()
        );
        assert_eq!(host.store.cursor(), cursor);
    }
}

#[test]
fn legacy_binary_choices_keep_their_original_timestamp_and_unknown_scope() {
    let (_tmp, host, main, _, _) = fixture();
    let mut history = host.store.state().history.clone();
    history
        .permission(&main, "legacy", "Continue?", None)
        .unwrap();
    let key = permission_id(&main, "legacy");
    for (flag, expected) in [
        (true, PermissionChoice::Approved),
        (false, PermissionChoice::Denied),
    ] {
        let mut old = json!(history);
        old["permissions"][&key]["choice"] = json!([flag, 42]);
        let restored: History = serde_json::from_value(old).unwrap();
        assert_eq!(restored.permissions[&key].choice, Some((expected, 42)));
    }
}
