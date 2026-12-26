use super::*;
use crate::application::{WORKER_MCP, WORKERS};

fn change(host: &mut Host, id: &str, key: &str, enabled: bool) {
    let revision = read(host)["revision"].clone();
    app(
        host,
        id,
        json!({"action":"set","revision":revision,"values":{(key):enabled}}),
    )
    .unwrap();
}

#[test]
fn fresh_access_is_limited_to_ordinary_preferences_and_never_regranted_on_upgrade() {
    let (_tmp, mut host, main) = fixture();
    register(&mut host);
    let values = &read(&mut host)["values"];
    assert_eq!(values[WORKERS], true);
    assert_eq!(values[WORKER_MCP], false);
    assert_eq!(values[crate::application::CLI], false);
    call(
        &mut host,
        &main,
        "assign",
        "mx_delegate",
        json!({"items":[{"id":"reader","name":"Reader","role":"researcher","text":"Read"}]}),
    );
    let target = host.store.state().tree.children(&main).unwrap().remove(0);
    let child = start(&mut host, target);
    let saved = agent(
        &mut host,
        &child,
        "edit",
        json!({"action":"set","revision":1,"values":{"chat.text_size":19}}),
    );
    assert_eq!(saved["status"], "applied");
    let request = agent(
        &mut host,
        &child,
        "ask",
        json!({"action":"set","revision":2,"values":{"notifications.enabled":false}}),
    );
    assert_eq!(request["status"], "pending");
    assert_eq!(read(&mut host)["values"]["notifications.enabled"], true);
    change(&mut host, "opt-out", WORKERS, false);
    let mut restored: State = serde_json::from_value(json!(host.store.state())).unwrap();
    restored.restore_application_reviews();
    host.store.commit(restored).unwrap();
    app(
        &mut host,
        "upgrade",
        json!({"action":"register","schema":{},"values":{}}),
    )
    .unwrap();
    assert_eq!(read(&mut host)["values"][WORKERS], false);
    denied(&mut host, &child, "read", json!({"action":"read"}));

    let mut legacy = json!(host.store.state());
    legacy.as_object_mut().unwrap().remove("application");
    let restored: State = serde_json::from_value(legacy).unwrap();
    assert_eq!(json!(restored.application)["values"][WORKERS], false);
}

#[test]
fn upgraded_worker_preferences_do_not_grant_server_authority() {
    let (_tmp, mut host, _main) = fixture();
    register(&mut host);
    change(&mut host, "old-access", WORKERS, true);
    let mut state = host.store.state().clone();
    let mut legacy = json!(state.application);
    for field in ["schema", "values"] {
        legacy[field].as_object_mut().unwrap().remove(WORKER_MCP);
    }
    state.application = serde_json::from_value(legacy.clone()).unwrap();
    state.restore_application_reviews();
    assert_eq!(json!(state.application)["values"][WORKER_MCP], false);
    // The app can also register before a legacy image has been backfilled.
    state.application = serde_json::from_value(legacy).unwrap();
    host.store.commit(state).unwrap();
    app(
        &mut host,
        "upgrade",
        json!({"action":"register","schema":{
        "chat.text_size":{"type":"integer","min":10,"max":24,"default":14}
    },"values":{"chat.text_size":18}}),
    )
    .unwrap();
    let upgraded = read(&mut host);
    assert_eq!(upgraded["values"][WORKERS], true);
    assert_eq!(upgraded["values"][WORKER_MCP], false);
    assert_eq!(upgraded["values"]["chat.text_size"], 16);
    change(&mut host, "opt-in", WORKER_MCP, true);
    assert_eq!(read(&mut host)["values"][WORKER_MCP], true);
}

