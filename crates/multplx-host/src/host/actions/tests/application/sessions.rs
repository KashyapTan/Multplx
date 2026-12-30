//! Exercise native session switches while a provider continues in its own tree.
use super::*;

fn handle(host: &mut Host, id: &str, command: Command) {
    host.handle(&Request {
        v: VERSION,
        id: id.into(),
        command,
    })
    .unwrap_or_else(|e| panic!("{id}: {}", e.1));
}

fn navigate(host: &mut Host, id: &str, destination: Option<&str>) -> Target {
    let state = host.store.state();
    let expected_workspace_session_id = state.selected_session().to_owned();
    let target = state.chats[&expected_workspace_session_id]
        .agent
        .target
        .clone();
    let command = match destination {
        Some(cid) => Command::SelectWorkspaceSession {
            target,
            expected_workspace_session_id,
            workspace_session_id: cid.into(),
        },
        None => Command::CreateWorkspaceSession {
            target,
            expected_workspace_session_id,
        },
    };
    handle(host, id, command);
    let state = host.store.state();
    state.chats[state.selected_session()].agent.target.clone()
}

#[test]
fn side_chat_cannot_be_targeted_by_id_or_call_assignment_tools() {
    let (_tmp, mut host, main) = fixture();
    let id = "99ca851a-2f06-48ae-ad01-5c5f16c73e62";
    handle(
        &mut host,
        id,
        Command::StartSideChat {
            target: main.clone(),
            text: "Private clarification".into(),
        },
    );
    let cid = format!("side-{id}");
    let target = host.store.state().chats[&cid].agent.target.clone();
    let side = start(&mut host, target);
    for op in ["agents", "list_peers"] {
        let view = agent(
            &mut host,
            &main,
            op,
            json!({"action":"inspect","operation":op}),
        );
        let visible = view.to_string();
        assert!(!visible.contains(&cid) && !visible.contains("Private clarification"));
        denied(
            &mut host,
            &side,
            op,
            json!({"action":"inspect","operation":op}),
        );
    }
    let peers = host
        .store
        .state()
        .list_peers(&main, &Default::default())
        .unwrap();
    assert_eq!(peers["peers"], json!([]));
    assert!(host.store.state().peer_actor(&side).is_err());
    for op in ["review_session", "hide_from_graph", "cancel", "resume"] {
        denied(
            &mut host,
            &main,
            op,
            json!({"action":"invoke","operation":op,
            "arguments":{"conversation_id":cid}}),
        );
    }
    denied(
        &mut host,
        &side,
        "send",
        json!({"action":"invoke","operation":"send_peer",
        "arguments":{"peer_id":"main","request_id":"send","text":"Wake up"}}),
    );
    let cursor = host.store.cursor();
    for (name, args) in [
        ("mx_ask", json!({"text":"Decide?"})),
        ("mx_inspect", json!({})),
        ("mx_list_capabilities", json!({})),
        (
            "mx_delegate",
            json!({"items":[{"id":"q","name":"Help","role":"researcher","text":"Check"}]}),
        ),
        (
            "mx_report_status",
            json!({"status":"progress","text":"Checking"}),
        ),
    ] {
        assert!(host.call(&side, name, name, args).is_err());
    }
    assert_eq!(host.store.cursor(), cursor);
    assert!(host.store.state().chats[MAIN].queue.items().is_empty());
    assert!(host.store.state().tree.children(&main).unwrap().is_empty());
}

