use super::*;
use serde_json::Value;

fn search(target: &Target, query: &str, fields: Value) -> Request {
    let mut wire = json!({"v":VERSION, "id":"search", "op":"search_workspace", "target":target, "query":query});
    wire.as_object_mut()
        .unwrap()
        .extend(fields.as_object().unwrap().clone());
    let request = Request::decode(&serde_json::to_vec(&wire).unwrap()).unwrap();
    assert!(!format!("{request:?}").contains(query));
    request
}

fn lookup(host: &mut Host, req: &Request) -> Value {
    let before = host.store.cursor();
    let reply = apply(host, req);
    Frame::new(reply.clone()).encode().unwrap();
    let Reply::Settings { value, .. } = reply else {
        panic!("missing search response")
    };
    assert_eq!(host.store.cursor(), before);
    assert_eq!(value["cursor"], before);
    assert!(host.store.lookup("app:search", req).unwrap().is_none());
    assert!(host.runs.is_empty() && !host.schedule);
    value
}

fn message(id: &str, role: &str, text: &str) -> Message {
    Message {
        id: id.into(),
        role: role.into(),
        text: text.into(),
        timestamp_ms: Some(now()),
        status: "completed".into(),
        attachments: vec!["hidden-attachment".into()],
        images: vec![],
        actual_model: None,
    }
}

fn select(hit: &Value) -> Value {
    json!({"selected":{"id":hit["id"],"conversation_id":hit["conversation_id"],"source_id":hit["source_id"]}})
}

#[test]
fn public_sources_include_archived_children_and_original_decisions_without_exposing_inputs() {
    let (_tmp, mut host, main, parent, child) = fixture();
    let mut state = host.store.state().clone();
    state.chat(&main).unwrap().agent.messages = vec![
        message("initial", "user", "Review launch"),
        message("main-reply", "assistant", "Launch confirmed."),
        message("internal", "system", "Launch hidden-tool-payload"),
        message("op", "user", "\u{2063}MULTPLX_OP:Launch hidden-operation"),
        message("route", "assistant", "[mx-from-other] Launch hidden-route"),
        message(
            "sensitive",
            "assistant",
            "Launch password: hidden-not-for-index",
        ),
        message("hidden", "developer", "Launch hidden-prompt"),
    ];
    state.chat(&parent).unwrap().agent.messages =
        vec![message("sub", "assistant", "Launch options")];
    state.chat(&child).unwrap().agent.messages =
        vec![message("worker", "assistant", "Launch checklist")];
    state.tree.ask(&child, "ticket", "Which launch?").unwrap();
    let answer = state
        .tree
        .answer(&child, "human", "ticket", "Launch the blue one")
        .unwrap();
    state.tree.submitted(&child, &answer.id).unwrap();
    state
        .tree
        .reply(&child, &answer.id, "Launch acknowledged")
        .unwrap();
    state
        .tree
        .report(&parent, "working", "progress", "Launch underway", None)
        .unwrap();
    state
        .history
        .permission(&child, "form", "Launch hidden-provider-form", None)
        .unwrap();
    state.history.decision(&child, "form", true).unwrap();
    state.chat(&child).unwrap().agent.archived = true;
    host.store.commit(state).unwrap();
    let page = lookup(&mut host, &search(&main, "laUNch", json!({})));
    assert!(!page.to_string().contains("hidden-"));
    assert!(!page.to_string().contains("execution_id"));
    let rows = page["rows"].as_array().unwrap();
    for kind in [
        "session", "message", "question", "decision", "reply", "progress",
    ] {
        assert!(rows.iter().any(|row| row["kind"] == kind), "{kind}");
    }
    assert_eq!(rows.iter().filter(|r| r["kind"] == "message").count(), 4);
    assert_eq!(
        rows.iter().find(|r| r["source_id"] == "worker").unwrap()["conversation_id"],
        child.conversation_id
    );
    let decision = rows.iter().find(|r| r["kind"] == "decision").unwrap();
    let original = all(&mut host, &main);
    assert_eq!(
        decision["source_id"],
        original
            .events
            .iter()
            .find(|event| event.kind == "decision" && event.text == "Launch the blue one")
            .unwrap()
            .id
    );
    assert_eq!(decision["speaker"], "You");
    let detail = lookup(&mut host, &search(&main, "laUNch", select(decision)));
    assert_eq!(detail["selected"]["text"], "Launch the blue one");
    assert_eq!(detail["selected"]["target"], json!(child));
    assert_eq!(detail["selected"]["related_text"], "Which launch?");
    let question = rows.iter().find(|r| r["kind"] == "question").unwrap();
    let original_question = lookup(&mut host, &search(&main, "laUNch", select(question)));
    assert_eq!(
        original_question["selected"]["related_text"],
        "Launch the blue one"
    );
    for (query, kind) in [
        ("researcher", "agent"),
        ("Check researcher", "task"),
        ("approved", "permission"),
    ] {
        let page = lookup(&mut host, &search(&main, query, json!({})));
        assert!(
            page["rows"]
                .as_array()
                .unwrap()
                .iter()
                .any(|r| r["kind"] == kind)
        );
    }
    assert_eq!(
        lookup(&mut host, &search(&main, "hidden-", json!({})))["rows"],
        json!([])
    );
    assert_eq!(all(&mut host, &main), original);
}

