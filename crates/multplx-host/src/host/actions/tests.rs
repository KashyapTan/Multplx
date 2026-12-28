//! Exercise the private provider entry point, including its durable receipts.
//! Only the provider's start and verified turn end are synthetic.
use super::*;
use tempfile::TempDir;

fn fixture() -> (TempDir, Host, Target) {
    fixture_with_message("Delegate")
}

fn fixture_with_message(text: &str) -> (TempDir, Host, Target) {
    fixture_in(tempfile::tempdir().unwrap(), text)
}

fn fixture_in(tmp: TempDir, text: &str) -> (TempDir, Host, Target) {
    let mut host = Host::open(&tmp.path().join("workspace")).unwrap();
    let mut state = host.store.state().clone();
    state.providers.insert(
        "codex".into(),
        setup::Account {
            identity: "cli:fixture".into(),
            cli_profile: Some("a".repeat(64)),
            digest: "build".into(),
            models: vec!["test".into()],
            ..Default::default()
        },
    );
    let main = state.chats[MAIN].agent.target.clone();
    host.store.commit(state).unwrap();
    let send = Command::Send {
        chat_reference_ids: vec![],
        target: main.clone(),
        text: text.into(),
        attachments: vec![],
        mode: BusyMode::Queue,
    };
    for (id, command) in [("hello", Command::Hello), ("request", send)] {
        host.handle(&Request {
            v: VERSION,
            id: id.into(),
            command,
        })
        .unwrap_or_else(|err| panic!("{}", err.1));
    }
    let actor = start(&mut host, main);
    (tmp, host, actor)
}

fn start(host: &mut Host, mut target: Target) -> Target {
    let mut state = host.store.state().clone();
    assert!(state.tree.admit(&target, now()).unwrap());
    let chat = state.chat(&target).unwrap();
    let Some(QueueEffect::Start { turn_id, .. }) = chat.queue.release().unwrap() else {
        panic!()
    };
    let provider_turn_id = format!("turn-{turn_id}");
    chat.queue
        .observe(
            &turn_id,
            TurnEvent::Started {
                provider_turn_id: provider_turn_id.clone(),
            },
        )
        .unwrap();
    target.turn_id = Some(provider_turn_id);
    target.session_id = Some(format!("session-{}", target.task_id));
    target.execution_id = format!("execution-{turn_id}");
    chat.agent.target = target.clone();
    chat.execution = Some(provider::Dispatch {
        submitted: true,
        ..Default::default()
    });
    state.tree.update_target(&target).unwrap();
    host.store.commit(state).unwrap();
    target
}

fn settle(host: &mut Host, actor: &Target) -> Target {
    settle_with_outcome(host, actor, Outcome::Completed)
}

fn settle_with_outcome(host: &mut Host, actor: &Target, outcome: Outcome) -> Target {
    let mut state = host.store.state().clone();
    let chat = state.chat(actor).unwrap();
    let turn = chat.queue.active().unwrap().turn_id.clone();
    chat.queue
        .observe(&turn, TurnEvent::Terminal { outcome })
        .unwrap();
    chat.queue
        .observe(
            &turn,
            TurnEvent::Verified {
                provider_turn_id: actor.turn_id.clone().unwrap(),
                outcome,
            },
        )
        .unwrap();
    if let Some(report) = chat.execution.take().unwrap().completion {
        state
            .settle_completion(actor, report, outcome == Outcome::Completed)
            .unwrap();
    }
    let idle = Target {
        turn_id: None,
        ..actor.clone()
    };
    state.chat(actor).unwrap().agent.target = idle.clone();
    state.tree.release(actor).unwrap();
    state.tree.update_target(&idle).unwrap();
    host.store.commit(state).unwrap();
    idle
}

fn call(host: &mut Host, actor: &Target, id: &str, tool: &str, args: Value) -> Value {
    host.call(actor, id, tool, args)
        .unwrap_or_else(|e| panic!("{tool}: {}", e.1))
        .expect("synchronous action")
}

fn replay(host: &mut Host, actor: &Target, id: &str, tool: &str, args: Value) -> Value {
    let saved = call(host, actor, id, tool, args.clone());
    let cursor = host.store.cursor();
    assert_eq!(call(host, actor, id, tool, args), saved);
    assert_eq!(host.store.cursor(), cursor);
    saved
}

fn binding(host: &mut Host, actor: &Target, id: &str, task: &str) -> Value {
    let inspect = call(host, actor, id, "mx_inspect", json!({}));
    inspect["agents"]
        .as_array()
        .unwrap()
        .iter()
        .find(|a| a["task"] == task)
        .unwrap()["binding"]
        .clone()
}

