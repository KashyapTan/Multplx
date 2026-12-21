//! One controlled owner exercises both the app pipe and provider tool routes.
use super::*;

fn app(host: &mut Host, id: &str, input: Value) -> Result<Reply, String> {
    let target = host.store.state().chats[MAIN].agent.target.clone();
    let bytes = serde_json::to_vec(&json!({"v":VERSION,"id":id,"target":target,"op":"settings",
        "action":{"kind":"application","request":input}}))
    .unwrap();
    let req = Request::decode(&bytes)?;
    host.handle(&req).map_err(|e| e.1)
}

fn read(host: &mut Host) -> Value {
    let Reply::Settings { value, .. } = app(host, "read", json!({"action":"read"})).unwrap() else {
        panic!()
    };
    value
}

fn register(host: &mut Host) {
    let request = json!({"action":"register","schema":{
        "appearance.theme":{"type":"string","values":["orbit","black"],"default":"orbit"},
        "notifications.enabled":{"type":"boolean","sensitive":true,"default":true},
        "chat.text_size":{"type":"integer","min":10,"max":24,"default":14}
    },"values":{"chat.text_size":16}});
    app(host, "register", request).unwrap();
}

fn agent(host: &mut Host, actor: &Target, id: &str, input: Value) -> Value {
    replay(
        host,
        actor,
        id,
        "mx_application",
        json!({"request":input.to_string()}),
    )
}

fn denied(host: &mut Host, actor: &Target, id: &str, input: Value) {
    let before = host.store.cursor();
    assert!(
        host.call(
            actor,
            id,
            "mx_application",
            json!({"request":input.to_string()})
        )
        .is_err()
    );
    assert_eq!(host.store.cursor(), before);
}

#[test]
fn discover_preview_apply_and_undo_share_the_same_revision() {
    let (_tmp, mut host, main) = fixture();
    register(&mut host);
    let view = agent(&mut host, &main, "schema", json!({"action":"discover"}));
    assert_eq!(view["schema"]["chat.text_size"]["max"], 24);
    assert_eq!(view["revision"], 1);
    denied(
        &mut host,
        &main,
        "invalid",
        json!({"action":"set","revision":1,
        "values":{"appearance.theme":"black","chat.text_size":30}}),
    );
    let args = json!({"values":{"appearance.theme":"black","chat.text_size":18},"revision":1});
    let preview = agent(
        &mut host,
        &main,
        "preview",
        json!({"action":"preview","operation":"set","arguments":args}),
    );
    assert_eq!(
        preview["before"],
        json!({"appearance.theme":"orbit","chat.text_size":16})
    );
    assert_eq!(read(&mut host)["revision"], 1);
    let saved = agent(
        &mut host,
        &main,
        "edit",
        json!({"action":"set","revision":1,"values":args["values"]}),
    );
    let view = read(&mut host);
    assert_eq!(view["revision"], 2);
    assert_eq!(view["values"]["appearance.theme"], "black");
    assert_eq!(view["history"][0]["before"], preview["before"]);
    assert!(
        app(
            &mut host,
            "stale",
            json!({"action":"reset","keys":["chat.text_size"],"revision":1})
        )
        .is_err()
    );
    app(
        &mut host,
        "undo",
        json!({"action":"undo","revision":2,"id":saved["id"]}),
    )
    .unwrap();
    let view = agent(&mut host, &main, "verify", json!({"action":"read"}));
    assert_eq!(view["values"]["chat.text_size"], 16);
    assert_eq!(view["values"]["appearance.theme"], "orbit");
    assert_eq!(host.snapshot().application_revision, Some(3));
    assert!(view["history"][0].get("before").is_none());
}

