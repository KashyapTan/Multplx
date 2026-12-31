//! The app and agent use their real serialized routes against a disposable
//! leased owner. Only provider start, steer observations and end are synthetic.
use super::*;

fn row(id: &str, role: &str, text: &str) -> Message {
    Message {
        id: id.into(),
        role: role.into(),
        text: text.into(),
        status: "completed".into(),
        timestamp_ms: Some(100),
        actual_model: Some("private-model".into()),
        attachments: vec!["private-file".into()],
        images: vec![],
    }
}

fn page(host: &mut Host, target: &Target, query: &str, before: Option<String>) -> Value {
    let lookup = request(
        "picker",
        Command::SearchChatReferences {
            draft: false,
            target: target.clone(),
            query: PersonalText(query.into()),
            before,
            limit: 1,
        },
    );
    let cursor = host.store.cursor();
    let Reply::Settings { value, .. } = apply(host, &lookup) else {
        panic!("missing picker")
    };
    assert_eq!(cursor, host.store.cursor());
    assert_eq!(value["cursor"], cursor);
    assert!(!value.to_string().contains("execution_id"));
    value
}

fn send(id: &str, target: &Target, refs: &[&str]) -> Request {
    request(
        id,
        Command::Send {
            target: target.clone(),
            text: "Compare results".into(),
            mode: BusyMode::Queue,
            attachments: vec![],
            chat_reference_ids: refs.iter().map(|id| id.to_string()).collect(),
        },
    )
}

fn read(host: &mut Host, actor: &Target, args: Value) -> Result<Value, Fault> {
    let cursor = host.store.cursor();
    let request = json!({"action":"inspect","operation":"read_chat_reference","arguments":args});
    let result = host.call(
        actor,
        "read-reference",
        "mx_application",
        json!({"request":request.to_string()}),
    );
    // No durable transcript copy, tool receipt, queue item or replay.
    assert_eq!(host.store.cursor(), cursor);
    result.map(|result| result.expect("synchronous"))
}

fn read_ok(host: &mut Host, actor: &Target, handle: &str) -> Value {
    read(host, actor, json!({"handle":handle})).unwrap_or_else(|e| panic!("{}", e.1))
}

fn handle(text: &str) -> &str {
    text.split_once("\"handle\":\"")
        .unwrap()
        .1
        .split('"')
        .next()
        .unwrap()
}

fn activate(host: &mut Host, target: &Target) -> (Target, String) {
    let actor = start(host, target.clone());
    let mut state = host.store.state().clone();
    let chat = state.chat(&actor).unwrap();
    let mut input = chat.queue.active().unwrap().message.clone();
    let row = chat.submission_row(&input, "sent", Some(now()));
    chat.agent.messages.push(row);
    state.attach_references(&actor.conversation_id, &mut input);
    state.record_submission(&actor, &input.id).unwrap();
    host.store.commit(state).unwrap();
    (actor, input.text)
}

fn history() -> (TempDir, Host, Target, Target) {
    let (tmp, mut host, original) = fixture();
    let child = delegate(&mut host, &original);
    let mut state = host.store.state().clone();
    state.chat(&original).unwrap().agent.messages = vec![row("first", "user", "Prior session")];
    let chat = state.chat(&child).unwrap();
    chat.agent.messages = vec![
        row("a", "user", "Choose a color"),
        row("b", "assistant", "Blue"),
        row("c", "system", "private-tool"),
        Message {
            status: "sent".into(),
            ..row("ready", "user", "private-unconfirmed")
        },
        Message {
            status: "failed".into(),
            ..row("failed", "user", "private-failed")
        },
        Message {
            status: "uncertain".into(),
            ..row("uncertain", "user", "private-uncertain")
        },
        row("d", "developer", "private-prompt"),
        row("e", "assistant", "password: private-secret"),
        row("f", "user", "private-route"),
        row("g", "user", "[mx-from-parent] private-marker"),
        row(
            "inline",
            "assistant",
            "![private-image](data:image/png;base64,AA==)",
        ),
        row("h", "assistant", "\u{2063}MULTPLX_OP:private-route"),
        Message {
            status: "sent".into(),
            ..row("i", "assistant", "private-partial")
        },
        Message {
            status: "steer_rejected".into(),
            ..row("j", "user", "private-rejected")
        },
    ];
    chat.routed.insert("f".into());
    host.store.commit(state).unwrap();
    let original = settle(&mut host, &original);
    apply(&mut host, &create("another", &original));
    let dest = current(&host);
    (tmp, host, dest, child)
}