#[test]
fn schedule_is_atomic_and_waits_for_current_verified_completion() {
    let (_tmp, mut host, main) = fixture();
    // The second edge closes a cycle after staging all three assignments,
    // their routed briefs and the first dependency.
    let mut args = json!({"items":[
        {"id":"review","name":"Review","role":"reviewer","text":"Review results","priority":32,"depends_on":["read"]},
        {"id":"read","name":"Read","role":"researcher","text":"Read inputs","priority":8,"depends_on":["review"]},
        {"id":"other","name":"Other","role":"researcher","text":"Separate work","priority":-4}
    ]});
    let cursor = host.store.cursor();
    assert!(
        matches!(host.call(&main, "batch", "mx_delegate", args.clone()),
        Err(Fault(_, reason)) if reason.contains("cycle"))
    );
    assert_eq!(host.store.cursor(), cursor);
    assert!(host.store.state().tree.children(&main).unwrap().is_empty());

    args["items"][1]["depends_on"] = json!([]);
    let receipt = replay(&mut host, &main, "batch", "mx_delegate", args);
    assert_eq!(receipt["tasks"], json!(["review", "read", "other"]));
    assert!(
        receipt["clarifications"]
            .as_str()
            .unwrap()
            .contains("Do not open a second question")
    );
    let state = host.store.state();
    let children = state.tree.children(&main).unwrap();
    assert_eq!(children.len(), 3);
    for child in &children {
        assert_eq!(state.chats[&child.conversation_id].queue.items().len(), 1);
    }
    let child = |task: &str| children.iter().find(|t| t.task_id == task).unwrap().clone();
    let review = child("review");
    let read = child("read");
    assert_eq!(
        state.tree.dependencies(&review).unwrap(),
        std::slice::from_ref(&read)
    );
    assert_eq!(state.tree.next(&children, now()), Some(read.clone()));
    assert!(!state.tree.clone().admit(&review, now()).unwrap());

    let reader = start(&mut host, read);
    let evidence = call(
        &mut host,
        &reader,
        "evidence",
        "mx_record_evidence",
        json!({"summary":"Inputs checked","artifact":"Two sources agree."}),
    );
    let saved = call(
        &mut host,
        &reader,
        "report",
        "mx_report_status",
        json!({"status":"done","text":"Ready","evidence_id":evidence["evidence_id"]}),
    );
    assert_eq!(saved["status"], "saved");
    let state = host.store.state();
    assert_eq!(state.tree.state(&review).unwrap(), "blocked");
    assert!(
        state
            .ledger
            .verify_dependencies(&state.tree, &state.projects, &review)
            .is_err()
    );
    assert!(
        state
            .ledger
            .dependency_instructions(&state.tree, &state.projects, &review, None)
            .is_err()
    );

    settle(&mut host, &reader);
    let state = host.store.state();
    state
        .ledger
        .verify_dependencies(&state.tree, &state.projects, &review)
        .unwrap();
    assert_eq!(
        state.tree.next(&[child("other"), review.clone()], now()),
        Some(review.clone())
    );

    // A revision must not silently redirect the edge to different work.
    let read = binding(&mut host, &main, "inspect", "read");
    call(
        &mut host,
        &main,
        "revise",
        "mx_revise",
        json!({"binding":read,"text":"Check a third source"}),
    );
    let state = host.store.state();
    assert_eq!(state.tree.state(&review).unwrap(), "blocked");
    assert!(state.tree.dependencies(&review).is_err());
    assert!(
        state
            .ledger
            .verify_dependencies(&state.tree, &state.projects, &review)
            .is_err()
    );
    assert!(
        state
            .ledger
            .dependency_instructions(&state.tree, &state.projects, &review, None)
            .is_err()
    );
}

