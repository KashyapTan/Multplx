//! One controlled owner exercises both the app pipe and provider tool routes.
use super::*;

#[path = "../../../../tests/fixtures/reviewed_paths.rs"]
mod reviewed_paths;

fn reviewed_path_fixture() -> (TempDir, Host, Target) {
    fixture_in(reviewed_paths::tempdir(), "Delegate")
}

fn app(host: &mut Host, id: &str, input: Value) -> Result<Reply, String> {
    let state = host.store.state();
    let target = state.chats[state.selected_session()].agent.target.clone();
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

// The synthetic provider has no running process. Consume its inspection
// through the same owner validation and receipt path, before provider send.
fn receive_read(
    host: &mut Host,
    actor: &Target,
    call: &str,
) -> (crate::host::application::PendingRead, Result<Reply, String>) {
    let Update::Inspection(id, false, result) =
        host.inbox.recv_timeout(Duration::from_secs(10)).unwrap()
    else {
        panic!("expected application inspection");
    };
    assert_eq!(host.readers.remove(&id).as_ref(), Some(actor));
    assert!(host.read_classes.remove(&id).is_some());
    assert!(host.change_deadlines.remove(&id).flatten().is_some());
    let read = host.application_reads.remove(&id).unwrap();
    assert_eq!(read.call().as_deref(), Some(call));
    (read, result)
}

fn application_call(
    host: &mut Host,
    actor: &Target,
    id: &str,
    input: &Value,
) -> Result<Value, Fault> {
    let args = json!({"request":input.to_string()});
    if let Some(result) = host.call(actor, id, "mx_application", args)? {
        return Ok(result);
    }
    let (read, result) = receive_read(host, actor, id);
    read.accept(host, actor, result)
}

fn agent(host: &mut Host, actor: &Target, id: &str, input: Value) -> Value {
    let saved = application_call(host, actor, id, &input).unwrap_or_else(|e| panic!("{}", e.1));
    let cursor = host.store.cursor();
    assert_eq!(
        call(
            host,
            actor,
            id,
            "mx_application",
            json!({"request":input.to_string()})
        ),
        saved
    );
    assert_eq!(host.store.cursor(), cursor);
    saved
}

fn denied(host: &mut Host, actor: &Target, id: &str, input: Value) {
    let before = host.store.cursor();
    assert!(application_call(host, actor, id, &input).is_err());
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
        ("save_concurrency", json!({"expected":8,"limit":0})),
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
    let (tmp, mut host, main) = reviewed_path_fixture();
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
    approve(
        &mut host,
        &main,
        "disable",
        "set_skill",
        json!({"skill_id":skills["items"][0]["id"],"enabled":false}),
    );
    assert!(!skills.to_string().contains("Never expose"));
    assert!(!skills.to_string().contains("Fixture description"));
    assert!(
        !skills
            .to_string()
            .contains(&source.to_string_lossy().to_string())
    );
}

#[test]
fn native_review_resolves_lookalikes_and_rechecks_policy() {
    let (_tmp, mut host, main) = fixture();
    let scan = |host: &mut Host, restricted| {
        let mut state = host.store.state().clone();
        let item = |name: &str, selectable: bool, restricted: bool| NativeCapability {
            name: name.into(),
            id: format!("app:{name}"),
            kind: "app".into(),
            selectable,
            restricted,
            accessible: Some(true),
            enabled: Some(true),
            installed: Some(true),
            authenticated: Some(true),
            description: "Private description not available to agents".into(),
            ..Default::default()
        };
        crate::host::native::record(
            &mut state.native,
            "codex",
            &state.providers["codex"],
            vec![
                item("Calendar", false, false),
                item("Calendar team", true, restricted),
            ],
        );
        host.store.commit(state).unwrap();
    };
    scan(&mut host, false);
    let list = json!({"action":"inspect","operation":"library_list"});
    let result = agent(&mut host, &main, "native", list.clone());
    assert!(!result.to_string().contains("Private description"));
    let rows = result["items"].as_array().unwrap();
    let row = rows.iter().find(|r| r["name"] == "Calendar team").unwrap();
    assert_eq!(row["native"]["selectable"], true);
    assert_eq!(row["native"]["authenticated"], true);
    let other = rows.iter().find(|r| r["name"] == "Calendar").unwrap();
    assert!(
        other["native"]["assignment"]
            .as_str()
            .unwrap()
            .contains("recommends")
    );
    let args = json!({"choices":[{"id":row["id"],"revision":row["revision"],"enabled":true,
        "providers":["codex"],"roles":["orchestrator"]}]});
    let ask = agent(
        &mut host,
        &main,
        "ask",
        json!({"action":"invoke","operation":"native_apply","arguments":args}),
    );
    let view = read(&mut host);
    let reviewed = &view["pending"][0]["arguments"]["reviewed_tools"][0];
    assert_eq!(reviewed["id"], row["id"]);
    assert_eq!(reviewed["name"], "Calendar team");
    assert_eq!(reviewed["source"], "codex");
    assert!(
        reviewed["effect"]
            .as_str()
            .unwrap()
            .contains("permits requests")
    );
    scan(&mut host, true);
    assert!(
        app(
            &mut host,
            "deny",
            json!({"action":"decide","id":ask["id"],"allow":true})
        )
        .is_err()
    );
    let blocked = agent(&mut host, &main, "blocked", list.clone());
    assert!(
        blocked
            .to_string()
            .contains("Restricted by provider policy")
    );
    scan(&mut host, false);
    approve(&mut host, &main, "enable", "native_apply", args);
    let enabled = agent(&mut host, &main, "enabled", list);
    let saved = enabled["items"]
        .as_array()
        .unwrap()
        .iter()
        .find(|r| r["enabled"] == true)
        .unwrap();
    assert_eq!(saved["name"], "Calendar team");
    approve(
        &mut host,
        &main,
        "remove",
        "native_apply",
        json!({"choices":[{"id":saved["id"],"revision":saved["revision"],
        "providers":["codex"],"roles":["orchestrator"],"enabled":false,"remove":true}]}),
    );
}

#[test]
fn approved_notifications_and_refresh_are_distinct_requests() {
    let (_tmp, mut host, main) = fixture();
    register(&mut host);
    let proposal = agent(
        &mut host,
        &main,
        "alerts",
        json!({"action":"set","values":{"notifications.enabled":false},"revision":1}),
    );
    app(
        &mut host,
        "ok",
        json!({"action":"decide","id":proposal["id"],"allow":true}),
    )
    .unwrap();
    assert_eq!(read(&mut host)["values"]["notifications.enabled"], false);
    let refresh = agent(
        &mut host,
        &main,
        "discover",
        json!({"action":"invoke","operation":"refresh_integrations","arguments":{"provider":"codex"}}),
    );
    assert_eq!(refresh["status"], "pending");
    // Inspect the exact approved route without contacting an actual CLI.
    let (request, _, _) = host
        .effect(
            "review",
            "refresh_integrations",
            &BTreeMap::from([("provider".into(), json!("codex"))]),
        )
        .unwrap();
    assert!(matches!(
        request.command,
        Command::RefreshUsage {
            discovery: true,
            ..
        }
    ));
}

#[test]
fn mcp_enablement_binds_the_host_review_pin_and_keeps_it_private() {
    use std::os::unix::fs::PermissionsExt;
    let (tmp, mut host, main) = reviewed_path_fixture();
    let executable = tmp.path().canonicalize().unwrap().join("never-run");
    std::fs::write(&executable, b"inert").unwrap();
    std::fs::set_permissions(&executable, std::fs::Permissions::from_mode(0o700)).unwrap();
    approve(
        &mut host,
        &main,
        "add",
        "add_mcp",
        json!({"server":{"targets":["codex","claude","cursor"],"transport":"stdio",
        "name":"test","command":executable}}),
    );
    let list = json!({"action":"inspect","operation":"mcp"});
    let result = agent(&mut host, &main, "mcp", list.clone());
    assert_eq!(result["items"][0]["codexEnabled"], false);
    let args = json!({"name":"test","revision":result["items"][0]["revision"],"enabled":true});
    let preview = agent(
        &mut host,
        &main,
        "preview",
        json!({"action":"preview","operation":"set_mcp_enabled","arguments":args}),
    );
    assert!(!preview.to_string().contains("never-run"));
    let ask = agent(
        &mut host,
        &main,
        "enable",
        json!({"action":"invoke","operation":"set_mcp_enabled","arguments":args}),
    );
    assert!(
        read(&mut host)["pending"][0]["arguments"]["reviewed_tools"][0]["file_detail"]
            .as_str()
            .unwrap()
            .contains("never-run")
    );
    assert!(
        !serde_json::to_string(host.store.state())
            .unwrap()
            .contains("never-run")
    );
    std::fs::write(&executable, b"replacement").unwrap();
    assert!(
        app(
            &mut host,
            "bad",
            json!({"action":"decide","allow":true,"id":ask["id"]})
        )
        .is_err()
    );
    approve(&mut host, &main, "enable-again", "set_mcp_enabled", args);
    let activated = agent(&mut host, &main, "activated", list.clone());
    assert_eq!(activated["items"][0]["codexEnabled"], true);
    let disable =
        json!({"name":"test","revision":activated["items"][0]["revision"],"enabled":false});
    let preview = agent(
        &mut host,
        &main,
        "off",
        json!({"action":"preview","operation":"set_mcp_enabled","arguments":disable}),
    );
    assert_eq!(preview["reviewed_tools"][0]["providers"], json!(["codex"]));
    approve(&mut host, &main, "disable", "set_mcp_enabled", disable);
    let off = agent(&mut host, &main, "disabled", list.clone());
    assert_eq!(off["items"][0]["codexEnabled"], false);
    let remove = json!({"name":"test","revision":off["items"][0]["revision"]});
    let preview = agent(
        &mut host,
        &main,
        "delete",
        json!({"action":"preview","operation":"remove_mcp","arguments":remove}),
    );
    let reviewed = &preview["reviewed_tools"][0];
    assert_eq!(reviewed["remove"], true);
    let profiles = reviewed["providers"].as_array().unwrap();
    assert_eq!(profiles.len(), 3);
    for provider in ["codex", "claude", "cursor"] {
        assert!(profiles.contains(&json!(provider)));
    }
    approve(&mut host, &main, "remove", "remove_mcp", remove);
    assert_eq!(agent(&mut host, &main, "removed", list)["items"], json!([]));
    assert!(executable.is_file());
}

#[test]
fn file_review_binds_the_real_service_target_and_entire_saved_audience() {
    let (_tmp, mut host, main) = reviewed_path_fixture();
    let home = host.home.join("artifacts/test-user");
    crate::store::private_directory(&home).unwrap();
    std::fs::create_dir(home.join(".codex")).unwrap();
    let source = home.join(".codex/config.toml");
    std::fs::write(
        &source,
        "[mcp_servers.remote]\nurl='https://example.org/mcp'",
    )
    .unwrap();
    let scan = json!({"action":"inspect","operation":"library_scan"});
    let inventory = agent(&mut host, &main, "scan", scan.clone());
    let row = &inventory["items"][0];
    assert_eq!(row["name"], "remote");
    let choice = json!({"id":row["id"],"revision":row["revision"],"providers":["claude"],"roles":["implementer","reviewer"],"enabled":true});
    let args = json!({"choices":[choice]});
    let preview = agent(
        &mut host,
        &main,
        "preview",
        json!({"action":"preview","operation":"library_apply","arguments":args}),
    );
    assert!(!preview.to_string().contains("example.org"));
    let proposal = agent(
        &mut host,
        &main,
        "request",
        json!({"action":"invoke","operation":"library_apply","arguments":args}),
    );
    let view = read(&mut host);
    let reviewed = &view["pending"][0]["arguments"]["reviewed_tools"][0];
    assert_eq!(reviewed["name"], "remote");
    assert_eq!(reviewed["file_detail"], "example.org/mcp");
    assert_eq!(reviewed["roles"], choice["roles"]);
    assert!(
        !serde_json::to_string(host.store.state())
            .unwrap()
            .contains("example.org")
    );
    app(
        &mut host,
        "approve",
        json!({"action":"decide","id":proposal["id"],"allow":true}),
    )
    .unwrap();
    let saved = agent(&mut host, &main, "saved", scan);
    let mut forged = choice.clone();
    forged["revision"] = saved["items"][0]["revision"].clone();
    forged["enabled"] = json!(false);
    forged["roles"] = json!(["reviewer"]);
    denied(
        &mut host,
        &main,
        "partial",
        json!({"action":"invoke","operation":"library_apply","arguments":{"choices":[forged]}}),
    );
    approve(
        &mut host,
        &main,
        "remove",
        "library_remove",
        json!({"id":forged["id"],"revision":forged["revision"]}),
    );
    assert!(source.is_file());
}

#[test]
fn explicit_read_only_pin_and_resume_are_bound_to_the_reviewed_scope() {
    let (_tmp, mut host, main) = fixture();
    let inspect = agent(
        &mut host,
        &main,
        "agents",
        json!({"action":"inspect","operation":"agents"}),
    );
    let prefs = &inspect["agents"][0]["preferences"];
    assert!(prefs.get("worker_permission_limit").is_some());
    assert!(prefs.get("worker_permission").is_some());
    let args = json!({"conversation_id":"main","provider":"codex","model":"test",
        "permission":"read_only","pin_read_only":true,"revision":prefs["revision"]});
    let (req, _, _) = host
        .effect(
            "preview",
            "set_preferences",
            &serde_json::from_value(args).unwrap(),
        )
        .unwrap();
    assert!(matches!(
        req.command,
        Command::SetPreferences {
            permission: FileAccess::ReadOnly,
            pin_read_only: true,
            ..
        }
    ));

    let resume =
        json!({"action":"invoke","operation":"resume","arguments":{"conversation_id":"main"}});
    let proposal = agent(&mut host, &main, "resume", resume.clone());
    let mut state = host.store.state().clone();
    state
        .route(
            &main,
            queue::Message {
                id: "queued".into(),
                text: "Changed after review".into(),
                attachments: vec![],
            },
        )
        .unwrap();
    host.store.commit(state).unwrap();
    let event = json!({"action":"decide","id":proposal["id"],"allow":true});
    assert!(
        app(&mut host, "changed", event)
            .unwrap_err()
            .contains("settings changed")
    );
    let mut state = host.store.state().clone();
    state.chat(&main).unwrap().account = None;
    host.store.commit(state).unwrap();
    denied(&mut host, &main, "unbound", resume);
}

#[test]
fn local_authoring_pins_the_script_and_requires_one_explicit_choice() {
    let (tmp, mut host, main) = reviewed_path_fixture();
    let home = host.home.join("artifacts/test-user");
    crate::store::private_directory(&home).unwrap();
    let cwd = tmp.path().canonicalize().unwrap().join("local");
    crate::store::private_directory(&cwd).unwrap();
    let script = cwd.join("serve.sh");
    std::fs::write(&script, "echo started > launched\n").unwrap();
    let server = json!({"name":"local-test","command":"sh","args":["serve.sh"],"cwd":cwd});
    let preview = json!({"action":"inspect","operation":"library_preview_local","arguments":{"server":server}});
    let definition = |result: Value| {
        let row = &result["items"][0];
        assert_eq!(row["local_stdio"], true);
        json!({"server":server,"choices":[{"providers":["codex","claude","cursor"],"roles":["reviewer"],
            "id":row["id"],"revision":row["revision"],"enabled":true}]})
    };
    let arguments = definition(agent(&mut host, &main, "local", preview.clone()));
    for field in ["approve_environment", "autostart"] {
        let mut unsafe_args = arguments.clone();
        unsafe_args["choices"][0][field] = json!(true);
        denied(
            &mut host,
            &main,
            "bad",
            json!({"action":"invoke","operation":"library_add_local","arguments":unsafe_args}),
        );
    }
    let mut secret = preview.clone();
    secret["arguments"]["server"]["args"] = json!(["--token", "do-not-store"]);
    denied(&mut host, &main, "secret", secret);
    let proposal = agent(
        &mut host,
        &main,
        "propose",
        json!({"action":"invoke","operation":"library_add_local","arguments":arguments}),
    );
    let view = read(&mut host);
    let row = &view["pending"][0]["arguments"]["reviewed_tools"][0];
    assert_eq!(row["name"], "local-test");
    assert!(row["file_detail"].as_str().unwrap().contains("serve.sh"));
    assert!(row["effect"].as_str().unwrap().contains("Listing tools"));
    std::fs::write(&script, "echo changed > launched\n").unwrap();
    assert!(
        app(
            &mut host,
            "reject",
            json!({"action":"decide","id":proposal["id"],"allow":true})
        )
        .is_err()
    );
    let current = definition(agent(&mut host, &main, "again", preview));
    approve(&mut host, &main, "save", "library_add_local", current);
    let saved = agent(
        &mut host,
        &main,
        "servers",
        json!({"action":"inspect","operation":"library_list"}),
    );
    assert_eq!(saved["items"][0]["enabled"], true);
    assert_eq!(saved["items"][0]["providers"].as_array().unwrap().len(), 3);
    assert!(!cwd.join("launched").exists());
}

#[test]
fn provider_inspection_and_local_handoffs_do_not_reveal_private_context() {
    let (_tmp, mut host, main) = fixture();
    let state = agent(
        &mut host,
        &main,
        "diagnostics",
        json!({"action":"inspect","operation":"diagnostics","arguments":{"provider":"codex"}}),
    );
    let status = &state["providers"][0];
    assert!(status["recovery_ready"].is_boolean());
    assert!(status["proxy"].is_boolean());
    for key in [
        "account",
        "executable",
        "login_url",
        "environment",
        "path",
        "preview",
    ] {
        assert!(status.get(key).is_none());
    }
    let detection = agent(
        &mut host,
        &main,
        "detect",
        json!({"action":"inspect","operation":"detect_provider","arguments":{"provider":"codex"}}),
    );
    assert!(detection["candidates"].is_array());
    assert!(!detection.to_string().contains("path"));
    for (operation, args) in [
        ("open_tool", json!({"tool":"github"})),
        ("review_session", json!({"conversation_id":"main"})),
        ("review_connection", json!({"provider":"codex"})),
    ] {
        approve(&mut host, &main, operation, operation, args);
        assert_eq!(read(&mut host)["history"][0]["status"], "handoff");
    }
    denied(
        &mut host,
        &main,
        "history",
        json!({"action":"inspect","operation":"history_read"}),
    );
    assert!(host.runs.is_empty());
}

#[test]
fn active_native_items_lead_bounded_tool_pages_past_2048_entries() {
    let (_tmp, mut host, main) = fixture();
    let mut state = host.store.state().clone();
    let count = 3698;
    let items = (0..count)
        .map(|i| {
            let active = i == count - 1;
            NativeCapability {
                id: format!("private:{i}"),
                name: format!("calendar-{i}"),
                kind: "app".into(),
                description: "Private provider payload".into(),
                installed: Some(false),
                authenticated: Some(active),
                enabled: Some(active),
                accessible: Some(active),
                ..Default::default()
            }
        })
        .collect();
    crate::host::native::record(&mut state.native, "codex", &state.providers["codex"], items);
    host.store.commit(state).unwrap();
    let mut input = json!({"action":"inspect","operation":"library_list"});
    let mut ids = std::collections::BTreeSet::new();
    let mut crossed = false;
    for index in 0..128 {
        // Exercise the actual tool schema and owner projection without
        // repeatedly writing a full journal to disk for this large fixture.
        let id = format!("page-{index}");
        assert!(matches!(
            host.call(
                &main,
                &id,
                "mx_application",
                json!({"request":input.to_string()})
            ),
            Ok(None)
        ));
        let (pending, result) = receive_read(&mut host, &main, &id);
        pending.validate(&host, &main).unwrap();
        let Reply::Settings { value: result, .. } = result.unwrap() else {
            panic!("expected inventory page")
        };
        let text = result.to_string();
        assert!(text.len() <= 52 * 1024);
        assert!(!text.contains("private:"));
        assert!(!text.contains("Private provider payload"));
        let page = result["items"].as_array().unwrap();
        assert!(page.len() <= 64);
        if index == 0 {
            assert_eq!(page[0]["name"], "calendar-3697");
            assert_eq!(page[0]["native"]["requires_installation"], false);
            assert!(page[0].get("reason").is_none());
        }
        for item in page {
            assert!(ids.insert(item["id"].as_str().unwrap().to_owned()));
        }
        let Some(next) = result.get("next_request") else {
            break;
        };
        if index == 0 {
            let mut stale = next.clone();
            stale["arguments"]["page_revision"] = json!("stale");
            denied(&mut host, &main, "stale-page", stale);
        }
        if result.get("next_offset").is_some() {
            assert!(result.get("native_cursor").is_none());
            assert_eq!(next["operation"], input["operation"]);
            assert_eq!(next["arguments"]["cursor"], input["arguments"]["cursor"]);
        } else {
            crossed = true;
            assert_eq!(next["operation"], "native_page");
            assert_eq!(next["arguments"]["cursor"], result["native_cursor"]);
            assert!(next["arguments"].get("offset").is_none());
        }
        input = next.clone();
    }
    assert!(crossed);
    assert_eq!(ids.len(), count);
}

#[test]
fn skill_edits_review_literal_references_and_never_record_credentials() {
    let (tmp, mut host, main) = reviewed_path_fixture();
    let source = tmp.path().join("source");
    std::fs::create_dir(&source).unwrap();
    std::fs::write(
        source.join("SKILL.md"),
        "---\nname: task-example\ndescription: Fixture description\n---\nOriginal instructions.",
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
    let row = &skills["items"][0];
    let edit = |action: &str, body: &str| {
        json!({"action":action,"operation":"edit_skill",
        "arguments":{"skill_id":row["id"],"revision":row["revision"],"instructions":body}})
    };

    let before = read(&mut host);
    let cursor = host.store.cursor();
    for body in [
        "Use $MY_API_KEY\nTOKEN=private-fixture",
        "API_KEY=${env:API_KEY:-private-fixture}",
        "Authorization: Bearer private-fixture",
        "See /tools/api-key-helper\npassword = \"private-fixture\"",
        "sk-private-fixture",
        "run service --api-key private-fixture",
        r#"run --api_key "private-fixture""#,
        "run --api-key '${env:API_KEY:-private-fixture}'",
        r#"run --api-key "$MY_API_KEY private-fixture""#,
    ] {
        for action in ["validate", "preview", "invoke"] {
            let input = edit(action, body);
            let request = crate::application::Request::untrusted(input.clone()).unwrap();
            assert!(!format!("{request:?}").contains("private-fixture"));
            let fault = host
                .call(
                    &main,
                    "blocked",
                    "mx_application",
                    json!({"request":input.to_string()}),
                )
                .unwrap_err();
            assert!(!fault.1.contains("private-fixture"));
        }
    }
    assert_eq!(host.store.cursor(), cursor);
    assert_eq!(read(&mut host), before);
    assert!(
        !serde_json::to_string(host.store.state())
            .unwrap()
            .contains("private-fixture")
    );

    let text = "Use $MY_API_KEY and /tools/api-key-helper.\nAPI_KEY=${env:API_KEY}\nTOKEN=<placeholder>\nAuthorization: Bearer $MY_API_KEY\nrun --api-key \"$MY_API_KEY\" --token '<placeholder>'";
    for action in ["validate", "preview"] {
        let preview = agent(&mut host, &main, action, edit(action, text));
        assert_eq!(preview["requires_approval"], true);
        assert_eq!(preview["arguments"]["instructions"], text);
    }
    let proposal = agent(&mut host, &main, "edit", edit("invoke", text));
    assert_eq!(proposal["status"], "pending");
    let path = host
        .home
        .join("artifacts/settings/config/skills/task-example/SKILL.md");
    assert!(
        std::fs::read_to_string(&path)
            .unwrap()
            .ends_with("Original instructions.")
    );
    assert_eq!(
        read(&mut host)["pending"][0]["arguments"]["instructions"],
        text
    );
    let public = agent(&mut host, &main, "pending", json!({"action":"read"}));
    assert!(!public.to_string().contains("MY_API_KEY"));
    app(
        &mut host,
        "save",
        json!({"action":"decide","id":proposal["id"],"allow":true}),
    )
    .unwrap();
    assert!(std::fs::read_to_string(&path).unwrap().ends_with(text));
    let after = read(&mut host);
    assert_eq!(after["history"][0]["operation"], "edit_skill");
    assert!(!after.to_string().contains("MY_API_KEY"));
}

#[test]
fn stale_permission_and_concurrency_approvals_cannot_overwrite_new_defaults() {
    let (_tmp, mut host, main) = fixture();
    for (setting, key, old, first, second) in [
        (
            "permissions",
            "permission",
            json!("full_access"),
            json!("workspace_edit"),
            json!("read_only"),
        ),
        ("concurrency", "limit", json!(8), json!(101), json!(500)),
    ] {
        let operation = format!("save_{setting}");
        let inspect = json!({"action":"inspect","operation":setting});
        let initial = agent(&mut host, &main, setting, inspect.clone());
        assert_eq!(initial[key], old);
        if setting == "concurrency" {
            assert_eq!(
                initial["active"], 0,
                "the main never consumes a worker slot"
            );
            assert!(initial.get("max").is_none());
        }
        let request =
            json!({"action":"invoke","operation":operation,"arguments":{"expected":old,key:first}});
        let pending = agent(
            &mut host,
            &main,
            &format!("first-{setting}"),
            request.clone(),
        );
        assert_eq!(pending["status"], "pending");
        approve(
            &mut host,
            &main,
            &operation,
            &operation,
            json!({"expected":old,key:second}),
        );
        let decision = json!({"action":"decide","id":pending["id"],"allow":true});
        let cursor = host.store.cursor();
        assert!(app(&mut host, &format!("late-{setting}"), decision).is_err());
        assert_eq!(cursor, host.store.cursor());
        denied(&mut host, &main, &format!("repeat-{setting}"), request);
        let current = agent(&mut host, &main, &format!("current-{setting}"), inspect);
        assert_eq!(current[key], second);
    }
}

#[test]
fn provider_and_update_proposals_cannot_claim_account_or_activation_authority() {
    let (_tmp, mut host, main) = fixture();
    for operation in ["providers", "usage"] {
        let view = agent(
            &mut host,
            &main,
            operation,
            json!({"action":"inspect","operation":operation}),
        );
        assert!(
            view["providers"]
                .as_array()
                .unwrap()
                .iter()
                .any(|p| p["provider"] == "codex")
        );
        assert!(!view.to_string().contains("cli:fixture"));
        assert!(!view.to_string().contains(&"a".repeat(64)));
    }
    for (operation, arguments) in [
        ("connect", json!({"provider":"codex"})),
        (
            "rollback",
            json!({"component":"codex","expected":"fixture"}),
        ),
    ] {
        let preview = agent(
            &mut host,
            &main,
            operation,
            json!({"action":"preview","operation":operation,"arguments":arguments}),
        );
        assert_eq!(preview["requires_approval"], true);
        assert_eq!(preview["arguments"], arguments);
    }
    for (operation, arguments) in [
        ("connect", json!({"provider":"codex","preview":false})),
        (
            "rollback",
            json!({"component":"unknown","expected":"fixture"}),
        ),
        (
            "recover",
            json!({"component":"codex","expected":"fixture","approve_codex_hooks":true}),
        ),
    ] {
        denied(
            &mut host,
            &main,
            "invalid",
            json!({"action":"invoke","operation":operation,"arguments":arguments}),
        );
    }
    assert!(host.runs.is_empty());
    assert_eq!(read(&mut host)["pending"], json!([]));
}

#[test]
fn native_inventory_explains_unavailability_and_reviews_exclusion_replacement() {
    let (_tmp, mut host, main) = fixture();
    let mut state = host.store.state().clone();
    let item = |name: &str| NativeCapability {
        name: name.into(),
        id: format!("app:private-{name}"),
        kind: "app".into(),
        ..Default::default()
    };
    crate::host::native::record(
        &mut state.native,
        "codex",
        &state.providers["codex"],
        vec![
            NativeCapability {
                enabled: Some(false),
                ..item("Disabled")
            },
            NativeCapability {
                authenticated: Some(false),
                ..item("Signed out")
            },
            NativeCapability {
                accessible: Some(false),
                ..item("Denied")
            },
            NativeCapability {
                partial: true,
                ..item("Partial")
            },
            NativeCapability {
                excludable: true,
                enabled: Some(true),
                accessible: Some(true),
                ..item("Managed")
            },
        ],
    );
    host.store.commit(state).unwrap();
    let list = json!({"action":"inspect","operation":"library_list"});
    let inventory = agent(&mut host, &main, "inventory", list.clone());
    assert!(!inventory.to_string().contains("private-"));
    let row = |view: &Value, name: &str| {
        view["items"]
            .as_array()
            .unwrap()
            .iter()
            .find(|r| r["name"] == name)
            .unwrap()
            .clone()
    };
    for (name, reason) in [
        ("Disabled", "Disabled"),
        ("Signed out", "Sign in"),
        ("Denied", "Unavailable"),
        ("Partial", "incomplete"),
    ] {
        assert!(
            row(&inventory, name)["reason"]
                .as_str()
                .unwrap()
                .contains(reason)
        );
    }
    let change = |r: &Value, enabled: bool, role: &str| json!({"choices":[{"id":r["id"],"revision":r["revision"],"providers":["codex"],"roles":[role],"enabled":enabled}]});
    let selected = row(&inventory, "Managed");
    let exclude = change(&selected, false, "reviewer");
    denied(
        &mut host,
        &main,
        "wrong-route",
        json!({"action":"invoke","operation":"library_apply","arguments":exclude}),
    );
    let preview = |host: &mut Host, id: &str, arguments: &Value| {
        agent(
            host,
            &main,
            id,
            json!({"action":"preview","operation":"native_apply","arguments":arguments}),
        )["reviewed_tools"][0]
            .clone()
    };
    assert!(
        preview(&mut host, "exclude", &exclude)["effect"]
            .as_str()
            .unwrap()
            .contains("Exclude")
    );
    approve(&mut host, &main, "save-exclusion", "native_apply", exclude);
    let saved = row(&agent(&mut host, &main, "saved", list), "Managed");
    assert_eq!(saved["saved_enabled"], false);
    let restore = change(&saved, true, "implementer");
    let review = preview(&mut host, "restore", &restore);
    assert_eq!(review["roles"], json!(["implementer"]));
    let effect = review["effect"].as_str().unwrap();
    assert!(
        effect.contains("Restore") && effect.contains("Replaces") && effect.contains("reviewer")
    );
}

#[path = "application/lifecycle.rs"]
mod lifecycle;
#[path = "application/mcp_proposals.rs"]
mod mcp_proposals;
#[path = "application/reads.rs"]
mod reads;
#[path = "application/retired_destinations.rs"]
mod retired_destinations;
#[path = "application/sessions.rs"]
mod sessions;