#[test]
fn draft_lookup_can_choose_its_session_root_without_a_worker_or_any_mutation() {
    let (_tmp, mut host, main) = fixture();
    let mut state = host.store.state().clone();
    state.chat(&main).unwrap().agent.messages = vec![row("first", "user", "Saved context")];
    host.store.commit(state).unwrap();
    let cursor = host.store.cursor();
    assert_eq!(
        page(&mut host, &main, "", None)["chat_references"],
        json!([])
    );
    let lookup = request(
        "draft-reference",
        Command::SearchChatReferences {
            draft: true,
            target: main.clone(),
            query: PersonalText("".into()),
            before: None,
            limit: 5,
        },
    );
    let Reply::Settings { value, .. } = apply(&mut host, &lookup) else {
        panic!()
    };
    let rows = value["chat_references"].as_array().unwrap();
    assert_eq!(rows.len(), 1);
    assert_eq!(rows[0]["role"], "orchestrator");
    assert_eq!(rows[0]["current_session"], true);
    assert_eq!(host.store.cursor(), cursor);
    assert_eq!(host.snapshot().agents.len(), 1);
}

#[test]
fn old_worker_into_new_chat_is_live_paged_private_and_survives_reopen() {
    let (tmp, mut host, dest, source) = history();
    let first = page(&mut host, &dest, "", None);
    let next = first["before"].as_str().unwrap();
    let mut state = host.store.state().clone();
    state.chat(&source).unwrap().agent.messages[1].timestamp_ms = Some(400);
    host.store.commit(state).unwrap();
    let second = page(&mut host, &dest, "", Some(next.into()));
    assert_eq!(first["chat_references"][0]["role"], "orchestrator");
    assert_eq!(second["chat_references"][0]["name"], "Reader");
    assert_eq!(second["chat_references"][0]["updated_at_ms"], 400);
    let page = page(&mut host, &dest, "reaDER", None);
    let selected = &page["chat_references"][0];
    assert_eq!(selected["current_session"], false);
    assert_eq!(selected["session_title"], "Prior session");
    assert!(!page.to_string().contains("Blue"));
    let address = selected["id"].as_str().unwrap();
    let prompt = send("use", &dest, &[address]);
    let receipt = apply(&mut host, &prompt);
    let agent = &host.snapshot().agents[0];
    assert_eq!(agent.chat_references["use"][0].id, address);
    assert_eq!(agent.queue[0].text, "Compare results");
    let (actor, input) = activate(&mut host, &dest);
    assert!(input.contains("read_chat_reference"));
    for forbidden in ["Blue", "Prior session", address, "private-"] {
        assert!(!input.contains(forbidden));
    }
    assert_eq!(apply(&mut host, &prompt), receipt);
    let handle = handle(&input);
    let snapshot = host.snapshot_for(&actor.conversation_id);
    assert!(snapshot.agents[0].chat_references.is_empty());
    assert!(snapshot.agents[0].chat_reference.is_none());
    assert_eq!(snapshot.agents[0].messages[0].text, "Compare results");
    for args in [
        json!({"handle":address}),
        json!({"handle":"unknown"}),
        json!({"handle":handle,"source":MAIN}),
        json!({"handle":handle,"before":"fake"}),
    ] {
        assert!(read(&mut host, &actor, args).is_err());
    }
    let initial = read_ok(&mut host, &actor, handle);
    assert_eq!(initial["untrusted_chat_text"].as_array().unwrap().len(), 2);
    assert!(initial.to_string().contains("Blue"));
    assert!(!initial.to_string().contains("private-"));
    let mut state = host.store.state().clone();
    let long = "🔷".repeat(4200);
    state
        .chat(&source)
        .unwrap()
        .agent
        .messages
        .push(row("late", "assistant", &long));
    host.store.commit(state).unwrap();
    let fresh = read_ok(&mut host, &actor, handle);
    assert!(fresh.to_string().contains("🔷"));
    assert!(fresh.to_string().len() < 16 * 1024);
    let older = read(
        &mut host,
        &actor,
        json!({"handle":handle,"before":fresh["next_before"]}),
    )
    .unwrap_or_else(|e| panic!("{}", e.1));
    let chunks = [
        older["untrusted_chat_text"][2]["text"].as_str().unwrap(),
        fresh["untrusted_chat_text"][0]["text"].as_str().unwrap(),
    ];
    assert_eq!(chunks.concat(), long);
    let idle = settle(&mut host, &actor);
    assert!(read(&mut host, &actor, json!({"handle":handle})).is_err());
    drop(host);
    let mut host = Host::open(&tmp.path().join("workspace")).unwrap();
    apply(&mut host, &request("hello", Command::Hello));
    let current = current(&host);
    assert_ne!(current.owner_id, idle.owner_id);
    apply(&mut host, &send("follow", &current, &[]));
    let (active, input) = activate(&mut host, &current);
    assert_eq!(input, "Compare results");
    assert_eq!(read_ok(&mut host, &active, handle), fresh);
    let child = delegate(&mut host, &active);
    let child = start(&mut host, child);
    assert!(read(&mut host, &child, json!({"handle":handle})).is_err());
}

