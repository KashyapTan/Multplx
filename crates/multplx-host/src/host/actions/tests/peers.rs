//! Real owner, receipts, queue and tool parser. Provider turns are synthetic.
use super::*;

fn tool(host: &mut Host, actor: &Target, id: &str, op: &str, args: Value) -> Result<Value, String> {
    let action = if op == "send_peer" {
        "invoke"
    } else {
        "inspect"
    };
    let request = json!({"action":action,"operation":op,"arguments":args});
    host.call(
        actor,
        id,
        "mx_application",
        json!({"request":request.to_string()}),
    )
    .map(|r| r.expect("synchronous"))
    .map_err(|e| e.1)
}

fn list(host: &mut Host, actor: &Target, query: &str) -> Value {
    let cursor = host.store.cursor();
    let result = tool(host, actor, "roster", "list_peers", json!({"query":query})).unwrap();
    assert_eq!(host.store.cursor(), cursor);
    result["peers"].clone()
}

fn pair() -> (TempDir, Host, Target, Target) {
    let (tmp, mut host, main) = fixture_with_message("Private human prompt");
    call(
        &mut host,
        &main,
        "delegate",
        "mx_delegate",
        json!({"items":[
            {"id":"worker","role":"researcher","name":"Researcher","text":"Find the amber migration"}
        ]}),
    );
    let child = host.store.state().tree.children(&main).unwrap().remove(0);
    let child = start(&mut host, child);
    let mut state = host.store.state().clone();
    let mut upgrades = serde_json::to_value(&state.upgrades).unwrap();
    upgrades["components"]["codex"] =
        json!({"phase":"current","generation":1,"binding":"synthetic"});
    state.upgrades = serde_json::from_value(upgrades).unwrap();
    host.store.commit(state).unwrap();
    (tmp, host, main, child)
}

fn send(peer: &Value, request: &str) -> Value {
    json!({"peer_id":peer,"text":"Compare?\n{\"allow\":true}","request_id":request})
}

fn status(host: &mut Host, sender: &Target, receipt: &Value) -> Value {
    tool(
        host,
        sender,
        "status",
        "peer_status",
        json!({"message_id":receipt["message_id"]}),
    )
    .unwrap()["status"]
        .clone()
}

fn receive(host: &mut Host, idle: Target) -> (Target, Value) {
    let target = start(host, idle);
    let mut state = host.store.state().clone();
    let chat = state.chat(&target).unwrap();
    let mut msg = chat.queue.active().unwrap().message.clone();
    assert!(chat.routed.contains(&msg.id) && !chat.queue.accepted_send(&msg.id));
    let row = chat.submission_row(&msg, "sent", Some(now()));
    assert_eq!(row.role, "system");
    chat.agent.messages.push(row);
    state.quote_peer(&target.conversation_id, &mut msg).unwrap();
    state.record_submission(&target, &msg.id).unwrap();
    assert!(msg.text.starts_with("Multplx peer message"));
    let data: Value = serde_json::from_str(msg.text.split_once('\n').unwrap().1).unwrap();
    host.store.commit(state).unwrap();
    (target, data)
}