#[test]
fn beyond_the_session_directory_and_clipped_transcript_only_the_exact_source_opens() {
    let (_tmp, mut host, main, _, child) = fixture();
    let mut state = host.store.state().clone();
    state.chat(&main).unwrap().agent.messages.push(message(
        "name",
        "user",
        "Historical destination",
    ));
    state.chat(&child).unwrap().agent.messages = vec![
        message("desired", "user", "Start [Été].* end"),
        message("padding", "assistant", &"z".repeat(MAX_FRAME_BYTES)),
        message("different", "user", "Start [Été].* end"),
    ];
    let mut last = main.clone();
    for n in 0..66 {
        let mut chat = State::new_main(host.store.lease());
        let id = key("session", &[&n.to_string()]);
        chat.agent.target.conversation_id.clone_from(&id);
        chat.queue = QueueState::new(&id);
        last = chat.agent.target.clone();
        state.tree.add_session(&last, now()).unwrap();
        state.chats.insert(id, chat);
    }
    state.selected_session = Some(last.conversation_id.clone());
    host.store.commit(state).unwrap();
    let snap = host.snapshot();
    assert!(!snap.workspace_sessions.iter().any(|s| s.id == MAIN));
    let query = "[été].*";
    let first = lookup(&mut host, &search(&last, query, json!({"limit":1})));
    let before = first["next_before"].clone();
    assert!(!before.is_null());
    assert_eq!(first["rows"][0]["source_id"], "different");
    let next = search(&last, query, json!({"before":before}));
    let second = lookup(&mut host, &next);
    let hit = &second["rows"][0];
    assert_eq!(hit["session_id"], MAIN);
    assert_eq!(hit["source_id"], "desired");
    assert_eq!(hit["matched"], "[Été].*");
    assert_eq!(hit["session_title"], "Historical destination");
    assert_ne!(hit["id"], first["rows"][0]["id"]);
    assert!(
        host.handle(&search(&last, "different", json!({"before":before})))
            .is_err()
    );
    assert!(host.handle(&search(&last, query, select(hit))).is_err());
    apply(
        &mut host,
        &request(
            "switch",
            Command::SelectWorkspaceSession {
                target: last.clone(),
                expected_workspace_session_id: last.conversation_id.clone(),
                workspace_session_id: MAIN.into(),
            },
        ),
    );
    assert!(host.handle(&next).is_err());
    let snapshot = host.snapshot();
    let agent = snapshot.agents.iter().find(|a| a.target == child).unwrap();
    assert!(agent.history_truncated && !agent.messages.iter().any(|m| m.id == "desired"));
    let pin = search(&main, query, select(hit));
    let detail = lookup(&mut host, &pin);
    assert_eq!(detail["selected"]["text"], "Start [Été].* end");
    assert_eq!(detail["selected"]["hit"], *hit);
    let mut state = host.store.state().clone();
    state.chat(&child).unwrap().agent.messages[0].text.push('!');
    host.store.commit(state).unwrap();
    assert!(host.handle(&pin).is_err());
}