#[test]
fn background_review_only_accepts_decisions_after_returning_to_its_graph() {
    let (_tmp, mut host, main) = fixture();
    call(
        &mut host,
        &main,
        "assign",
        "mx_delegate",
        json!({"items":[{"id":"reader","name":"Reader","role":"researcher","text":"Read"}]}),
    );
    let child = host.store.state().tree.children(&main).unwrap().remove(0);
    let fresh = navigate(&mut host, "new", None);
    let inspect = json!({"action":"inspect","operation":"agents"});
    let background = agent(&mut host, &main, "background", inspect.clone());
    assert_eq!(background["agents"].as_array().unwrap().len(), 2);
    assert_eq!(background["agents"][0]["id"], MAIN);
    let Ok(Reply::Settings { value: current, .. }) = app(&mut host, "current", inspect) else {
        panic!("missing current session");
    };
    assert_eq!(current["agents"].as_array().unwrap().len(), 1);
    assert_eq!(current["agents"][0]["id"], fresh.conversation_id);

    let hide = json!({"action":"invoke","operation":"hide_from_graph",
        "arguments":{"conversation_id":child.conversation_id}});
    let pending = agent(&mut host, &main, "hide", hide.clone());
    assert_eq!(pending["status"], "pending");
    assert_eq!(read(&mut host)["pending"], json!([]));
    let before = host.store.cursor();
    assert!(app(&mut host, "foreign", hide).is_err());
    for allow in [true, false] {
        let decision = json!({"action":"decide","allow":allow,"id":pending["id"]});
        assert!(app(&mut host, "wrong-root", decision).is_err());
    }
    assert_eq!(host.store.cursor(), before);
    let state = host.store.state();
    assert_eq!(state.pending_reviews().count(), 1);
    assert!(!state.chats[&child.conversation_id].agent.graph_hidden);
    assert_eq!(state.chats[MAIN].queue.state(), "busy");
    assert_eq!(navigate(&mut host, "back", Some(MAIN)), main);
    let review = read(&mut host)["pending"][0].clone();
    assert_eq!(review["id"], pending["id"]);
    assert_eq!(review["conversation_id"], child.conversation_id);
    assert!(review["validation"].is_null());
    let decision = json!({"action":"decide","allow":true,"id":pending["id"]});
    app(&mut host, "approve", decision.clone()).unwrap();
    let cursor = host.store.cursor();
    app(&mut host, "approve", decision).unwrap();
    assert_eq!(host.store.cursor(), cursor);
    assert!(
        host.store.state().chats[&child.conversation_id]
            .agent
            .graph_hidden
    );
    assert_eq!(read(&mut host)["history"][0]["status"], "approved");
    navigate(&mut host, "again", Some(&fresh.conversation_id));
    assert_eq!(read(&mut host)["history"], json!([]));
}

#[test]
fn additional_root_keeps_authority_without_observing_foreign_assignment_state() {
    let (_tmp, mut host, main) = fixture();
    let fresh = navigate(&mut host, "new", None);
    handle(
        &mut host,
        "send",
        Command::Send {
            chat_reference_ids: vec![],
            target: fresh.clone(),
            text: "Review".into(),
            attachments: vec![],
            mode: BusyMode::Queue,
        },
    );
    let actor = start(&mut host, fresh);
    let discovery = agent(&mut host, &actor, "schema", json!({"action":"discover"}));
    assert_eq!(discovery["permissions"]["scope"], "workspace");
    for operation in ["review_session", "hide_from_graph", "resume"] {
        denied(
            &mut host,
            &actor,
            operation,
            json!({"action":"invoke","operation":operation,
                "arguments":{"conversation_id":main.conversation_id}}),
        );
    }
    let proposal = agent(
        &mut host,
        &actor,
        "review",
        json!({
            "action":"invoke","operation":"recenter_graph","arguments":{}
        }),
    );
    assert_eq!(
        read(&mut host)["pending"][0]["conversation_id"],
        actor.conversation_id
    );
    navigate(&mut host, "back", Some(MAIN));
    assert_eq!(read(&mut host)["pending"], json!([]));
    let pending = agent(&mut host, &actor, "pending", json!({"action":"read"}));
    assert_eq!(pending["pending"][0]["id"], proposal["id"]);
    navigate(&mut host, "return", Some(&actor.conversation_id));
    app(
        &mut host,
        "decline",
        json!({"action":"decide","id":proposal["id"],"allow":false}),
    )
    .unwrap();
    assert_eq!(read(&mut host)["history"][0]["status"], "denied");
}

#[test]
fn old_audit_edits_share_current_values_but_cannot_be_undone_from_another_session() {
    let (_tmp, mut host, _main) = fixture();
    register(&mut host);
    app(
        &mut host,
        "change",
        json!({"action":"set","revision":1,"values":{"chat.text_size":18}}),
    )
    .unwrap();
    let mut state = host.store.state().clone();
    let mut legacy = json!(state.application);
    legacy["history"][0]
        .as_object_mut()
        .unwrap()
        .remove("session");
    state.application = serde_json::from_value(legacy).unwrap();
    host.store.commit(state).unwrap();
    navigate(&mut host, "new", None);
    let current = read(&mut host);
    assert_eq!(current["history"], json!([]));
    assert_eq!(current["values"]["chat.text_size"], 18);
    let undo = json!({"action":"undo","revision":current["revision"],"id":"app:change"});
    assert!(app(&mut host, "wrong", undo.clone()).is_err());
    navigate(&mut host, "back", Some(MAIN));
    app(&mut host, "undo", undo).unwrap();
    assert_eq!(read(&mut host)["values"]["chat.text_size"], 16);
}