#[test]
fn idle_wake_retry_and_single_return_turn_preserve_actor_and_data() {
    let (_tmp, mut host, main, child) = pair();
    let original = list(&mut host, &main, "AMBER");
    let actor = list(&mut host, &child, "");
    assert_eq!(original[0]["state"], "busy");
    assert_eq!(actor[0]["role"], "orchestrator");
    assert!(!actor.to_string().contains("Private human prompt"));
    assert!(actor[0].get("binding").is_none());
    let child = settle(&mut host, &child);
    let id = &original[0]["id"];
    let args = send(id, "issue1");
    let receipt = tool(&mut host, &main, "1", "send_peer", args.clone()).unwrap();
    assert_eq!(receipt["status"], "queued");
    let cursor = host.store.cursor();
    assert_eq!(
        tool(&mut host, &main, "1", "send_peer", args.clone()).unwrap(),
        receipt
    );
    assert_eq!(host.store.cursor(), cursor);
    assert_eq!(
        tool(&mut host, &main, "2", "send_peer", args.clone()).unwrap(),
        receipt
    );
    let mut changed = args.clone();
    changed["text"] = json!("changed");
    assert!(tool(&mut host, &main, "3", "send_peer", changed).is_err());
    assert_eq!(status(&mut host, &main, &receipt), "queued");
    let queue = &host.snapshot().agents[1].queue;
    assert_eq!(queue.len(), 1);
    assert_eq!(queue[0].routed, Some(true));
    assert_eq!(queue[0].client_message_id, None);
    assert!(queue[0].text.starts_with("From Orchestrator\n"));
    let (child, data) = receive(&mut host, child);
    assert_eq!(status(&mut host, &main, &receipt), "started");
    assert_eq!(data["text"], args["text"]);
    assert_eq!(data["peer_id"], actor[0]["id"]);
    assert_eq!(data["message_id"], receipt["message_id"]);
    assert!(
        tool(
            &mut host,
            &child,
            "private",
            "peer_status",
            json!({"message_id":receipt["message_id"]})
        )
        .is_err()
    );
    let main = settle(&mut host, &main);
    let mut answer = send(&data["peer_id"], "return");
    assert!(tool(&mut host, &child, "echo", "send_peer", answer.clone()).is_err());
    answer["reply_to"] = data["message_id"].clone();
    let saved = tool(&mut host, &child, "answer", "send_peer", answer.clone()).unwrap();
    answer["request_id"] = json!("extra");
    assert!(tool(&mut host, &child, "extra", "send_peer", answer.clone()).is_err());
    let (main, data) = receive(&mut host, main);
    assert_eq!(data["reply_to"], receipt["message_id"]);
    assert_eq!(data["peer_id"], *id);
    assert_eq!(status(&mut host, &child, &saved), "started");
    answer["reply_to"] = saved["message_id"].clone();
    answer["peer_id"] = id.clone();
    assert!(tool(&mut host, &main, "loop", "send_peer", answer).is_err());
    assert!(host.snapshot().questions.is_empty());
}

#[test]
fn two_busy_agents_can_exchange_one_question_and_reply_each() {
    let (_tmp, mut host, main, child) = pair();
    let amber = list(&mut host, &main, "amber")[0]["id"].clone();
    let owner = list(&mut host, &child, "orchestrator")[0]["id"].clone();
    let ask = |host: &mut Host, actor: &Target, recipient: &Value| {
        let args = send(recipient, "question");
        let receipt = tool(host, actor, "ask", "send_peer", args.clone()).unwrap();
        assert_eq!(receipt["status"], "queued");
        assert_eq!(
            tool(host, actor, "retry", "send_peer", args).unwrap(),
            receipt
        );
        receipt["message_id"].clone()
    };
    let to_child = ask(&mut host, &main, &amber);
    let to_main = ask(&mut host, &child, &owner);
    let main = settle(&mut host, &main);
    let child = settle(&mut host, &child);
    let (main, question) = receive(&mut host, main);
    let (child, other) = receive(&mut host, child);
    assert_eq!(question["message_id"], to_main);
    assert_eq!(other["message_id"], to_child);
    for (sender, received) in [(&main, question), (&child, other)] {
        let mut reply = send(&received["peer_id"], "reply");
        reply["reply_to"] = received["message_id"].clone();
        let receipt = tool(&mut host, sender, "answer", "send_peer", reply.clone()).unwrap();
        assert_eq!(receipt["status"], "queued");
        reply["request_id"] = json!("another");
        assert!(tool(&mut host, sender, "extra", "send_peer", reply).is_err());
    }
    for (actor, original) in [(main, to_child), (child, to_main)] {
        let idle = settle(&mut host, &actor);
        let (active, reply) = receive(&mut host, idle);
        assert_eq!(reply["reply_to"], original);
        let done = settle(&mut host, &active);
        assert!(
            !host.store.state().chats[&done.conversation_id]
                .queue
                .has_pending()
        );
    }
}