#[test]
fn revision_and_follow_up_require_the_current_direct_parent_and_are_saved_once() {
    let (_tmp, mut host, main) = fixture();
    call(
        &mut host,
        &main,
        "delegate",
        "mx_delegate",
        json!({"items":[
            {"id":"scope","name":"Scope","role":"coordinator","text":"Coordinate sources"}
        ]}),
    );
    let scope = host.store.state().tree.children(&main).unwrap().remove(0);
    let parent = start(&mut host, scope);
    call(
        &mut host,
        &parent,
        "delegate",
        "mx_delegate",
        json!({"items":[
            {"id":"leaf","name":"Leaf","role":"researcher","text":"Check source"}
        ]}),
    );
    let leaf = host.store.state().tree.children(&parent).unwrap().remove(0);
    let worker = start(&mut host, leaf);
    let original = settle(&mut host, &worker);
    assert!(binding(&mut host, &main, "inspect", "leaf").is_null());
    let old = binding(&mut host, &parent, "inspect", "leaf");
    let revision = json!({"binding":old,"text":"Check both sources"});
    let cursor = host.store.cursor();
    for tool in ["mx_revise", "mx_send"] {
        assert!(
            host.call(&main, "wrong-parent", tool, revision.clone())
                .is_err()
        );
    }
    assert_eq!(host.store.cursor(), cursor);
    assert_eq!(
        replay(&mut host, &parent, "change", "mx_revise", revision.clone()),
        json!({"status":"saved"})
    );
    let revised = Target {
        revision: original.revision + 1,
        ..original.clone()
    };
    let state = host.store.state();
    assert_eq!(
        state.tree.children(&parent).unwrap(),
        std::slice::from_ref(&revised)
    );
    assert_eq!(
        state.tree.item(&revised).unwrap().unwrap().text,
        "Check both sources"
    );
    let cursor = host.store.cursor();
    let old_draft = Request {
        v: VERSION,
        id: "old-draft".into(),
        command: Command::Send {
            chat_reference_ids: vec![],
            target: original,
            text: "From the old brief".into(),
            attachments: vec![],
            mode: BusyMode::Queue,
        },
    };
    assert!(matches!(
        host.handle(&old_draft),
        Err(Fault("stale_target", _))
    ));

    let stale = Target {
        owner_id: "previous-owner".into(),
        ..parent.clone()
    };
    // Matching the old receipt key cannot bypass current ownership.
    assert!(matches!(
        host.call(&stale, "change", "mx_revise", revision.clone()),
        Err(Fault("stale_target", _))
    ));
    assert!(host.call(&parent, "follow", "mx_send", revision).is_err());
    assert_eq!(host.store.cursor(), cursor);
    let current = binding(&mut host, &parent, "refresh", "leaf");
    assert_ne!(old, current);
    let follow = json!({"binding":current,"text":"Include dates"});
    assert_eq!(
        replay(&mut host, &parent, "follow", "mx_send", follow),
        json!({"status":"saved"})
    );
    assert!(matches!(
        host.call(
            &parent,
            "follow",
            "mx_send",
            json!({"binding":current,"text":"Other"})
        ),
        Err(Fault("conflict", _))
    ));
    let state = host.store.state();
    let queue = state.chats[&revised.conversation_id].queue.items();
    assert_eq!(
        queue.iter().map(|m| m.text.as_str()).collect::<Vec<_>>(),
        ["Check both sources", "Include dates"]
    );
    for actor in [main, parent] {
        assert!(state.chats[&actor.conversation_id].queue.items().is_empty());
    }
}