#[test]
fn no_empty_search_or_unscoped_invocation_and_bounded_discovery_even_on_a_miss() {
    let (_tmp, mut host, main, _, child) = fixture();
    let unpinned = json!({"v":VERSION,"op":"search_workspace","id":"invalid","target":main,"query":"hello",
        "selected":{"id":"hit","conversation_id":child.conversation_id}});
    assert!(Request::decode(&serde_json::to_vec(&unpinned).unwrap()).is_err());
    for (target, query, limit) in [
        (&main, "  ", 40),
        (&main, "x", 0),
        (&main, "x", 41),
        (&child, "x", 20),
        (&main, "x\n", 40),
        (&main, &"x".repeat(257), 1),
    ] {
        let wire = json!({"v":VERSION,"op":"search_workspace","id":"invalid","target":target,"query":query,"limit":limit});
        assert!(Request::decode(&serde_json::to_vec(&wire).unwrap()).is_err());
    }
    let mut state = host.store.state().clone();
    let chat = state.chat(&main).unwrap();
    let text = "🕊".repeat(9_000) + "orange" + &"📦".repeat(9_000);
    chat.agent
        .messages
        .push(message("oldest", "assistant", &text));
    for n in 0..5 {
        chat.agent.messages.push(message(
            &format!("filler-{n}"),
            "assistant",
            &"x".repeat(524_288),
        ));
    }
    host.store.commit(state.clone()).unwrap();
    let page = lookup(&mut host, &search(&main, "orange", json!({})));
    assert_eq!(page["rows"], json!([]));
    assert!(page["next_before"].is_string());
    let next = search(&main, "orange", json!({"before":page["next_before"]}));
    let next_page = lookup(&mut host, &next);
    let hit = &next_page["rows"][0];
    assert_eq!(hit["matched"], "orange");
    let detail = lookup(&mut host, &search(&main, "orange", select(hit)));
    assert_eq!(detail["selected"]["truncated"], true);
    assert!(
        detail["selected"]["text"]
            .as_str()
            .unwrap()
            .contains("🕊orange📦")
    );
    host.store.commit(state).unwrap();
    assert_eq!(lookup(&mut host, &next)["rows"], next_page["rows"]);
}

#[test]
fn frozen_approvals_and_results_do_not_read_forms_or_mark_history() {
    let (_tmp, mut host, main, _, child) = fixture();
    let mut state = host.store.state().clone();
    let request = crate::application::Request::untrusted(json!({
        "action":"invoke", "operation":"hide_from_graph",
        "arguments":{"conversation_id":child.conversation_id}
    }))
    .unwrap();
    host.agent_application(&mut state, &main, "hide", &request)
        .unwrap();
    for (id, choice) in [
        ("one", Some(PermissionChoice::Once)),
        ("all", Some(PermissionChoice::Session)),
        ("none", Some(PermissionChoice::Denied)),
        ("pending", None),
    ] {
        state
            .history
            .permission(&child, id, "Unsearchable protected form", None)
            .unwrap();
        if let Some(choice) = choice {
            state.history.record_choice(&child, id, choice).unwrap();
        }
    }
    complete(&mut state, &child);
    host.store.commit(state).unwrap();
    let original = all(&mut host, &main);
    let result = lookup(&mut host, &search(&main, "Ready for review", json!({})));
    let row = &result["rows"][0];
    assert_eq!(row["kind"], "result");
    assert_eq!(row["source_id"], find(&original, "result").id);
    let opened = lookup(&mut host, &search(&main, "Ready for review", select(row)));
    assert!(opened["selected"]["related_text"].is_null());
    let application = lookup(&mut host, &search(&main, "pending", json!({})));
    assert_eq!(application["rows"][0]["kind"], "application");
    for phrase in [
        "approved tool once",
        "approved tool for this session",
        "denied request",
        "permission requested",
    ] {
        let approval = lookup(&mut host, &search(&main, phrase, json!({})));
        assert_eq!(approval["rows"][0]["kind"], "permission");
        assert!(!approval.to_string().contains("Unsearchable"));
    }
    assert_eq!(
        lookup(&mut host, &search(&main, "Unsearchable", json!({})))["rows"],
        json!([])
    );
    assert_eq!(all(&mut host, &main), original);
}