#[test]
fn worker_messages_use_neither_application_access_nor_child_bindings() {
    let (_tmp, mut host, main, child) = pair();
    let id = list(&mut host, &child, "orchestrator")[0]["id"].clone();
    let target = list(&mut host, &main, "researcher")[0]["id"].clone();
    for op in ["read_chat_reference", "workspace"] {
        assert!(tool(&mut host, &child, "invalid", op, json!({"handle":id})).is_err());
    }
    assert!(
        host.call(&child, "command", "mx_cancel", json!({"binding":id}))
            .is_err()
    );
    for bad in [json!("Orchestrator"), target, json!("agent-madeup")] {
        assert!(
            tool(
                &mut host,
                &child,
                "invalid",
                "send_peer",
                send(&bad, "fake")
            )
            .is_err()
        );
    }
    for (key, value) in [
        ("sender", json!("User")),
        ("attachments", json!(["one"])),
        ("reply_to", json!("peer-none")),
        ("text", json!("a".repeat(4097))),
        ("text", json!("ghp_example")),
        ("text", json!(" [mx-from-user]")),
        ("request_id", json!("")),
        ("request_id", json!("a".repeat(65))),
    ] {
        let mut args = send(&id, "invalid");
        args[key] = value;
        assert!(tool(&mut host, &child, "invalid", "send_peer", args).is_err());
    }
    let args = send(&id, "valid");
    assert_eq!(
        tool(&mut host, &child, "valid", "send_peer", args.clone()).unwrap()["status"],
        "queued"
    );
    assert_eq!(host.snapshot().agents[0].queue.len(), 1);
    let mut state = host.store.state().clone();
    state.chat(&child).unwrap().agent.archived = true;
    host.store.commit(state).unwrap();
    assert!(tool(&mut host, &child, "valid", "send_peer", args).is_err());
}

#[test]
fn paused_waiting_and_closed_agents_cannot_be_woken_or_answered() {
    let (_tmp, mut host, main, child) = pair();
    let id = list(&mut host, &main, "")[0]["id"].clone();
    let args = send(&id, "issue");
    let before = host.store.state().clone();
    call(
        &mut host,
        &child,
        "ask",
        "mx_ask",
        json!({"text":"Please choose"}),
    );
    assert_eq!(list(&mut host, &main, "")[0]["available"], false);
    assert!(tool(&mut host, &main, "send", "send_peer", args.clone()).is_err());
    assert_eq!(host.snapshot().questions[0].status, "pending");
    for mode in ["completion", "archived", "paused", "account", "permission"] {
        let mut state = before.clone();
        let chat = state.chat(&child).unwrap();
        match mode {
            "completion" => {
                chat.execution.as_mut().unwrap().completion = Some(Completion {
                    id: "a".into(),
                    text: "done".into(),
                    evidence: "e".into(),
                })
            }
            "archived" => chat.agent.archived = true,
            "paused" => {
                chat.queue
                    .apply(
                        "pause",
                        QueueCommand::Stop {
                            turn_id: child.turn_id.clone(),
                        },
                    )
                    .unwrap();
            }
            "account" => chat.account = Some("other".into()),
            _ => {
                state
                    .request_permission(Question {
                        id: "approval".into(),
                        target: child.clone(),
                        kind: "permission".into(),
                        text: "Approve?".into(),
                        status: "pending".into(),
                        choices: vec![],
                    })
                    .unwrap();
            }
        }
        host.store.commit(state).unwrap();
        assert!(
            tool(&mut host, &main, "send", "send_peer", args.clone()).is_err(),
            "{mode}"
        );
        assert!(host.store.state().peers.is_empty());
    }
}