#[test]
fn choices_survive_restart_and_route_one_custom_answer_to_the_asking_assignment() {
    let (_tmp, mut host, main) = fixture();
    call(
        &mut host,
        &main,
        "delegate",
        "mx_delegate",
        json!({"items":[
            {"id":"reader","name":"Reader","role":"researcher","text":"Check dates"}
        ]}),
    );
    let leaf = host.store.state().tree.children(&main).unwrap().remove(0);
    let worker = start(&mut host, leaf);
    let args = json!({"text":"Which date?","choices":["Monday","Tuesday"]});
    let receipt = replay(&mut host, &worker, "ask", "mx_ask", args);
    assert_eq!(receipt["status"], "pending");
    assert_eq!(receipt["answer_route"], "self");
    let waiting = call(&mut host, &main, "inspect", "mx_inspect", json!({}));
    let question = &waiting["questions"][0];
    assert_eq!(question["id"], receipt["question_id"]);
    assert_eq!(question["task"], worker.task_id);
    assert_eq!(question["answer_route"], "descendant");
    assert_eq!(host.snapshot().questions.len(), 1);
    assert!(matches!(
        host.call(
            &worker,
            "ask",
            "mx_ask",
            json!({"text":"Which date?","choices":["Sunday","Tuesday"]})
        ),
        Err(Fault("conflict", _))
    ));
    let mut tree = host.store.state().tree.clone();
    let id = receipt["question_id"].as_str().unwrap();
    assert!(tree.ask(&worker, id, "Which date?").is_err());
    let old = settle(&mut host, &worker);
    settle(&mut host, &main);
    let home = host.home.clone();
    drop(host);

    let mut host = Host::open(&home).unwrap();
    let request = |name: &str, command| Request {
        v: VERSION,
        id: name.into(),
        command,
    };
    let Ok(Reply::Snapshot { snapshot, .. }) = host.handle(&request("reconnect", Command::Hello))
    else {
        panic!()
    };
    let [question] = snapshot.questions.as_slice() else {
        panic!()
    };
    assert_eq!(question.id, id);
    assert_eq!(question.choices, ["Monday", "Tuesday"]);
    assert_ne!(question.target.owner_id, old.owner_id);
    assert_eq!(question.target.conversation_id, old.conversation_id);
    let answer = |target: Target, text: &str| Command::Answer {
        target,
        question_id: id.into(),
        text: text.into(),
    };
    let root = host.store.state().chats[MAIN].agent.target.clone();
    for target in [old, root] {
        assert!(
            host.handle(&request("stale", answer(target, "Monday")))
                .is_err()
        );
    }
    let response = request(
        "custom",
        answer(question.target.clone(), "Wednesday instead"),
    );
    let saved = host.handle(&response).unwrap_or_else(|e| panic!("{}", e.1));
    assert_eq!(host.handle(&response).ok(), Some(saved));
    assert!(
        host.handle(&request(
            "second",
            answer(question.target.clone(), "Tuesday")
        ))
        .is_err()
    );
    let state = host.store.state();
    assert_eq!(state.tree.questions()[0].status, "saved");
    assert!(state.chats[MAIN].queue.items().is_empty());
    let chat = &state.chats[&question.target.conversation_id];
    assert!(chat.permissions.is_empty());
    let pending = chat.queue.items();
    assert_eq!(pending.len(), 1);
    assert!(pending[0].text.ends_with("Wednesday instead"));
    let responder = start(&mut host, question.target.clone());
    let message = host.store.state().chats[&responder.conversation_id]
        .queue
        .active()
        .unwrap()
        .message
        .id
        .clone();
    assert_ne!(id, message);
    let mut state = host.store.state().clone();
    state.tree.submitted(&responder, &message).unwrap();
    host.store.commit(state).unwrap();
    assert_eq!(host.snapshot().questions[0].status, "sent");
    assert!(
        host.call(
            &responder,
            "wrong",
            "mx_reply",
            json!({"answer_message_id":id,"text":"Received"})
        )
        .is_err()
    );
    replay(
        &mut host,
        &responder,
        "reply",
        "mx_reply",
        json!({"answer_message_id":message,"text":"Received"}),
    );
    let resolved = &host.snapshot().questions[0];
    assert_eq!(resolved.status, "answered");
    assert_eq!(resolved.choices, question.choices);
    assert!(!host.store.state().tree.delivered(&responder).unwrap());
    assert!(host.runs.is_empty());
}

#[test]
fn recent_outcomes_are_explicit_only_and_never_promote_unsettled_evidence() {
    let (_tmp, mut host, main) = fixture();
    let original = call(&mut host, &main, "empty", "mx_inspect", json!({}));
    assert!(original.get("recent_outcomes").is_none());
    call(
        &mut host,
        &main,
        "child",
        "mx_delegate",
        json!({"items":[{"id":"read","name":"Research","role":"researcher","text":"Check a fixture"}]}),
    );
    let child = host.store.state().tree.children(&main).unwrap().remove(0);
    let actor = start(&mut host, child);
    let proof = call(
        &mut host,
        &actor,
        "record",
        "mx_record_evidence",
        json!({"summary":"Private summary", "artifact":"Private report"}),
    );
    let state = host.store.state();
    let boot =
        tools::instructions(&host.snapshot(), &main, &state.tree.brief(&main).unwrap()).unwrap();
    assert!(!boot.contains("recent_outcomes"));
    let before = serde_json::to_vec(state).unwrap();
    let view = replay(&mut host, &main, "read-outcomes", "mx_inspect", json!({}));
    let extra = &view["recent_outcomes"];
    assert!(!extra.to_string().contains("Private"));
    let result = &extra["latest_evidence_newest_first"][0];
    assert_eq!(result["evidence_id"], proof["evidence_id"]);
    assert_eq!(result["status"], "recorded_without_confirmed_completion");
    assert_eq!(
        view["agents"][result["agent_index"].as_u64().unwrap() as usize]["task"],
        "read"
    );
    assert_eq!(serde_json::to_vec(host.store.state()).unwrap(), before);
    call(
        &mut host,
        &actor,
        "proposal",
        "mx_report_status",
        json!({"status":"done","text":"Finished","evidence_id":proof["evidence_id"]}),
    );
    let pending = call(&mut host, &main, "saved", "mx_inspect", json!({}));
    assert_eq!(extra, &pending["recent_outcomes"]);
    let mut state = host.store.state().clone();
    state
        .route(
            &actor,
            queue::Message {
                id: "queued".into(),
                text: "Status?".into(),
                attachments: vec![],
            },
        )
        .unwrap();
    host.store.commit(state).unwrap();
    settle(&mut host, &actor);
    let open = call(&mut host, &main, "still-open", "mx_inspect", json!({}));
    assert_eq!(extra, &open["recent_outcomes"]);
    assert!(host.store.state().chats[MAIN].queue.items().is_empty());
}