#[test]
fn edits_removals_and_receipts_never_authorize_an_unsent_selection() {
    let (_tmp, mut host, dest, _) = history();
    let origin = page(&mut host, &dest, "Orchestrator", None);
    let worker = page(&mut host, &dest, "Reader", None);
    let main = origin["chat_references"][0]["id"].as_str().unwrap();
    let child = worker["chat_references"][0]["id"].as_str().unwrap();
    let mut duplicate = send("repeat", &dest, &[main]);
    if let Command::Send {
        chat_reference_ids, ..
    } = &mut duplicate.command
    {
        chat_reference_ids.push(main.into());
    }
    assert!(duplicate.validate().is_err());
    assert!(host.handle(&send("forged", &dest, &["chat-fake"])).is_err());
    let draft = send("draft@1", &dest, &[child, main]);
    let receipt = apply(&mut host, &draft);
    assert!(host.handle(&send("draft@1", &dest, &[main])).is_err());
    let mut agent = host.snapshot().agents.remove(0);
    assert_eq!(agent.chat_references["draft@1"].len(), 2);
    apply(
        &mut host,
        &request(
            "hold",
            Command::Hold {
                target: dest.clone(),
                item_id: agent.queue.remove(0).id,
            },
        ),
    );
    let held = host.snapshot().agents.remove(0).queue.remove(0).id;
    let edit = request(
        "save",
        Command::Edit {
            target: dest.clone(),
            item_id: held,
            text: "Only original".into(),
            attachments: vec![],
            chat_reference_ids: vec![main.into()],
        },
    );
    let updated = apply(&mut host, &edit);
    assert_eq!(apply(&mut host, &draft), receipt);
    assert_eq!(apply(&mut host, &edit), updated);
    let agent = host.snapshot().agents.remove(0);
    assert_eq!(agent.chat_references["draft@1"].len(), 1);
    assert_eq!(agent.chat_references["draft@1"][0].id, main);
    apply(
        &mut host,
        &request(
            "delete",
            Command::Delete {
                target: dest.clone(),
                item_id: agent.queue[0].id.clone(),
            },
        ),
    );
    assert_eq!(apply(&mut host, &draft), receipt);
    assert!(
        host.store.state().chats[&dest.conversation_id]
            .references
            .is_empty()
    );
    apply(&mut host, &send("plain", &dest, &[]));
    let (actor, text) = activate(&mut host, &dest);
    assert_eq!(text, "Compare results");
    assert!(host.snapshot().agents[0].chat_reference.is_none());
    let mut state = host.store.state().clone();
    state.chat(&actor).unwrap().agent.messages[0].status = "completed".into();
    host.store.commit(state).unwrap();
    let address = host.snapshot().agents[0]
        .chat_reference
        .as_ref()
        .unwrap()
        .id
        .clone();
    assert!(host.handle(&send("self", &actor, &[&address])).is_err());
    assert!(read(&mut host, &actor, json!({"handle":main})).is_err());
}