#[test]
fn unsafe_metadata_stays_private_and_an_ambiguous_message_never_becomes_a_destination() {
    let (_tmp, mut host, main, _, child) = fixture();
    let mut state = host.store.state().clone();
    state.chat(&main).unwrap().agent.messages = vec![message(
        "title",
        "user",
        &format!("Internal {} token=concealed", "x".repeat(90)),
    )];
    let agent = &mut state.chat(&child).unwrap().agent;
    agent.name = "Authorization: concealed".into();
    agent.messages = vec![
        message("repeat", "assistant", "Public snippet"),
        message("repeat", "user", "Another row"),
        message("bad id", "user", "Public but unaddressable"),
    ];
    host.store.commit(state).unwrap();
    let page = lookup(&mut host, &search(&main, "Public", json!({})));
    assert_eq!(page["partial"], true);
    assert_eq!(page["rows"][0]["agent_name"], "Agent");
    assert_eq!(page["rows"][0]["session_title"], "Session");
    assert!(!page.to_string().contains("concealed"));
    assert!(
        host.handle(&search(&main, "Public", select(&page["rows"][0])))
            .is_err()
    );
    assert_eq!(
        lookup(&mut host, &search(&main, "Internal", json!({})))["rows"],
        json!([])
    );
}

#[test]
fn previous_assignment_scopes_stay_readable_at_their_own_revision() {
    let (_tmp, mut host, main, parent, child) = fixture();
    let mut state = host.store.state().clone();
    let mut latest = child.clone();
    for (index, text) in ["Research alternative", "Compile proposal"]
        .iter()
        .enumerate()
    {
        let revised = state
            .tree
            .revise(&parent, &latest, &format!("change-{index}"), text)
            .unwrap();
        state.chat(&latest).unwrap().agent.target = revised.clone();
        latest = revised;
    }
    host.store.commit(state).unwrap();
    let mut sources = std::collections::BTreeSet::new();
    for phrase in [
        "Check researcher",
        "Research alternative",
        "Compile proposal",
    ] {
        let page = lookup(&mut host, &search(&main, phrase, json!({})));
        let rows = page["rows"].as_array().unwrap();
        assert_eq!(rows.len(), 1);
        let row = &rows[0];
        assert_eq!(row["kind"], "task");
        assert!(sources.insert(row["source_id"].as_str().unwrap().to_owned()));
        let selected = lookup(&mut host, &search(&main, phrase, select(row)));
        assert_eq!(selected["selected"]["text"], phrase);
        assert_eq!(selected["selected"]["target"], json!(latest));
    }
}

#[test]
fn declined_and_accepted_reports_keep_their_exact_human_dispositions() {
    for accepted in [false, true] {
        let (_tmp, mut host, main, parent, child) = fixture();
        let mut state = host.store.state().clone();
        let evidence = complete(&mut state, &child);
        state
            .tree
            .report(&parent, "failed", "failed", "Closed", None)
            .unwrap();
        let (kind, phrase) = if accepted {
            state.tree.accept_user_result(&child, "accept").unwrap();
            state.ledger.record_user_acceptance(evidence, false);
            ("delivery", "User reviewed and accepted this result.")
        } else {
            state.tree.decline(&child).unwrap();
            (
                "cancellation",
                "User cancelled without accepting the report.",
            )
        };
        host.store.commit(state).unwrap();
        let events = all(&mut host, &main);
        let page = lookup(&mut host, &search(&main, phrase, json!({})));
        let row = &page["rows"][0];
        assert_eq!(row["kind"], kind);
        assert_eq!(row["speaker"], "You");
        assert_eq!(row["source_id"], find(&events, kind).id);
        let selected = lookup(&mut host, &search(&main, phrase, select(row)));
        assert_eq!(selected["selected"]["text"], phrase);
        assert_eq!(all(&mut host, &main), events);
    }
}