#[test]
fn foreground_inspection_expires_on_switch_while_agent_read_keeps_its_route() {
    let (_tmp, mut host, main) = fixture();
    let inspect = json!({"action":"inspect","operation":"library_list"});
    assert!(matches!(
        app(&mut host, "foreground", inspect.clone()),
        Ok(Reply::Receipt { status, .. }) if status == "pending"
    ));
    let Update::Inspection(id, mcp, result) =
        host.inbox.recv_timeout(Duration::from_secs(10)).unwrap()
    else {
        panic!("missing desktop inspection");
    };
    assert!(matches!(
        host.call(
            &main,
            "agent",
            "mx_application",
            json!({"request":inspect.to_string()})
        ),
        Ok(None)
    ));
    let (pending, reply) = receive_read(&mut host, &main, "agent");
    let fresh = navigate(&mut host, "new", None);
    host.finish_inspection(id, mcp, result)
        .unwrap_or_else(|e| panic!("{}", e.1));
    assert!(matches!(&host.results[..], [Reply::Error { id, .. }] if id == "foreground"));
    assert!(pending.validate(&host, &fresh).is_err());
    let value = pending
        .accept(&mut host, &main, reply)
        .unwrap_or_else(|e| panic!("{}", e.1));
    assert!(value["items"].is_array());
}

#[test]
fn global_tool_change_cannot_replace_another_sessions_chat_selection() {
    let (_tmp, mut host, main) = fixture();
    let mut state = host.store.state().clone();
    crate::host::native::record(
        &mut state.native,
        "codex",
        &state.providers["codex"],
        vec![NativeCapability {
            name: "Notes".into(),
            id: "app:notes".into(),
            kind: "app".into(),
            selectable: true,
            enabled: Some(true),
            accessible: Some(true),
            installed: Some(true),
            ..Default::default()
        }],
    );
    host.store.commit(state).unwrap();
    let inspect = json!({"action":"inspect","operation":"library_list"});
    let inventory = agent(&mut host, &main, "list", inspect.clone());
    fn notes(inventory: &Value) -> &Value {
        inventory["items"]
            .as_array()
            .unwrap()
            .iter()
            .find(|row| row["name"] == "Notes")
            .unwrap()
    }
    let row = notes(&inventory);
    let mut choice = json!({"id":row["id"],"revision":row["revision"],"enabled":true,
        "providers":["codex"],"roles":["orchestrator"],"conversation_id":MAIN});
    approve(
        &mut host,
        &main,
        "assign",
        "native_apply",
        json!({"choices":[choice]}),
    );
    navigate(&mut host, "new", None);
    let saved = agent(&mut host, &main, "saved", inspect);
    let row = notes(&saved);
    assert_eq!(row["conversation_id"], MAIN);
    choice["revision"] = row["revision"].clone();
    for chat in [json!(MAIN), Value::Null] {
        choice["conversation_id"] = chat;
        let request = json!({"action":"invoke","operation":"native_apply",
            "arguments":{"choices":[choice]}});
        assert!(app(&mut host, "replace", request).is_err());
    }
    assert_eq!(host.store.state().pending_reviews().count(), 0);
}

fn start_individual(host: &mut Host, main: &Target, id: &str) -> Target {
    handle(
        host,
        id,
        Command::CreateWorkerThread {
            choice: None,
            target: main.clone(),
            expected_workspace_session_id: main.conversation_id.clone(),
            project_id: None,
        },
    );
    let target = host.store.state().chats[&format!("thread-{id}")]
        .agent
        .target
        .clone();
    handle(
        host,
        &format!("send-{id}"),
        Command::Send {
            target: target.clone(),
            text: "Check this date with a researcher".into(),
            mode: BusyMode::Queue,
            attachments: vec![],
            chat_reference_ids: vec![],
        },
    );
    start(host, target)
}