#[test]
fn worker_registration_is_an_opt_in_review_not_an_inventory_or_activation_grant() {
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
    let server = json!({"name":"notebook","targets":["codex"],"transport":"http","url":"https://example.org/service"});
    let request = json!({"action":"invoke","operation":"add_mcp","arguments":{"server":server}});
    change(&mut host, "opt-out", WORKERS, false);
    let grant = json!({"action":"set","revision":2,"values":{(WORKER_MCP):true}});
    assert!(app(&mut host, "premature", grant).is_err());
    change(&mut host, "preferences", WORKERS, true);
    denied(&mut host, &child, "without-grant", request.clone());
    denied(
        &mut host,
        &child,
        "self-grant",
        json!({"action":"set","revision":3,"values":{(WORKER_MCP):true}}),
    );
    change(&mut host, "grant", WORKER_MCP, true);
    let view = agent(
        &mut host,
        &child,
        "operations",
        json!({"action":"discover"}),
    );
    assert_eq!(
        view["inspections"],
        json!({"library_preview_local":"server"})
    );
    assert_eq!(view["operations"].as_array().unwrap().len(), 2);
    for op in ["mcp", "library_list", "library_preview_edit_local"] {
        denied(
            &mut host,
            &child,
            "read",
            json!({"action":"inspect","operation":op}),
        );
    }
    let mut active = request.clone();
    active["arguments"]["server"]["enable_codex"] = json!(true);
    denied(&mut host, &child, "active", active);
    let pending = agent(&mut host, &child, "pending", request.clone());
    assert_eq!(pending["status"], "pending");
    assert_eq!(
        read(&mut host)["pending"][0]["requester_id"],
        child.conversation_id
    );
    let decision = json!({"action":"decide","allow":true,"id":pending["id"]});
    denied(&mut host, &child, "self-approve", decision.clone());
    change(&mut host, "revoke", WORKER_MCP, false);
    denied(&mut host, &child, "pending", request.clone());
    assert!(app(&mut host, "old-decision", decision).is_err());
    assert_eq!(read(&mut host)["history"][1]["status"], "revoked");
    change(&mut host, "restore", WORKER_MCP, true);
    approve(
        &mut host,
        &child,
        "approved",
        "add_mcp",
        json!({"server":server}),
    );
    let inventory = settings::mcp_inventory(&host.home).unwrap();
    let row = &inventory["servers"][0];
    assert_eq!(row["codexEnabled"], false);
    denied(
        &mut host,
        &child,
        "edit",
        json!({"action":"invoke","operation":"edit_mcp",
        "arguments":{"name":"notebook","revision":row["revision"],"server":server}}),
    );
    change(&mut host, "disable", WORKERS, false);
    change(&mut host, "return", WORKERS, true);
    assert_eq!(read(&mut host)["values"][WORKER_MCP], false);
    denied(&mut host, &child, "no-revival", request);
}