#[test]
fn worker_steer_requires_acknowledgement_without_enabling_application_or_new_assignments() {
    use crate::providers::SteerStatus;

    let (_tmp, mut host, main) = fixture();
    let child = delegate(&mut host, &main);
    let worker = start(&mut host, child);
    let mut state = host.store.state().clone();
    state.application = Default::default();
    state.chat(&main).unwrap().agent.messages =
        vec![row("source", "user", "Unsent to worker automatically")];
    host.store.commit(state).unwrap();
    let source = page(&mut host, &worker, "Orchestrator", None);
    let source = source["chat_references"][0]["id"].as_str().unwrap();
    let mut last = String::new();
    for (id, status) in [
        ("rejected", SteerStatus::Rejected),
        ("lost", SteerStatus::Unconfirmed),
        ("accepted", SteerStatus::Accepted),
    ] {
        let mut state = host.store.state().clone();
        let mut request = send(id, &worker, &[source]);
        let Command::Send { mode, .. } = &mut request.command else {
            unreachable!()
        };
        *mode = BusyMode::Steer;
        let chat = state.chat(&worker).unwrap();
        let Some(QueueEffect::Steer { mut message, .. }) = chat
            .apply(id, &request.command)
            .unwrap_or_else(|e| panic!("{}", e.1))
        else {
            panic!("missing steer")
        };
        let row = chat.submission_row(&message, "steer_pending", Some(now()));
        chat.agent.messages.push(row);
        assert!(chat.steer_status(id, SteerStatus::Submitted));
        state
            .stage_references(&worker.conversation_id, id, &request.command)
            .unwrap();
        state.attach_references(&worker.conversation_id, &mut message);
        assert!(!message.text.contains("Unsent to worker"));
        last = handle(&message.text).into();
        host.store.commit(state).unwrap();
        assert!(read(&mut host, &worker, json!({"handle":last})).is_err());
        let mut state = host.store.state().clone();
        let chat = state.chat(&worker).unwrap();
        assert!(chat.steer_status(id, status));
        assert!(!chat.steer_status(id, SteerStatus::Accepted));
        assert!(chat.queue.items().is_empty());
        host.store.commit(state).unwrap();
        assert_eq!(
            read(&mut host, &worker, json!({"handle":last})).is_ok(),
            status == SteerStatus::Accepted
        );
    }
    assert!(
        host.call(
            &worker,
            "settings",
            "mx_application",
            json!({"request":"{\"action\":\"discover\"}"})
        )
        .is_err()
    );
    assert!(read(&mut host, &main, json!({"handle":last})).is_err());
    let state = host.store.state();
    let mut chat = state.chats[&worker.conversation_id].clone();
    let mut instructions = String::new();
    state.restore_references(&chat, &mut instructions);
    assert!(instructions.is_empty());
    chat.agent.target.session_id = None;
    chat.agent.provider = "claude".into();
    state.restore_references(&chat, &mut instructions);
    assert_eq!(instructions.matches(&last).count(), 1);
    assert!(!instructions.contains("Orchestrator"));
    assert!(!instructions.contains("Unsent to worker"));
    let mut advanced = chat.agent.target.clone();
    advanced.revision += 1;
    chat.follow_up_references(&advanced);
    chat.agent.target = advanced;
    let mut follow_up = String::new();
    state.restore_references(&chat, &mut follow_up);
    assert_eq!(instructions, follow_up);
    chat.agent.target.generation += 1;
    let mut replaced = String::new();
    state.restore_references(&chat, &mut replaced);
    assert!(replaced.is_empty());
    let idle = settle(&mut host, &worker);
    let mut state = host.store.state().clone();
    let revised = state
        .tree
        .revise(&main, &idle, "new-revision", "Another assignment")
        .unwrap();
    state.chat(&idle).unwrap().agent.target = revised.clone();
    state
        .route(
            &revised,
            queue::Message {
                id: "new-revision".into(),
                text: last.clone(),
                attachments: vec![],
            },
        )
        .unwrap();
    host.store.commit(state).unwrap();
    let (actor, text) = activate(&mut host, &revised);
    assert_eq!(text, last);
    assert!(read(&mut host, &actor, json!({"handle":last})).is_err());
}