#[test]
fn worker_access_requires_native_control_and_revocation_blocks_receipt_replay() {
    let (_tmp, mut host, main) = fixture();
    register(&mut host);
    call(
        &mut host,
        &main,
        "assign",
        "mx_delegate",
        json!({"items":[{"id":"reader","name":"Reader","role":"researcher","text":"Read"}]}),
    );
    let target = host.store.state().tree.children(&main).unwrap().remove(0);
    let child = start(&mut host, target);
    let on = json!({"action":"set","revision":1,"values":{"application.worker_access":true}});
    denied(&mut host, &child, "worker", on.clone());
    denied(&mut host, &main, "root", on.clone());
    app(&mut host, "enable", on).unwrap();
    let input = json!({"action":"read"});
    assert_eq!(
        agent(&mut host, &child, "read", input.clone())["revision"],
        2
    );
    denied(
        &mut host,
        &child,
        "override",
        json!({"action":"undo","revision":2,"id":"app:enable"}),
    );
    denied(
        &mut host,
        &child,
        "inspect",
        json!({"action":"inspect","operation":"projects"}),
    );
    let saved = agent(
        &mut host,
        &child,
        "edit",
        json!({"action":"set","revision":2,"values":{"chat.text_size":20}}),
    );
    assert_eq!(saved["status"], "applied");
    assert_eq!(read(&mut host)["values"]["chat.text_size"], 20);
    let request = agent(
        &mut host,
        &child,
        "pending",
        json!({"action":"set","revision":3,"values":{"notifications.enabled":false}}),
    );
    assert_eq!(request["status"], "pending");
    app(
        &mut host,
        "disable",
        json!({"action":"reset","revision":4,"keys":["application.worker_access"]}),
    )
    .unwrap();
    let view = read(&mut host);
    assert_eq!(view["pending"], json!([]));
    assert_eq!(view["history"][1]["status"], "revoked");
    denied(&mut host, &child, "read", input);
}

#[test]
fn sensitive_changes_require_an_independent_decision_and_reject_stale_values() {
    let (_tmp, mut host, main) = fixture();
    register(&mut host);
    let proposal = agent(
        &mut host,
        &main,
        "ask",
        json!({"action":"set","revision":1,
        "values":{"notifications.enabled":false,"chat.text_size":20}}),
    );
    assert_eq!(proposal["status"], "pending");
    let approve = json!({"action":"decide","id":proposal["id"],"allow":true});
    denied(&mut host, &main, "auto", approve.clone());
    let view = read(&mut host);
    assert_eq!(view["values"]["notifications.enabled"], true);
    assert_eq!(view["values"]["chat.text_size"], 16);
    app(
        &mut host,
        "change",
        json!({"action":"set","revision":2,"values":{"chat.text_size":17}}),
    )
    .unwrap();
    assert!(app(&mut host, "approve", approve).is_err());
    app(
        &mut host,
        "deny",
        json!({"action":"decide","id":proposal["id"],"allow":false}),
    )
    .unwrap();
    let view = read(&mut host);
    assert_eq!(view["pending"], json!([]));
    assert_eq!(view["history"][0]["status"], "denied");
}

#[test]
fn reviewed_action_runs_the_original_handler_with_one_receipt() {
    let (_tmp, mut host, main) = fixture();
    let proposal = agent(
        &mut host,
        &main,
        "ask",
        json!({"action":"invoke","operation":"create_group","arguments":{"name":"Customer"}}),
    );
    assert!(host.store.state().projects.groups().is_empty());
    let approve = json!({"action":"decide","id":proposal["id"],"allow":true});
    app(&mut host, "approve", approve.clone()).unwrap();
    let cursor = host.store.cursor();
    app(&mut host, "approve", approve.clone()).unwrap();
    assert_eq!(host.store.cursor(), cursor);
    assert!(app(&mut host, "approve-again", approve).is_err());
    let groups = agent(
        &mut host,
        &main,
        "groups",
        json!({"action":"inspect","operation":"projects"}),
    );
    assert_eq!(groups["groups"][0]["name"], "Customer");
    assert_eq!(groups["groups"].as_array().unwrap().len(), 1);
    assert_eq!(read(&mut host)["pending"], json!([]));
}