#[path = "tests/images.rs"]
mod images;
#[path = "tests/reports.rs"]
mod reports;
#[path = "tests/review.rs"]
mod review;
#[path = "review_tests.rs"]
mod review_tests;
#[path = "tests/routing.rs"]
mod routing;

#[path = "tests/peers.rs"]
mod peers;

#[path = "tests/model_choices.rs"]
mod model_choices;

#[test]
fn nested_sibling_decisions_survive_restart_without_crossing_queues_or_replies() {
    let (_tmp, mut host, main) = fixture();
    call(
        &mut host,
        &main,
        "delegate",
        "mx_delegate",
        json!({"items":[{"id":"scope","name":"Scope","role":"coordinator","text":"Coordinate dates"}]}),
    );
    let scope = host.store.state().tree.children(&main).unwrap().remove(0);
    let parent = start(&mut host, scope);
    call(
        &mut host,
        &parent,
        "delegate",
        "mx_delegate",
        json!({"items":[
            {"id":"east","name":"East","role":"researcher","text":"Check east dates"},
            {"id":"west","name":"West","role":"researcher","text":"Check west dates"}
        ]}),
    );
    let children = host.store.state().tree.children(&parent).unwrap();
    settle(&mut host, &parent);
    settle(&mut host, &main);
    // Both provider sessions reuse the same tool call ID, wording and choices.
    let [first, second] = [0, 1].map(|i| {
        let actor = start(&mut host, children[i].clone());
        let receipt = replay(
            &mut host,
            &actor,
            "ask",
            "mx_ask",
            json!({"text":"Which day?","choices":["Monday","Tuesday"]}),
        );
        (
            settle(&mut host, &actor),
            receipt["question_id"].as_str().unwrap().to_owned(),
        )
    });
    assert_ne!(first.1, second.1);
    let request = |id: &str, command| Request {
        v: VERSION,
        id: id.into(),
        command,
    };
    let answer = |target: &Target, id: &str, text: &str| {
        request(
            text,
            Command::Answer {
                target: target.clone(),
                question_id: id.into(),
                text: text.into(),
            },
        )
    };
    let cursor = host.store.cursor();
    assert!(
        host.handle(&answer(&first.0, &second.1, "crossed"))
            .is_err()
    );
    assert_eq!(host.store.cursor(), cursor);
    let answers = [
        answer(&second.0, &second.1, "Tuesday"),
        answer(&first.0, &first.1, "Wednesday"),
    ];
    let receipts = answers
        .each_ref()
        .map(|req| host.handle(req).unwrap_or_else(|e| panic!("{}", e.1)));
    let home = host.home.clone();
    drop(host);
    let mut host = Host::open(&home).unwrap();
    host.handle(&request("reconnect", Command::Hello))
        .unwrap_or_else(|e| panic!("{}", e.1));
    let cursor = host.store.cursor();
    for (req, receipt) in answers.iter().zip(receipts) {
        assert_eq!(host.handle(req).ok(), Some(receipt));
    }
    assert_eq!(host.store.cursor(), cursor);
    let state = host.store.state();
    for target in [&main, &parent] {
        assert!(
            state.chats[&target.conversation_id]
                .queue
                .items()
                .is_empty()
        );
    }
    let responders = [(&first, "Wednesday"), (&second, "Tuesday")].map(|((old, id), text)| {
        let chat = &host.store.state().chats[&old.conversation_id];
        assert!(chat.queue.paused());
        let queue = chat.queue.items();
        assert_eq!(queue.len(), 1);
        assert!(queue[0].text.contains(id) && queue[0].text.ends_with(text));
        let target = chat.agent.target.clone();
        let resume = request(
            &format!("resume-{text}"),
            Command::Resume {
                target: target.clone(),
                account: None,
            },
        );
        host.handle(&resume).unwrap_or_else(|e| panic!("{}", e.1));
        let actor = start(&mut host, target);
        let mut state = host.store.state().clone();
        let active = state.chats[&actor.conversation_id].queue.active().unwrap();
        assert_eq!(active.message.text, queue[0].text);
        let message = active.message.id.clone();
        state.tree.submitted(&actor, &message).unwrap();
        host.store.commit(state).unwrap();
        (actor, message)
    });
    for (i, (actor, message)) in responders.iter().enumerate() {
        let cursor = host.store.cursor();
        assert!(
            host.call(
                actor,
                "wrong",
                "mx_reply",
                json!({"answer_message_id":responders[1 - i].1,"text":"Wrong"})
            )
            .is_err()
        );
        assert_eq!(host.store.cursor(), cursor);
        replay(
            &mut host,
            actor,
            "reply",
            "mx_reply",
            json!({"answer_message_id":message,"text":"Received"}),
        );
        settle(&mut host, actor);
        let questions = host.store.state().tree.questions();
        assert_eq!(questions.len(), 2);
        for q in questions {
            assert_eq!(
                q.status,
                if i == 1 || q.id == first.1 {
                    "answered"
                } else {
                    "sent"
                }
            );
        }
    }
}

