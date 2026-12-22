use super::*;

fn delegated() -> (TempDir, Host, Target, Target) {
    let (tmp, mut host, main) = fixture();
    call(
        &mut host,
        &main,
        "assign",
        "mx_delegate",
        json!({"items":[{"id":"reader","name":"Reader","role":"researcher","text":"Read"}]}),
    );
    let child = host.store.state().tree.children(&main).unwrap().remove(0);
    (tmp, host, main, child)
}

#[test]
fn pending_work_cannot_request_retirement_but_can_hide_restore_cancel_and_retire() {
    let (_tmp, mut host, main, child) = delegated();
    let args = json!({"conversation_id":child.conversation_id});
    let queue = host.store.state().chats[&child.conversation_id]
        .queue
        .items();
    for action in ["preview", "validate", "invoke"] {
        let unavailable = agent(
            &mut host,
            &main,
            action,
            json!({
                "action":action,"operation":"retire","arguments":args
            }),
        );
        assert_eq!(unavailable["status"], "unavailable");
        assert_eq!(unavailable["pending_queue_count"], 1);
        assert_eq!(
            unavailable["alternatives"],
            json!(["hide_from_graph", "cancel"])
        );
        let reason = unavailable["reason"].as_str().unwrap();
        assert!(reason.contains("1 pending queue item") && reason.contains("hide"));
    }
    assert_eq!(read(&mut host)["pending"], json!([]));
    for (op, hidden) in [("hide_from_graph", true), ("restore_to_graph", false)] {
        approve(&mut host, &main, op, op, args.clone());
        let chat = &host.store.state().chats[&child.conversation_id];
        assert_eq!(chat.agent.graph_hidden, hidden);
        assert_eq!(chat.queue.items(), queue);
        assert!(!chat.agent.archived);
    }
    approve(&mut host, &main, "cancel", "cancel", args.clone());
    let chat = &host.store.state().chats[&child.conversation_id];
    assert!(chat.queue.items().is_empty());
    assert_eq!(chat.agent.messages.last().unwrap().status, "cancelled");
    approve(&mut host, &main, "retire", "retire", args);
    assert!(
        host.store.state().chats[&child.conversation_id]
            .agent
            .archived
    );
    assert_eq!(host.store.state().tree.state(&child).unwrap(), "retired");
    assert_eq!(read(&mut host)["pending"], json!([]));
}

#[test]
fn changed_eligibility_blocks_a_previous_approval_even_with_the_same_target() {
    let (_tmp, mut host, main, child) = delegated();
    let args = json!({"conversation_id":child.conversation_id});
    approve(&mut host, &main, "cancel", "cancel", args.clone());
    let proposal = agent(
        &mut host,
        &main,
        "retire",
        json!({
            "action":"invoke","operation":"retire","arguments":args
        }),
    );
    assert_eq!(proposal["status"], "pending");
    host.handle(&Request {
        v: VERSION,
        id: "archive".into(),
        command: Command::Archive {
            target: child.clone(),
        },
    })
    .unwrap_or_else(|e| panic!("{}", e.1));
    let err = app(
        &mut host,
        "decide",
        json!({"action":"decide","allow":true,"id":proposal["id"]}),
    )
    .unwrap_err();
    assert!(err.contains("archived"), "{err}");
    assert_eq!(host.store.state().tree.state(&child).unwrap(), "cancelled");
}

#[test]
fn hiding_a_running_turn_does_not_interrupt_it_or_release_admission() {
    let (_tmp, mut host, main, child) = delegated();
    let running = start(&mut host, child);
    let before = host.store.state().tree.active();
    let args = json!({"conversation_id":running.conversation_id});
    approve(&mut host, &main, "hide", "hide_from_graph", args.clone());
    let state = host.store.state();
    let chat = &state.chats[&running.conversation_id];
    assert!(chat.agent.graph_hidden);
    assert_eq!(chat.agent.target, running);
    assert_eq!(chat.queue.state(), "busy");
    assert_eq!(state.tree.active(), before);
    let denied = agent(
        &mut host,
        &main,
        "retire",
        json!({"action":"invoke","operation":"retire","arguments":args}),
    );
    assert_eq!(denied["status"], "unavailable");
    assert!(denied["reason"].as_str().unwrap().contains("execution"));
    assert_eq!(read(&mut host)["pending"], json!([]));
    let settled = settle(&mut host, &running);
    assert!(
        host.store.state().chats[&settled.conversation_id]
            .agent
            .graph_hidden
    );
}