#[test]
fn cli_is_a_proposal_channel_and_cannot_become_the_app() {
    let (_tmp, mut host, main) = fixture();
    register(&mut host);
    let cli = |input: Value| json!({"action":"external","request":input});
    assert!(app(&mut host, "disabled", cli(json!({"action":"read"}))).is_err());
    app(
        &mut host,
        "enable",
        json!({"action":"set","revision":1,"values":{"application.cli_access":true}}),
    )
    .unwrap();
    let edit = json!({"action":"set","revision":2,"values":{"appearance.theme":"black"}});
    app(&mut host, "propose", cli(edit)).unwrap();
    let view = read(&mut host);
    assert_eq!(view["values"]["appearance.theme"], "orbit");
    let decide = json!({"action":"decide","allow":true,"id":view["pending"][0]["id"]});
    for input in [
        decide.clone(),
        cli(decide.clone()),
        json!({"action":"register","schema":{},"values":{}}),
    ] {
        assert!(app(&mut host, "bad", cli(input.clone())).is_err());
        denied(&mut host, &main, "bad", input);
    }
    app(&mut host, "accept", decide).unwrap();
    assert_eq!(read(&mut host)["values"]["appearance.theme"], "black");
}

#[test]
fn operations_do_not_accept_credentials_approvals_or_caller_control() {
    let (_tmp, mut host, main) = fixture();
    for (operation, arguments) in [
        ("approve_plan", json!({})),
        ("library_environment", json!({})),
        (
            "save_models",
            json!({"expected":{},"defaults":{"worker":{"harness":"fake"}}}),
        ),
        (
            "add_mcp",
            json!({"server":{"targets":["codex"],"name":"docs","transport":"http","url":"https://user:secret@example.org/mcp"}}),
        ),
        ("add_project", json!({"path":"/tmp","target":main})),
        (
            "verify_account",
            json!({"provider":"codex","account":"attacker"}),
        ),
        ("save_concurrency", json!({"expected":8,"limit":500})),
    ] {
        denied(
            &mut host,
            &main,
            "invalid",
            json!({"action":"invoke","operation":operation,"arguments":arguments}),
        );
    }
    assert_eq!(read(&mut host)["pending"], json!([]));
}

#[test]
fn approved_child_change_is_bound_to_the_exact_assignment() {
    let (_tmp, mut host, main) = fixture();
    call(
        &mut host,
        &main,
        "assign",
        "mx_delegate",
        json!({"items":[{"id":"reader","name":"Guest","role":"researcher","text":"Read"}]}),
    );
    let target = host.store.state().tree.children(&main).unwrap().remove(0);
    let action = json!({"action":"invoke","operation":"open","arguments":{"conversation_id":target.conversation_id}});
    let first = agent(&mut host, &main, "before", action.clone());
    let active = start(&mut host, target);
    assert!(
        app(
            &mut host,
            "stale",
            json!({"action":"decide","allow":true,"id":first["id"]})
        )
        .is_err()
    );
    let _child = settle(&mut host, &active);
    let second = agent(
        &mut host,
        &main,
        "archive",
        json!({"action":"invoke","operation":"archive","arguments":action["arguments"]}),
    );
    app(
        &mut host,
        "archive-ok",
        json!({"action":"decide","allow":true,"id":second["id"]}),
    )
    .unwrap();
    assert!(
        host.store.state().chats[&active.conversation_id]
            .agent
            .archived
    );
}

#[test]
fn app_only_actions_are_audited_as_handoffs() {
    let (_tmp, mut host, main) = fixture();
    denied(
        &mut host,
        &main,
        "bad",
        json!({"action":"invoke","operation":"open_tool","arguments":{"tool":"shell","command":"run"}}),
    );
    let proposal = agent(
        &mut host,
        &main,
        "show",
        json!({"action":"invoke","operation":"open_settings","arguments":{"section":"tools"}}),
    );
    app(
        &mut host,
        "approve",
        json!({"action":"decide","allow":true,"id":proposal["id"]}),
    )
    .unwrap();
    assert_eq!(read(&mut host)["history"][0]["status"], "handoff");
}