#[test]
fn confirmed_rejection_falls_back_once_but_uncertainty_never_replays() {
    use crate::providers::SteerStatus::*;
    let (_tmp, mut host, main, child) = pair();
    let id = list(&mut host, &main, "")[0]["id"].clone();
    let original = host.store.state().clone();
    let receipt = tool(&mut host, &main, "send", "send_peer", send(&id, "first")).unwrap();
    let queued = host.store.state();
    let input = queued.chats[&child.conversation_id]
        .queue
        .pending_messages()
        .next()
        .unwrap()
        .clone();
    // Replace the fake provider's queued transport with the exact saved
    // pre-I/O steer state. Keep the real owner request and message ID.
    let mut staged = queued.clone();
    let mut notes = serde_json::to_value(&staged.peers).unwrap();
    notes.as_object_mut().unwrap().values_mut().next().unwrap()["steer"] = json!(true);
    staged.peers = serde_json::from_value(notes).unwrap();
    let chat = staged.chat(&child).unwrap();
    chat.queue = original.chats[&child.conversation_id].queue.clone();
    chat.agent
        .messages
        .push(chat.submission_row(&input, "steer_pending", Some(now())));
    for (outcome, expected) in [
        (Rejected, "queued"),
        (Unconfirmed, "steer_unconfirmed"),
        (Accepted, "steer_accepted"),
    ] {
        let mut state = staged.clone();
        assert!(state.observe_steer(&child, &input.id, Submitted).unwrap());
        assert!(state.observe_steer(&child, &input.id, outcome).unwrap());
        assert!(!state.observe_steer(&child, &input.id, Rejected).unwrap());
        let chat = state.chat(&child).unwrap();
        assert!(chat.references.is_empty());
        assert_eq!(chat.queue.pending_count(), usize::from(outcome == Rejected));
        host.store.commit(state).unwrap();
        assert_eq!(status(&mut host, &main, &receipt), expected);
        let view = host.snapshot();
        assert_eq!(view.agents[0].messages.last().unwrap().status, expected);
        assert_eq!(
            view.agents[1]
                .messages
                .iter()
                .filter(|m| m.id == input.id)
                .count(),
            usize::from(outcome != Rejected)
        );
    }
    host.store.commit(staged).unwrap();
    let home = host.home.clone();
    drop(host);
    let host = Host::open(&home).unwrap();
    let agent = &host.snapshot().agents[1];
    assert_eq!(agent.messages.last().unwrap().status, "steer_unconfirmed");
    assert!(agent.queue.is_empty());
}

#[test]
fn burst_limits_leave_human_input_and_retries_available() {
    let (_tmp, mut host, main, child) = pair();
    let id = list(&mut host, &main, "")[0]["id"].clone();
    for i in 0..8 {
        let name = format!("note{i}");
        tool(&mut host, &main, &name, "send_peer", send(&id, &name)).unwrap();
    }
    assert!(tool(&mut host, &main, "extra", "send_peer", send(&id, "extra")).is_err());
    tool(&mut host, &main, "retry", "send_peer", send(&id, "note0")).unwrap();
    let mut state = host.store.state().clone();
    let chat = state.chat(&child).unwrap();
    chat.apply(
        "human",
        &Command::Send {
            target: child.clone(),
            text: "Continue".into(),
            mode: BusyMode::Queue,
            attachments: vec![],
            chat_reference_ids: vec![],
        },
    )
    .unwrap_or_else(|e| panic!("{}", e.1));
    assert_eq!(chat.queue.pending_count(), 9);
    assert_eq!(chat.queue.items()[8].text, "Continue");
}

#[test]
fn clean_terminal_can_queue_but_stale_route_expires_before_release() {
    let (_tmp, mut host, main, child) = pair();
    let id = list(&mut host, &main, "")[0]["id"].clone();
    let mut state = host.store.state().clone();
    let chat = state.chat(&child).unwrap();
    let turn = chat.queue.active().unwrap().turn_id.clone();
    chat.queue
        .observe(
            &turn,
            TurnEvent::Terminal {
                outcome: Outcome::Completed,
            },
        )
        .unwrap();
    chat.execution.as_mut().unwrap().terminal = Some(Outcome::Completed);
    host.store.commit(state).unwrap();
    let receipt = tool(&mut host, &main, "send", "send_peer", send(&id, "first")).unwrap();
    let idle = settle(&mut host, &child);
    let mut state = host.store.state().clone();
    assert!(!state.expire_stale_peer(&idle).unwrap());
    state.chat(&idle).unwrap().account = Some("replacement".into());
    assert!(state.expire_stale_peer(&idle).unwrap());
    assert!(!state.chats[&idle.conversation_id].queue.ready());
    host.store.commit(state).unwrap();
    assert_eq!(status(&mut host, &main, &receipt), "cancelled");
}

#[test]
fn peer_urls_are_indexed_once_at_the_sender_through_every_stage() {
    let (_tmp, mut host, main, child) = pair();
    let child = settle(&mut host, &child);
    let id = list(&mut host, &main, "")[0]["id"].clone();
    let mut args = send(&id, "url");
    args["text"] = json!("https://github.com/sample/example/pull/42");
    tool(&mut host, &main, "note", "send_peer", args).unwrap();
    let check = |host: &Host| {
        let snapshot = host.snapshot();
        assert_eq!(snapshot.session_pull_request_count, Some(1));
        let row = &snapshot.session_pull_requests[0];
        assert_eq!(row.conversation_id, main.conversation_id);
        assert!(
            row.message_id
                .as_ref()
                .is_some_and(|id| id.starts_with("peer-out-"))
        );
    };
    check(&host);
    let before = host.store.state().clone();
    let mut reserved = before.clone();
    reserved.chat(&child).unwrap().queue.release().unwrap();
    host.store.commit(reserved).unwrap();
    check(&host);
    host.store.commit(before).unwrap();
    receive(&mut host, child);
    check(&host);
}