#[path = "tests/settlement.rs"]
mod settlement;

#[test]
fn empty_queues_keep_question_recipient_identity_across_same_label_account_changes() {
    let (_tmp, mut host, main) = fixture();
    call(
        &mut host,
        &main,
        "delegate",
        "mx_delegate",
        json!({"items":[
            {"id":"reader","name":"Reader","role":"researcher","text":"Read"}
        ]}),
    );
    let target = host.store.state().tree.children(&main).unwrap().remove(0);
    let child = start(&mut host, target);
    for actor in [&main, &child] {
        call(
            &mut host,
            actor,
            "question",
            "mx_ask",
            json!({"text":"Which date?"}),
        );
    }
    let child = settle(&mut host, &child);
    let main = settle(&mut host, &main);
    let mut state = host.store.state().clone();
    let mut account = state.providers.remove("codex").unwrap();
    account.display = Some("Shared display".into());
    for (identity, verified, expected) in [
        (Some("cli:fixture"), true, true),
        (None, false, false),
        (Some("cli:different-private-id"), true, false),
        (Some("cli:fixture"), false, false),
        (Some("cli:fixture"), true, true),
    ] {
        if let Some(id) = identity {
            account.identity = id.into();
            account.verification_required = !verified;
            state.providers.insert("codex".into(), account.clone());
        } else {
            state.providers.remove("codex");
        }
        host.store.commit(state.clone()).unwrap();
        let snapshot = host.snapshot();
        assert_eq!(snapshot.questions.len(), 2);
        for target in [&main, &child] {
            let agent = snapshot
                .agents
                .iter()
                .find(|a| a.target == *target)
                .unwrap();
            assert!(agent.queue.is_empty());
            assert_eq!(agent.question_account_matches, Some(expected));
            assert!(
                !serde_json::to_string(agent)
                    .unwrap()
                    .contains("different-private-id")
            );
            assert_eq!(
                state.chats[&target.conversation_id]
                    .agent
                    .question_account_matches,
                None
            );
        }
    }
}

#[test]
fn library_receipts_never_replay_a_result_or_repeat_an_uncertain_effect() {
    let (_tmp, mut host, actor) = fixture();
    let args = json!({"id":"a".repeat(64),"tool":"lookup","arguments":"{\"query\":\"private-query\"}","schema_digest":"b".repeat(64)});
    let id = format!("tool:{}", tools::request_id(&actor, "call"));
    let name = "mx_call_mcp";
    let state = host.store.state().clone();
    host.store
        .accept(&id, &(name, &args), state, "library", "")
        .unwrap();
    let cursor = host.store.cursor();
    assert!(matches!(
        host.call(&actor, "call", name, args),
        Err(Fault("duplicate", _))
    ));
    assert!(matches!(
        host.call(&actor, "call", "mx_list_capabilities", json!({})),
        Err(Fault("conflict", _))
    ));
    assert_eq!(host.store.cursor(), cursor);
    assert!(
        !serde_json::to_string(host.store.state())
            .unwrap()
            .contains("private-query")
    );
}

#[path = "tests/application.rs"]
mod application;

#[path = "tests/sessions.rs"]
mod sessions;