#[test]
fn worker_preview_keeps_the_leaf_identity_and_never_grants_settings_access() {
    let (_tmp, mut host, main) = fixture();
    register(&mut host);
    crate::store::private_directory(&host.home.join("artifacts/test-user")).unwrap();
    call(
        &mut host,
        &main,
        "delegate",
        "mx_delegate",
        json!({"items":[{"id":"helper","name":"Helper","role":"researcher","text":"Review"}]}),
    );
    let target = host.store.state().tree.children(&main).unwrap().remove(0);
    let child = start(&mut host, target);
    let server = json!({"name":"notes","command":"cat","args":["-n"]});
    let preview = json!({"action":"inspect","operation":"library_preview_local",
        "arguments":{"server":server}});
    change(&mut host, "preferences", WORKERS, true);
    denied(&mut host, &child, "without-consent", preview.clone());
    change(&mut host, "opt-in", WORKER_MCP, true);
    let direct = json!({"v":VERSION,"id":"direct","target":child,"op":"settings",
        "action":{"kind":"library_preview_local","server":server}});
    assert!(Request::decode(&serde_json::to_vec(&direct).unwrap()).is_err());
    denied(
        &mut host,
        &child,
        "inventory",
        json!({"action":"inspect","operation":"library_list"}),
    );
    let mut oversized = preview.clone();
    oversized["arguments"]["server"]["args"] = json!(["x".repeat(32 * 1024)]);
    denied(&mut host, &child, "oversized", oversized);
    let mut scoped = preview.clone();
    scoped["arguments"]["project_id"] = json!("unrelated");
    denied(&mut host, &child, "project", scoped);
    let mut protected = preview.clone();
    protected["arguments"]["server"]["env_vars"] = json!(["PRIVATE_INPUT"]);
    denied(&mut host, &child, "inputs", protected);
    let reply = agent(&mut host, &child, "preview", preview.clone());
    assert!(reply["items"][0].get("args").is_none());
    let row = &reply["items"][0];
    assert_eq!(row["name"], "notes");
    assert_eq!(row["local_stdio"], true);
    let request = json!({"action":"invoke","operation":"library_add_local","arguments":{
        "server":server,"choices":[{"providers":["codex"],"roles":["orchestrator"],
        "id":row["id"],"revision":row["revision"],"enabled":true}]}});
    let proposal = agent(&mut host, &child, "proposal", request);
    assert_eq!(proposal["status"], "pending");
    let review = read(&mut host);
    let pending = &review["pending"][0];
    assert_eq!(pending["requester_id"], child.conversation_id);
    assert_eq!(pending["id"], proposal["id"]);
    assert_eq!(
        pending["arguments"]["reviewed_tools"][0]["revision"],
        row["revision"]
    );
    let catalog = host.home.join("artifacts/settings/tools-v1.json");
    assert!(!catalog.exists());
    app(
        &mut host,
        "allow",
        json!({"action":"decide","id":proposal["id"],"allow":true}),
    )
    .unwrap();
    assert!(catalog.exists());
    let mut later = preview.clone();
    later["arguments"]["server"]["name"] = json!("another");
    assert!(matches!(
        host.call(
            &child,
            "late",
            "mx_application",
            json!({"request":later.to_string()})
        ),
        Ok(None)
    ));
    let (read, result) = receive_read(&mut host, &child, "late");
    change(&mut host, "revoke", WORKER_MCP, false);
    assert!(read.accept(&mut host, &child, result).is_err());
    denied(&mut host, &child, "preview", preview);
}

#[test]
fn managed_replacement_rechecks_ownership_and_clears_activation_across_pages() {
    let (_tmp, mut host, main) = fixture();
    let mut server = json!({"name":"zeta","targets":["codex"],"transport":"http","url":"https://example.org/old"});
    approve(&mut host, &main, "add", "add_mcp", json!({"server":server}));
    // Create a long prefix of unrelated entries in this disposable receipt.
    let path = host.home.join("artifacts/settings/config/mcp.json");
    let mut registry: Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    let original = registry["zeta"].clone();
    for n in 0..513 {
        registry[format!("earlier-{n}")] = original.clone();
    }
    std::fs::write(&path, serde_json::to_vec(&registry).unwrap()).unwrap();
    let first = inspection::Settings::capture(&host)
        .execute(&SettingsAction::Mcp, "page")
        .unwrap();
    assert!(first["cursor"].is_string());
    assert!(
        !first["servers"]
            .as_array()
            .unwrap()
            .iter()
            .any(|row| row["name"] == "zeta")
    );
    approve(
        &mut host,
        &main,
        "enable",
        "set_mcp_enabled",
        json!({"name":"zeta","revision":original["revision"],"enabled":true}),
    );
    let saved =
        || serde_json::from_slice::<Value>(&std::fs::read(&path).unwrap()).unwrap()["zeta"].clone();
    let old = saved();
    assert!(old["codex_approval"].is_string());
    server["url"] = json!("https://example.org/replacement");
    let args = json!({"name":"zeta","revision":old["revision"],"server":server});
    let mut bad = args.clone();
    bad["server"]["enable_codex"] = json!(true);
    denied(
        &mut host,
        &main,
        "automatic",
        json!({"action":"invoke","operation":"edit_mcp","arguments":bad}),
    );
    let preview = agent(
        &mut host,
        &main,
        "preview",
        json!({"action":"preview","operation":"edit_mcp","arguments":args}),
    );
    assert_eq!(preview["requires_approval"], true);
    assert!(!preview.to_string().contains("example.org"));
    let stale = agent(
        &mut host,
        &main,
        "pending",
        json!({"action":"invoke","operation":"edit_mcp","arguments":args}),
    );
    assert_eq!(saved(), old);
    let pending = read(&mut host);
    assert_eq!(
        pending["pending"][0]["arguments"]["reviewed_tools"][0]["file_detail"],
        server["url"]
    );
    approve(&mut host, &main, "edit", "edit_mcp", args);
    let current = saved();
    assert_ne!(current["revision"], old["revision"]);
    assert!(current["codex_approval"].is_null());
    assert!(
        app(
            &mut host,
            "obsolete",
            json!({"action":"decide","allow":true,"id":stale["id"]})
        )
        .is_err()
    );
    approve(
        &mut host,
        &main,
        "remove",
        "remove_mcp",
        json!({"name":"zeta","revision":current["revision"]}),
    );
    assert!(saved().is_null());
}