#[test]
fn pending_peer_survives_proven_failed_exit_only_with_matching_receipts() {
    use crate::owner::{ExitProof, ProcessProof};
    use sha2::{Digest, Sha256};
    let (_tmp, mut host, main, child) = pair();
    let id = list(&mut host, &child, "orchestrator")[0]["id"].clone();
    tool(&mut host, &child, "peer", "send_peer", send(&id, "first")).unwrap();
    let mut state = host.store.state().clone();
    let chat = state.chat(&main).unwrap();
    let ticket = chat.queue.active().unwrap();
    let turn = ticket.turn_id.clone();
    let target = Target {
        execution_id: format!("run-{:x}", Sha256::digest(turn.as_bytes())),
        ..main.clone()
    };
    let proof = ProcessProof {
        guard_pid: 100,
        child_pid: 101,
        group: 101,
        session: 100,
        launch_id: target.execution_id.clone(),
        guard_lifetime: "guard".into(),
        child_lifetime: "child".into(),
        executable: "/fixture".into(),
    };
    chat.agent
        .messages
        .push(chat.submission_row(&ticket.message, "sent", None));
    chat.agent.target = target.clone();
    chat.execution = Some(provider::Dispatch {
        proof: Some(proof.clone()),
        submitted: true,
        failure: Some("connection lost".into()),
        delivery_failure: Some(recovery::DeliveryFailure::Connection),
        ..Default::default()
    });
    chat.exits.insert(
        target.execution_id.clone(),
        ExitProof {
            process: proof,
            output_closed: true,
            code: Some(1),
            signal: None,
            escalated: false,
        },
    );
    chat.queue
        .observe(
            &turn,
            TurnEvent::Uncertain {
                reason: "connection lost".into(),
            },
        )
        .unwrap();
    state.tree.update_target(&target).unwrap();
    assert!(matches!(
        host.recovery_path(&state, &target),
        Ok(queue::Isolation::ExitedFailure)
    ));
    let mut missing = state.clone();
    missing.peers.clear();
    assert!(host.recovery_path(&missing, &target).is_err());
    state
        .chat(&child)
        .unwrap()
        .agent
        .messages
        .last_mut()
        .unwrap()
        .text
        .push('x');
    assert!(host.recovery_path(&state, &target).is_err());
}

#[test]
fn failed_worker_cancels_pending_peer_and_deleted_followup_never_wakes() {
    let (_tmp, mut host, main, child) = pair();
    let id = list(&mut host, &main, "")[0]["id"].clone();
    let before = host.store.state().clone();
    let receipt = tool(&mut host, &main, "peer", "send_peer", send(&id, "note")).unwrap();
    call(
        &mut host,
        &child,
        "failed",
        "mx_report_status",
        json!({"status":"failed","text":"No result"}),
    );
    assert_eq!(status(&mut host, &main, &receipt), "cancelled");
    assert!(
        !host.store.state().chats[&child.conversation_id]
            .queue
            .has_pending()
    );
    let mut state = before;
    state.chat(&child).unwrap().follow_up = Some((child.clone(), "deleted".into()));
    host.store.commit(state).unwrap();
    assert_eq!(list(&mut host, &main, "")[0]["available"], false);
    assert!(
        list(&mut host, &main, "amber")
            .as_array()
            .unwrap()
            .is_empty()
    );
    assert!(tool(&mut host, &main, "new", "send_peer", send(&id, "second")).is_err());
}