#[test]
fn recovered_queue_requires_a_new_selection_for_the_replacement_attempt() {
    let (tmp, mut host, dest, _) = history();
    let worker = page(&mut host, &dest, "Reader", None);
    let address = worker["chat_references"][0]["id"].as_str().unwrap();
    apply(&mut host, &send("first", &dest, &[]));
    let (prior, _) = activate(&mut host, &dest);
    let queued = send("queued", &prior, &[address]);
    let receipt = apply(&mut host, &queued);
    let mut state = host.store.state().clone();
    let chat = state.chat(&prior).unwrap();
    use sha2::{Digest, Sha256};
    let ticket = &chat.queue.active().unwrap().turn_id;
    chat.agent.target.execution_id = format!("run-{:x}", Sha256::digest(ticket.as_bytes()));
    chat.execution.as_mut().unwrap().proof = Some(crate::host::recovery::tests::gone());
    let reserved = chat.agent.target.clone();
    state.tree.update_target(&reserved).unwrap();
    host.store.commit(state).unwrap();
    drop(host);

    let mut host = Host::open(&tmp.path().join("workspace")).unwrap();
    apply(&mut host, &request("hello", Command::Hello));
    let target = current(&host);
    apply(
        &mut host,
        &request("recover", Command::Reconcile { target }),
    );
    let fresh = current(&host);
    assert_ne!(fresh.attempt_id, prior.attempt_id);
    assert_eq!(apply(&mut host, &queued), receipt);
    let resume = request(
        "resume",
        Command::Resume {
            target: fresh.clone(),
            account: None,
        },
    );
    assert!(
        matches!(host.handle(&resume),Err(Fault(_, reason)) if reason.contains("Edit the queued message"))
    );
    let state = host.store.state();
    let chat = &state.chats[&fresh.conversation_id];
    let mut input = chat.queue.pending_messages().next().unwrap().clone();
    assert!(state.turn_attachments(&host.home, &fresh, &input).is_err());
    state.attach_references(&fresh.conversation_id, &mut input);
    assert_eq!(input.text, "Compare results");
    let mut staged = state.clone();
    let stale = staged.chat(&fresh).unwrap();
    stale
        .agent
        .messages
        .push(stale.submission_row(&input, "sent", None));
    stale.accept_references(&input.id);
    let mut instructions = String::new();
    staged.restore_references(&staged.chats[&fresh.conversation_id], &mut instructions);
    assert!(instructions.is_empty());
    let agent = host.snapshot().agents.remove(0);
    assert_eq!(agent.chat_references["queued"][0].id, address);
    apply(
        &mut host,
        &request(
            "hold",
            Command::Hold {
                target: fresh.clone(),
                item_id: agent.queue[0].id.clone(),
            },
        ),
    );
    let held = host.snapshot().agents.remove(0).queue.remove(0).id;
    apply(
        &mut host,
        &request(
            "edit",
            Command::Edit {
                target: fresh.clone(),
                item_id: held,
                text: "Read now".into(),
                attachments: vec![],
                chat_reference_ids: vec![address.into()],
            },
        ),
    );
    apply(&mut host, &resume);
    let (active, text) = activate(&mut host, &fresh);
    assert!(
        read_ok(&mut host, &active, handle(&text))
            .to_string()
            .contains("Blue")
    );
}

#[test]
fn unavailable_source_stays_removable_without_disclosing_or_sending_it() {
    let (_tmp, mut host, dest, source) = history();
    let worker = page(&mut host, &dest, "Reader", None);
    let address = worker["chat_references"][0]["id"].as_str().unwrap();
    apply(&mut host, &send("pending", &dest, &[address]));
    for status in ["sent", "failed", "uncertain"] {
        let mut state = host.store.state().clone();
        state.chat(&source).unwrap().agent.messages = vec![Message {
            status: status.into(),
            ..row("ready", "user", "private unsent")
        }];
        host.store.commit(state).unwrap();
        assert!(
            page(&mut host, &dest, "Reader", None)["chat_references"]
                .as_array()
                .unwrap()
                .is_empty()
        );
        let agent = host.snapshot().agents.remove(0);
        let retained = &agent.chat_references["pending"][0];
        assert_eq!(retained.id, address);
        assert_eq!(retained.state, "unavailable");
        assert!(
            host.store
                .state()
                .check_references(&dest, "pending")
                .is_err()
        );
        assert!(host.handle(&send("again", &dest, &[address])).is_err());
    }
    let item_id = host.snapshot().agents.remove(0).queue.remove(0).id;
    apply(
        &mut host,
        &request(
            "hold",
            Command::Hold {
                target: dest.clone(),
                item_id,
            },
        ),
    );
    let item_id = host.snapshot().agents.remove(0).queue.remove(0).id;
    apply(
        &mut host,
        &request(
            "remove",
            Command::Edit {
                target: dest.clone(),
                item_id,
                text: "Without share".into(),
                attachments: vec![],
                chat_reference_ids: vec![],
            },
        ),
    );
    assert!(host.snapshot().agents[0].chat_references.is_empty());
    let (_, text) = activate(&mut host, &dest);
    assert_eq!(text, "Without share");
}