#[test]
fn paused_queue_exposes_only_confirmed_composer_sends_and_never_releases_them() {
    let (_tmp, mut host, main, _, _) = fixture();
    let mut state = host.store.state().clone();
    let chat = state.chat(&main).unwrap();
    for (id, key, phrase) in [
        ("first", "command:first", "Earlier conversation"),
        ("second", "command:second", "Held direct followup"),
        ("route", "routed:route", "Held private route"),
        ("unknown", "opaque", "Held unknown provenance"),
    ] {
        chat.queue
            .apply(
                key,
                QueueCommand::Send {
                    message: crate::queue::Message {
                        id: id.into(),
                        text: phrase.into(),
                        attachments: vec![],
                    },
                    mode: crate::queue::Mode::Queue,
                    expected_turn: None,
                },
            )
            .unwrap();
    }
    chat.queue.hold_for_account();
    let queue = chat.queue.clone();
    host.store.commit(state).unwrap();
    let page = lookup(&mut host, &search(&main, "Held", json!({})));
    let rows = page["rows"].as_array().unwrap();
    assert_eq!(rows.len(), 1);
    assert_eq!(rows[0]["source_id"], "second");
    let selected = lookup(&mut host, &search(&main, "Held", select(&rows[0])));
    assert_eq!(selected["selected"]["text"], "Held direct followup");
    assert_eq!(host.store.state().chats[MAIN].queue, queue);
}

#[test]
fn older_history_survives_streaming_appends_and_metadata_changes_without_repeating_hits() {
    let (_tmp, mut host, main, parent, child) = fixture();
    let mut state = host.store.state().clone();
    let chat = state.chat(&child).unwrap();
    for i in 0..76 {
        chat.agent
            .messages
            .push(message(&format!("m-{i}"), "assistant", "Record sample"));
    }
    host.store.commit(state.clone()).unwrap();
    let mut page = lookup(&mut host, &search(&main, "sample", json!({"limit":24})));
    let mut results = Vec::new();
    for round in 0..4 {
        let rows = page["rows"].as_array().unwrap();
        results.extend(
            rows.iter()
                .map(|row| row["source_id"].as_str().unwrap().to_owned()),
        );
        if round == 3 {
            break;
        }
        state.chat(&child).unwrap().agent.messages.push(message(
            &format!("delta-{round}"),
            "assistant",
            "Record sample",
        ));
        state.chat(&parent).unwrap().agent.messages.push(message(
            &format!("elsewhere-{round}"),
            "assistant",
            "Active stream",
        ));
        state
            .tree
            .report(
                &parent,
                &format!("note-{round}"),
                "working",
                "New status",
                None,
            )
            .unwrap();
        host.store.commit(state.clone()).unwrap();
        let token = page["next_before"].as_str().unwrap();
        assert!(!token.contains("sample"));
        assert!(
            host.handle(&search(&main, "different", json!({"before":token})))
                .is_err()
        );
        page = lookup(
            &mut host,
            &search(&main, "sample", json!({"before":token, "limit":24})),
        );
    }
    assert!(page["next_before"].is_null());
    assert_eq!(
        results,
        (0..76).rev().map(|i| format!("m-{i}")).collect::<Vec<_>>()
    );
    let initial = lookup(&mut host, &search(&main, "Check", json!({"limit":1})));
    let next = search(&main, "Check", json!({"before":initial["next_before"]}));
    let prior = lookup(&mut host, &next)["rows"].clone();
    state
        .chat(&parent)
        .unwrap()
        .agent
        .messages
        .push(message("stream", "assistant", "Unrelated"));
    host.store.commit(state).unwrap();
    assert_eq!(lookup(&mut host, &next)["rows"], prior);
}