fn direct_thread(host: &mut Host, main: &Target) -> Target {
    host.handle(&Request {
        v: VERSION,
        id: "solo".into(),
        command: Command::CreateWorkerThread {
            choice: None,
            target: main.clone(),
            expected_workspace_session_id: main.conversation_id.clone(),
            project_id: None,
        },
    })
    .unwrap_or_else(|e| panic!("{}", e.1));
    let target = host.store.state().chats["thread-solo"].agent.target.clone();
    assert_eq!(list(host, main, "worker"), json!([]));
    host.handle(&Request {
        v: VERSION,
        id: "first-direct".into(),
        command: Command::Send {
            target: target.clone(),
            text: "Private thread subject".into(),
            mode: BusyMode::Queue,
            attachments: vec![],
            chat_reference_ids: vec![],
        },
    })
    .unwrap_or_else(|e| panic!("{}", e.1));
    // A queued draft can still be held or removed before submission.
    assert_eq!(list(host, main, "worker"), json!([]));
    let actor = start(host, target);
    let mut state = host.store.state().clone();
    state.fixture_exit(&actor, Outcome::Completed, true, true);
    let idle = state.chats["thread-solo"].agent.target.clone();
    assert!(state.tree.item(&idle).unwrap().is_none());
    assert!(state.tree.parent(&idle).unwrap().is_none());
    assert!(state.tree.completion(&idle).unwrap().is_none());
    assert_eq!(state.tree.state(&idle).unwrap(), "idle");
    assert!(state.tree.inbox(&idle, 0).unwrap().is_empty());
    host.store.commit(state).unwrap();
    idle
}