#[test]
fn direct_delegation_reports_only_to_its_thread_and_preserves_the_permission_limit() {
    let (_tmp, mut host, main) = fixture();
    let parent = start_individual(&mut host, &main, "owner");
    let sibling = start_individual(&mut host, &main, "other");
    let mut state = host.store.state().clone();
    state.default_permission = Some(FileAccess::FullAccess);
    state.chat(&parent).unwrap().assigned_permission = Some(FileAccess::ReadOnly);
    host.store.commit(state).unwrap();
    let batch =
        json!({"items":[{"id":"date","name":"Date","role":"researcher","text":"Check Tuesday"}]});
    replay(&mut host, &parent, "start-date", "mx_delegate", batch);
    let child = host.store.state().tree.children(&parent).unwrap().remove(0);
    let mut tree = host.store.state().tree.clone();
    for foreign in [&main, &sibling] {
        assert!(tree.replace(&child, foreign, "reparent", true).is_err());
        assert_eq!(tree.parent(&child).unwrap(), Some(&parent));
    }
    assert_eq!(
        host.store.state().chats[&child.conversation_id].permission(),
        FileAccess::ReadOnly
    );
    let parent = settle(&mut host, &parent);
    let artifact = reports::complete(&mut host, "date", "Confirmed Tuesday");
    let state = host.store.state();
    let ready = &state.chats[&parent.conversation_id];
    assert_eq!(ready.queue.items().len(), 1);
    assert!(ready.queue.ready());
    assert!(state.verified_pending_routes(&parent));
    assert!(
        state
            .tree
            .brief(&parent)
            .unwrap()
            .contains("private status")
            || ready.queue.items()[0].text.contains("private status")
    );
    for other in [&main, &sibling] {
        assert!(state.tree.children(other).unwrap().is_empty());
        assert!(state.tree.inbox(other, 0).unwrap().is_empty());
        assert!(state.chats[&other.conversation_id].queue.items().is_empty());
    }
    let parent = start(&mut host, parent);
    let token = binding(&mut host, &parent, "binding", "date");
    let evidence = json!({"binding":token,"evidence_id":artifact});
    let deliver = json!({"binding":token,"text":"Date confirmed"});
    for other in [&main, &sibling] {
        let view = call(&mut host, other, "scope", "mx_inspect", json!({}));
        assert_eq!(view["agents"].as_array().unwrap().len(), 1);
        assert_eq!(view["recent_evidence"], json!([]));
        assert!(
            host.call(other, "result", "mx_read_evidence", evidence.clone())
                .is_err()
        );
        assert!(
            host.call(other, "finish", "mx_deliver", deliver.clone())
                .is_err()
        );
    }
    let result = call(&mut host, &parent, "result", "mx_read_evidence", evidence);
    assert!(result.to_string().contains("Confirmed Tuesday"));
    call(&mut host, &parent, "finish", "mx_deliver", deliver);
    let parent = settle(&mut host, &parent);
    let state = host.store.state();
    let accepted = state.tree.children(&parent).unwrap().remove(0);
    assert!(state.tree.delivered(&accepted).unwrap());
    assert_eq!(state.tree.parent(&accepted).unwrap(), Some(&parent));
    assert!(state.tree.parent(&parent).unwrap().is_none());
    assert!(state.tree.inbox(&main, 0).unwrap().is_empty());
    assert!(state.chats[MAIN].queue.items().is_empty());
}

#[test]
fn application_cannot_control_a_peer_branch_even_with_a_known_conversation_id() {
    let (_tmp, mut host, main) = fixture();
    let parent = start_individual(&mut host, &main, "owner");
    call(
        &mut host,
        &parent,
        "delegate",
        "mx_delegate",
        json!({"items":[{"id":"check","name":"Check","role":"researcher","text":"Check"}]}),
    );
    let child = host.store.state().tree.children(&parent).unwrap().remove(0);
    let view = json!({"action":"inspect","operation":"agents"});
    let own = agent(&mut host, &main, "list", view.clone());
    assert_eq!(own["agents"].as_array().unwrap().len(), 1);
    let Ok(Reply::Settings { value: visible, .. }) = app(&mut host, "list", view) else {
        panic!("expected session inventory")
    };
    assert_eq!(visible["agents"].as_array().unwrap().len(), 3);
    for subject in [parent, child] {
        for op in [
            "review_session",
            "hide_from_graph",
            "cancel",
            "resume",
            "complete",
            "archive",
        ] {
            for action in ["preview", "invoke"] {
                denied(
                    &mut host,
                    &main,
                    op,
                    json!({"action":action,"operation":op,"arguments":{"conversation_id":subject.conversation_id}}),
                );
            }
        }
    }
    assert_eq!(read(&mut host)["pending"], json!([]));
}