fn approve(host: &mut Host, main: &Target, id: &str, operation: &str, arguments: Value) {
    let proposal = agent(
        host,
        main,
        id,
        json!({"action":"invoke","operation":operation,"arguments":arguments}),
    );
    assert_eq!(proposal["status"], "pending");
    let decision = json!({"action":"decide","allow":true,"id":proposal["id"]});
    let receipt = app(host, &format!("confirm-{id}"), decision).unwrap();
    assert!(matches!(receipt,Reply::Receipt{status,..} if status=="saved"));
}

#[test]
fn role_defaults_recheck_effort_and_verified_account_before_applying() {
    let (_tmp, mut host, main) = fixture();
    let mut state = host.store.state().clone();
    state
        .providers
        .get_mut("codex")
        .unwrap()
        .efforts
        .insert("test".into(), vec!["high".into()]);
    host.store.commit(state).unwrap();
    let inspect = json!({"action":"inspect","operation":"models"});
    let previous = agent(&mut host, &main, "initial", inspect.clone());
    let choice = json!({"harness":"codex","model":"test","effort":"high"});
    let mut arguments = json!({"expected":previous,"defaults":{"primary":choice,"worker":choice}});
    let proposal = agent(
        &mut host,
        &main,
        "ask",
        json!({"action":"invoke","operation":"save_models","arguments":arguments}),
    );
    let mut state = host.store.state().clone();
    state.providers.get_mut("codex").unwrap().identity = "cli:changed".into();
    host.store.commit(state).unwrap();
    assert!(
        app(
            &mut host,
            "stale",
            json!({"action":"decide","id":proposal["id"],"allow":true})
        )
        .is_err()
    );
    assert_eq!(
        agent(&mut host, &main, "stale-read", inspect.clone()),
        previous
    );
    approve(
        &mut host,
        &main,
        "defaults",
        "save_models",
        arguments.clone(),
    );
    let saved = agent(&mut host, &main, "saved", inspect);
    assert_eq!(saved["worker"]["model"], "test");
    assert_eq!(saved["primary"]["effort"], "high");
    assert!(!saved.to_string().contains("cli:changed"));
    arguments["expected"] = saved;
    arguments["defaults"]["worker"]["effort"] = json!("unsupported");
    denied(
        &mut host,
        &main,
        "bad",
        json!({"action":"invoke","operation":"save_models","arguments":arguments}),
    );
}

#[test]
fn mcp_and_skill_proposals_use_workspace_managers_and_filter_results() {
    let (tmp, mut host, main) = fixture();
    let server = json!({"targets":["codex"],"transport":"stdio","name":"fixture","command":"/private/never-run"});
    let mut bad = server.clone();
    bad["args"] = json!(["--secret", "not-a-real-secret"]);
    denied(
        &mut host,
        &main,
        "bad",
        json!({"action":"invoke","operation":"add_mcp","arguments":{"server":bad}}),
    );
    approve(&mut host, &main, "mcp", "add_mcp", json!({"server":server}));
    let servers = agent(
        &mut host,
        &main,
        "servers",
        json!({"action":"inspect","operation":"mcp"}),
    );
    assert_eq!(servers["items"][0]["name"], "fixture");
    assert!(!servers.to_string().contains("never-run"));
    let source = tmp.path().join("source");
    std::fs::create_dir(&source).unwrap();
    std::fs::write(
        source.join("SKILL.md"),
        "---\nname: task-example\ndescription: Fixture description\n---\nNever expose this body.",
    )
    .unwrap();
    approve(
        &mut host,
        &main,
        "import",
        "import_skill",
        json!({"path":source}),
    );
    let skills = agent(
        &mut host,
        &main,
        "skills",
        json!({"action":"inspect","operation":"skills"}),
    );
    assert_eq!(skills["items"][0]["name"], "task-example");
    assert!(!skills.to_string().contains("Never expose"));
    assert!(!skills.to_string().contains("Fixture description"));
    assert!(
        !skills
            .to_string()
            .contains(&source.to_string_lossy().to_string())
    );
}