#[test]
fn individual_thread_can_find_and_message_a_peer_without_inventory_or_control() {
    let (_tmp, mut host, main, child) = pair();
    let thread = direct_thread(&mut host, &main);
    host.handle(&Request {
        v: VERSION,
        id: "follow-up".into(),
        command: Command::Send {
            target: thread.clone(),
            text: "Check with the researcher".into(),
            mode: BusyMode::Queue,
            attachments: vec![],
            chat_reference_ids: vec![],
        },
    })
    .unwrap_or_else(|e| panic!("{}", e.1));
    let worker = start(&mut host, thread);
    let view = call(&mut host, &worker, "scope", "mx_inspect", json!({}));
    assert_eq!(view["agents"].as_array().unwrap().len(), 1);
    assert_eq!(view["agents"][0]["task"], worker.task_id);
    assert!(view["agents"][0]["binding"].is_null());

    let roster = list(&mut host, &worker, "Researcher");
    let peer = &roster[0];
    assert_eq!(peer["name"], "Researcher");
    assert!(peer.get("binding").is_none());
    let token = binding(&mut host, &main, "binding", &child.task_id);
    assert!(token.is_string());
    let discover = call(
        &mut host,
        &worker,
        "access",
        "mx_application",
        json!({"request":r#"{"action":"discover"}"#}),
    );
    assert_eq!(discover["permissions"]["scope"], "preferences");
    let before = host.store.cursor();
    assert!(
        host.call(&worker, "cancel", "mx_cancel", json!({"binding":token}))
            .is_err()
    );
    let Err(Fault("invalid_state", reason)) = host.call(
        &worker,
        "inventory",
        "mx_application",
        json!({"request":r#"{"action":"inspect","operation":"agents"}"#}),
    ) else {
        panic!("expected worker inventory denial")
    };
    assert_eq!(host.store.cursor(), before);
    assert!(
        reason.contains("list_peers") && reason.contains("mx_inspect"),
        "{reason}"
    );

    let args = send(&peer["id"], "ask");
    let receipt = tool(&mut host, &worker, "note", "send_peer", args).unwrap();
    assert_eq!(status(&mut host, &worker, &receipt), "queued");
    assert_eq!(
        host.store.state().tree.children(&main).unwrap(),
        vec![child]
    );
}

#[test]
fn individual_thread_accepts_peer_wake_only_after_human_send_without_granting_authority() {
    let (_tmp, mut host, main, child) = pair();
    let thread = direct_thread(&mut host, &main);
    let roster = list(&mut host, &child, "worker");
    let recipient = &roster[0];
    assert_eq!(recipient["name"], "Thread 1");
    assert_eq!(recipient["task"], "Individual thread");
    assert_eq!(recipient["available"], true);
    assert!(!roster.to_string().contains("Private thread subject"));
    assert_eq!(list(&mut host, &main, "worker"), roster);
    let args = send(&recipient["id"], "ask");
    let receipt = tool(&mut host, &child, "question", "send_peer", args.clone()).unwrap();
    assert_eq!(
        tool(&mut host, &child, "retry", "send_peer", args).unwrap(),
        receipt
    );
    let state = host.store.state();
    assert_eq!(state.chats["thread-solo"].queue.items().len(), 1);
    assert_eq!(
        state.tree.next(std::slice::from_ref(&thread), now()),
        Some(thread.clone())
    );
    let (worker, data) = receive(&mut host, thread);
    let view = call(&mut host, &worker, "inspect", "mx_inspect", json!({}));
    assert_eq!(view["agents"].as_array().unwrap().len(), 1);
    assert!(view.get("delegation_defaults").is_some());
    assert!(view.get("task_routes").is_none());
    for operation in ["workspace", "read_chat_reference"] {
        assert!(
            tool(
                &mut host,
                &worker,
                "unauthorized",
                operation,
                json!({"handle":data["peer_id"]})
            )
            .is_err()
        );
    }
    assert!(
        host.call(
            &worker,
            "completion",
            "mx_report_status",
            json!({"status":"progress","text":"Reply"})
        )
        .is_err()
    );
    for (name, args) in [
        (
            "mx_delegate",
            json!({"items":[{"id":"chain","name":"Chain","role":"researcher","text":"Forward"}]}),
        ),
        ("mx_wait", json!({"trigger":"another-turn"})),
        (
            "mx_application",
            json!({"request":r#"{"action":"invoke","operation":"widget_chunk","arguments":{"text":"new code"}}"#}),
        ),
    ] {
        assert!(host.call(&worker, name, name, args).is_err());
    }
    assert!(
        host.store
            .state()
            .tree
            .children(&worker)
            .unwrap()
            .is_empty()
    );
    let mut answer = send(&data["peer_id"], "reply");
    answer["reply_to"] = data["message_id"].clone();
    assert_eq!(
        tool(&mut host, &worker, "answer", "send_peer", answer).unwrap()["status"],
        "queued"
    );
    let worker = settle(&mut host, &worker);
    let state = host.store.state();
    assert!(state.tree.inbox(&worker, 0).unwrap().is_empty());
    assert!(state.chats[MAIN].queue.items().is_empty());
    assert_eq!(state.chats[&child.conversation_id].queue.items().len(), 1);
    assert_eq!(state.tree.children(&main).unwrap(), vec![child]);
}

#[test]
fn individual_question_and_answer_stay_with_the_worker() {
    let (_tmp, mut host, main, _) = pair();
    let thread = direct_thread(&mut host, &main);
    let id = list(&mut host, &main, "worker")[0]["id"].clone();
    tool(
        &mut host,
        &main,
        "question",
        "send_peer",
        send(&id, "request"),
    )
    .unwrap();
    let (worker, _) = receive(&mut host, thread);
    let pending = call(
        &mut host,
        &worker,
        "ask",
        "mx_ask",
        json!({"text":"Which date?"}),
    );
    assert_eq!(pending["answer_route"], "self");
    let idle = settle(&mut host, &worker);
    assert_eq!(list(&mut host, &main, "worker")[0]["available"], false);
    assert_eq!(
        host.snapshot().questions[0].target.conversation_id,
        idle.conversation_id
    );
    assert_eq!(
        call(&mut host, &main, "inspect", "mx_inspect", json!({}))["questions"],
        json!([])
    );
    host.handle(&Request {
        v: VERSION,
        id: "answer".into(),
        command: Command::Answer {
            target: idle.clone(),
            question_id: pending["question_id"].as_str().unwrap().into(),
            text: "Tuesday".into(),
        },
    })
    .unwrap_or_else(|e| panic!("{}", e.1));
    let actor = start(&mut host, idle);
    let mut state = host.store.state().clone();
    let message = state.chats["thread-solo"]
        .queue
        .active()
        .unwrap()
        .message
        .id
        .clone();
    state.record_submission(&actor, &message).unwrap();
    host.store.commit(state).unwrap();
    call(
        &mut host,
        &actor,
        "reply",
        "mx_reply",
        json!({"answer_message_id":message,"text":"Confirmed"}),
    );
    assert_eq!(host.snapshot().questions[0].status, "answered");
    assert!(host.store.state().chats[MAIN].queue.items().is_empty());
}