#[test]
fn local_replacement_binds_original_and_preview_without_transferring_access() {
    let (_tmp, mut host, main) = fixture();
    crate::store::private_directory(&host.home.join("artifacts/test-user")).unwrap();
    let server = json!({"name":"notes","command":"cat"});
    let preview = agent(
        &mut host,
        &main,
        "add-preview",
        json!({"action":"inspect","operation":"library_preview_local","arguments":{"server":server}}),
    );
    let row = &preview["items"][0];
    let mut choice = json!({"id":row["id"],"revision":row["revision"],"providers":["codex"],"roles":["reviewer"],"enabled":true});
    approve(
        &mut host,
        &main,
        "add",
        "library_add_local",
        json!({"server":server,"choices":[choice]}),
    );
    let inspect = json!({"action":"inspect","operation":"library_list"});
    let list = agent(&mut host, &main, "list", inspect.clone());
    let original = &list["items"][0];
    let mut args = json!({"id":original["id"],"revision":original["revision"],"server":{"name":"notes","command":"cat","args":["-n"]}});
    let result = agent(
        &mut host,
        &main,
        "edit-preview",
        json!({"action":"inspect","operation":"library_preview_edit_local","arguments":args}),
    );
    choice["revision"] = result["items"][0]["revision"].clone();
    choice["enabled"] = json!(false);
    args["choices"] = json!([choice]);
    for (key, value) in [
        ("enabled", json!(true)),
        ("roles", json!(["implementer"])),
        ("revision", original["revision"].clone()),
        ("autostart", json!(true)),
    ] {
        let mut forged = args.clone();
        forged["choices"][0][key] = value;
        denied(
            &mut host,
            &main,
            key,
            json!({"action":"invoke","operation":"library_edit_local","arguments":forged}),
        );
    }
    let request = json!({"action":"invoke","operation":"library_edit_local","arguments":args});
    let stale = agent(&mut host, &main, "pending", request.clone());
    let pending = read(&mut host);
    let reviewed = &pending["pending"][0]["arguments"]["reviewed_tools"][0];
    assert_eq!(reviewed["prior_revision"], original["revision"]);
    assert_eq!(reviewed["revision"], choice["revision"]);
    assert_eq!(reviewed["enabled"], false);
    approve(&mut host, &main, "edit", "library_edit_local", args);
    let updated = agent(&mut host, &main, "updated", inspect);
    let row = &updated["items"][0];
    assert_eq!(row["id"], original["id"]);
    assert_ne!(row["revision"], original["revision"]);
    assert_eq!(row["enabled"], false);
    assert_eq!(row["saved_enabled"], false);
    assert!(
        app(
            &mut host,
            "stale-decision",
            json!({"action":"decide","allow":true,"id":stale["id"]})
        )
        .is_err()
    );
    denied(&mut host, &main, "stale", request);
}
