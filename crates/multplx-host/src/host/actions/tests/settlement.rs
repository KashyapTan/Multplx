use super::reports::complete;
use super::*;

#[test]
fn delivered_results_do_not_repeat_after_verified_parent_reply() {
    let (_tmp, mut host, main) = fixture();
    call(
        &mut host,
        &main,
        "batch",
        "mx_delegate",
        json!({"items":[
            {"id":"first","name":"First","role":"researcher","text":"Collect"},
            {"id":"second","name":"Second","role":"researcher","text":"Collect"}
        ]}),
    );
    complete(&mut host, "first", "A");
    complete(&mut host, "second", "B");
    for id in ["first", "second"] {
        let token = binding(&mut host, &main, &format!("inspect-{id}"), id);
        replay(
            &mut host,
            &main,
            &format!("accept-{id}"),
            "mx_deliver",
            json!({"binding":token,"text":"Accepted"}),
        );
    }
    let mut state = host.store.state().clone();
    assert_eq!(state.chats[MAIN].queue.items().len(), 2);
    let facts = json!(state.tree);
    // A steer is bound to this turn and cannot reappear as queued input
    // when the original provider races with it and reports success.
    let mut steering = state.clone();
    let effect = steering
        .chat(&main)
        .unwrap()
        .apply(
            "steer",
            &Command::Send {
                chat_reference_ids: vec![],
                target: main.clone(),
                mode: BusyMode::Steer,
                text: "One more thing".into(),
                attachments: vec![],
            },
        )
        .unwrap_or_else(|e| panic!("{}", e.1));
    assert!(
        matches!(effect, Some(QueueEffect::Steer { message, .. }) if message.text == "One more thing")
    );
    assert_eq!(
        steering.chats[MAIN].queue.items(),
        state.chats[MAIN].queue.items()
    );
    steering.fixture_exit(&main, Outcome::Completed, true, true);
    assert!(steering.chats[MAIN].queue.items().is_empty());
    assert!(!steering.chats[MAIN].queue.ready());
    for (outcome, answer, confirmed) in [
        (Outcome::Interrupted, true, true),
        (Outcome::Failed, true, true),
        (Outcome::Completed, false, true),
        (Outcome::Completed, true, false),
    ] {
        let mut preserved = state.clone();
        preserved.fixture_exit(&main, outcome, answer, confirmed);
        assert_eq!(
            preserved.chats[MAIN].queue.items(),
            state.chats[MAIN].queue.items()
        );
    }
    let mut restored: State = serde_json::from_slice(&serde_json::to_vec(&state).unwrap()).unwrap();
    restored.fixture_exit(&main, Outcome::Completed, true, true);
    assert_eq!(
        restored.chats[MAIN].queue.items(),
        state.chats[MAIN].queue.items()
    );
    state.fixture_exit(&main, Outcome::Completed, true, true);
    assert_eq!(json!(state.tree)["events"], facts["events"]);
    let restored: State = serde_json::from_slice(&serde_json::to_vec(&state).unwrap()).unwrap();
    assert!(restored.chats[MAIN].queue.items().is_empty());
    assert_eq!(state.chats[MAIN].queue.items().len(), 0);
    assert!(!state.chats[MAIN].queue.ready());
}

#[test]
fn only_exact_answered_results_leave_the_pending_queue() {
    let (_tmp, mut host, main) = fixture();
    call(
        &mut host,
        &main,
        "batch",
        "mx_delegate",
        json!({"items":[
            {"id":"first","name":"First","role":"researcher","text":"Collect"},
            {"id":"second","name":"Second","role":"researcher","text":"Collect"},
            {"id":"other","name":"Other","role":"researcher","text":"Collect"}
        ]}),
    );
    let first = complete(&mut host, "first", "A");
    // Same text as the notice is still a user message.
    let copy = host.store.state().chats[MAIN].queue.items()[0].text.clone();
    host.handle(&Request {
        v: VERSION,
        id: "human".into(),
        command: Command::Send {
            chat_reference_ids: vec![],
            target: main.clone(),
            text: copy,
            attachments: vec![],
            mode: BusyMode::Queue,
        },
    })
    .unwrap_or_else(|e| panic!("{}", e.1));
    let second = complete(&mut host, "second", "B");
    let child = host
        .store
        .state()
        .tree
        .children(&main)
        .unwrap()
        .into_iter()
        .find(|t| t.task_id == "other")
        .unwrap();
    let other = start(&mut host, child);
    for status in ["blocked", "failed"] {
        call(
            &mut host,
            &other,
            status,
            "mx_report_status",
            json!({"status":status,"text":"Need input"}),
        );
    }
    settle(&mut host, &other);
    let read = binding(&mut host, &main, "second", "second");
    call(
        &mut host,
        &main,
        "read",
        "mx_read_evidence",
        json!({"binding":read,"evidence_id":second}),
    );
    let token = binding(&mut host, &main, "first", "first");
    call(
        &mut host,
        &main,
        "accept",
        "mx_deliver",
        json!({"binding":token,"text":"Accepted"}),
    );

    let mut state = host.store.state().clone();
    let before = state.chats[MAIN].queue.items();
    assert_eq!(before.len(), 5);
    let done = state
        .tree
        .facts()
        .find(|f| f.envelope.kind == "done" && f.envelope.artifact.as_deref() == first.as_str())
        .unwrap();
    // The stored hop must match the exact direct parent and its pending notice.
    for key in ["home", "cursor", "disposition"] {
        let mut damaged = json!(state.tree);
        let hop = &mut damaged["events"][&done.envelope.message_id]["hops"][0];
        hop[key] = match key {
            "home" => json!("elsewhere"),
            "cursor" => json!(0),
            _ => json!({"FollowUp": before[2].id.split('@').next().unwrap()}),
        };
        let mut staged = state.clone();
        staged.tree = serde_json::from_value(damaged).unwrap();
        staged.fixture_exit(&main, Outcome::Completed, true, true);
        assert_eq!(staged.chats[MAIN].queue.items(), before);
    }
    let source = state.chats[&done.origin.conversation_id]
        .agent
        .target
        .clone();
    let mut revoked = state.clone();
    revoked
        .tree
        .revoke(&source, first.as_str().unwrap())
        .unwrap();
    revoked.fixture_exit(&main, Outcome::Completed, true, true);
    assert_eq!(revoked.chats[MAIN].queue.items(), before);

    let mut waiting = state.clone();
    waiting
        .tree
        .wait(&main, "wait", &done.envelope.correlation_id, None)
        .unwrap();
    waiting.fixture_exit(&main, Outcome::Completed, true, true);
    assert_eq!(waiting.chats[MAIN].queue.items(), before);
    state.fixture_exit(&main, Outcome::Completed, true, true);
    assert_eq!(state.chats[MAIN].queue.items(), before[1..]);
}
