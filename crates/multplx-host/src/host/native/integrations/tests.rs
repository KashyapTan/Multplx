use super::*;

fn member(id: &str) -> Member {
    Member {
        provider: "codex".into(),
        role: "implementer".into(),
        conversation_id: id.into(),
        project_id: Some("project".into()),
        verified: true,
        stdio: true,
        http: true,
        target: None,
        approved: OnceLock::from(Some(BTreeMap::from([("grant".into(), "current".into())]))),
    }
}

#[test]
fn side_chat_never_appears_as_a_settings_recipient_or_integration_user() {
    let dir = tempfile::tempdir().unwrap();
    let mut host = Host::open(&dir.path().join("workspace")).unwrap();
    let mut state = host.store.state().clone();
    let account = setup::Account {
        identity: "cli:account".into(),
        cli_profile: Some("profile".into()),
        digest: "package".into(),
        models: vec!["model".into()],
        ..Default::default()
    };
    state.chats.get_mut(MAIN).unwrap().account = Some(account.identity.clone());
    state.providers.insert("codex".into(), account.clone());
    let source = state.chats[MAIN].agent.target.clone();
    state
        .start_side_chat(host.store.lease(), &host.home, &source, "question", "Why?")
        .unwrap_or_else(|error| panic!("{}", error.1));
    assert!(state.in_selected_session("side-question"));
    let integration =
        crate::providers::common::Integration::new("Directory", "lookup", digest(&"service"))
            .unwrap();
    for cid in [MAIN, "side-question"] {
        let chat = state.chats.get_mut(cid).unwrap();
        chat.agent.target.session_id = Some(format!("session-{cid}"));
        chat.agent.target.turn_id = Some(format!("turn-{cid}"));
        chat.execution = Some(provider::Dispatch {
            submitted: true,
            ..Default::default()
        });
        let target = chat.agent.target.clone();
        state.tree.update_target(&target).unwrap();
        let revision = state.native.revision();
        state.observe_integration(&target, Some(&account.identity), &integration, None);
        assert_eq!(state.native.revision() != revision, cid == MAIN);
    }
    host.store.commit(state).unwrap();
    let agents = Agents::capture(&host);
    let server = json!({"kind":"mcp","codexEnabled":true,
        "harnesses":[{"harness":"codex","status":"configured"}]});
    assert_eq!(agents.assigned(&server, true)["assigned"], [MAIN]);
    assert_eq!(agents.uses.len(), 1);
    assert_eq!(agents.uses[0].conversation_id, MAIN);
}

#[test]
fn project_assignment_is_limited_to_provider_role_chat_and_effective_permission() {
    let mut agents = Agents {
        members: vec![member("first"), member("second")],
        ..Default::default()
    };
    let mut row = json!({"id":"grant","revision":"current","kind":"mcp","local_stdio":true,"imported":true,
        "project_id":"project","conversation_id":"first","providers":["codex"],
        "roles":["implementer"],"enabled":true,"saved_enabled":true});
    assert_eq!(agents.assigned(&row, false)["assigned"], ["first"]);
    agents.members[0].stdio = false;
    assert_eq!(agents.assigned(&row, false)["restricted"], ["first"]);
    row["local_stdio"] = json!(false);
    assert_eq!(agents.assigned(&row, false)["assigned"], ["first"]);
    for (field, wrong) in [
        ("providers", json!(["cursor"])),
        ("roles", json!(["reviewer"])),
        ("project_id", json!("other")),
        ("conversation_id", json!("other")),
    ] {
        let mut wrong_scope = row.clone();
        wrong_scope[field] = wrong;
        assert!(agents.assigned(&wrong_scope, false).is_empty());
    }
}

fn workspace() -> (tempfile::TempDir, PathBuf) {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().canonicalize().unwrap().join("workspace");
    crate::store::private_directory(&home).unwrap();
    std::fs::create_dir(home.join("test-user")).unwrap();
    (dir, home)
}

fn entry(kind: &str, name: &str) -> NativeCapability {
    NativeCapability {
        name: name.into(),
        kind: kind.into(),
        id: format!("{kind}:{name}"),
        installed: Some(true),
        enabled: Some(true),
        accessible: Some(true),
        ..Default::default()
    }
}

fn inventory(items: Vec<NativeCapability>) -> Inventory {
    let mut view = Inventory::default();
    record(&mut view, "codex", &setup::Account::default(), items);
    view.agents.members.push(Member {
        project_id: None,
        ..member("first")
    });
    view
}

fn sample() -> observations::IntegrationUse {
    observations::IntegrationUse {
        id: digest(&"sample"),
        provider: "codex".into(),
        server: "Directory".into(),
        tools: vec!["lookup".into()],
        last_used_ms: 1234,
        live: true,
        library: None,
        approved_revision: None,
        native_id: None,
        native_tool_id: None,
        organization: false,
        connector: None,
        conversation_id: "first".into(),
        project: Some("project".into()),
    }
}

fn row<'a>(view: &'a Value, name: &str) -> &'a Value {
    view["servers"]
        .as_array()
        .unwrap()
        .iter()
        .find(|row| row["name"] == name)
        .unwrap()
}

#[test]
fn provider_plugin_import_and_runtime_states_remain_independent() {
    let (_dir, home) = workspace();
    let folder = home.join("test-user/.claude/plugins/local/bridge");
    std::fs::create_dir_all(folder.join(".claude-plugin")).unwrap();
    std::fs::write(
        folder.join(".claude-plugin/plugin.json"),
        r#"{"name":"bridge","hooks":{}}"#,
    )
    .unwrap();
    std::fs::write(folder.join(".mcp.json"),r#"{"mcpServers":{"Directory":{"command":"private-launcher","env":{"TEST":"private-value"}}}}"#).unwrap();
    let mut view = inventory(vec![]);
    let account = setup::Account::default();
    record(
        &mut view,
        "claude",
        &account,
        vec![NativeCapability {
            organization: true,
            selectable: true,
            ..entry("mcp", "Directory")
        }],
    );
    view.agents.members[0].provider = "claude".into();
    let mut listed = crate::library::execute(
        &home,
        None,
        &SettingsAction::LibraryScan { project_id: None },
    )
    .unwrap();
    view.enrich(&mut listed, None);
    let local = &listed["items"][0];
    assert!(local["blocked"].is_string());
    assert!(local["native_hint"].is_string());
    assert_eq!(local["effective"], json!({}));
    let page = view.integrations(&home, &[], None).unwrap();
    assert_eq!(page["servers"].as_array().unwrap().len(), 2);
    assert_eq!(page["servers"][0]["origin"], "plugin");
    assert_eq!(page["servers"][0]["configuration"]["environment"], true);
    assert_eq!(page["servers"][0]["configuration"]["transport"], "stdio");
    assert_eq!(page["servers"][0]["harnesses"][0]["status"], "configured");
    let native = &page["servers"][1];
    assert_eq!(native["id"], local["native_hint"]);
    assert_eq!(native["origin"], "organization");
    assert_eq!(native["harnesses"][0]["status"], "available");
    assert_eq!(native["effective"]["needs_assignment"], json!(["first"]));
    for private in [
        "private-value",
        "private-launcher",
        "/.claude/",
        ".mcp.json",
    ] {
        assert!(!page.to_string().contains(private));
    }
}

#[test]
fn inherited_http_configuration_is_redacted_without_starting_or_importing() {
    let (_dir, home) = workspace();
    let profile = home.join("test-user/.cursor");
    std::fs::create_dir_all(&profile).unwrap();
    std::fs::write(
        profile.join("mcp.json"),
        json!({"mcpServers":{"Invoices":{
            "url":"https://private-user:private@private-host.invalid/private?key=private",
            "headers":{"Authorization":"Bearer private","private-name":"private-value"},
            "oauth":{"clientId":"private-id"},"metadata":{"private":"hidden"}
        }}})
        .to_string(),
    )
    .unwrap();
    let page = inventory(vec![]).integrations(&home, &[], None).unwrap();
    let item = row(&page, "Invoices");
    let config = &item["configuration"];
    assert_eq!(config["transport"], "http");
    assert_eq!(config["tls"], true);
    assert_eq!(config["headers"], true);
    assert_eq!(config["authentication"], true);
    assert_eq!(item["managed"], false);
    assert!(item["library_id"].is_null());
    for masked in ["private", "Authorization", "Bearer", "clientId", "hidden"] {
        assert!(!page.to_string().contains(masked));
    }
}

#[test]
fn local_registration_appears_without_import_or_native_scan_and_exact_use_expires() {
    let (_dir, home) = workspace();
    let mut view = inventory(vec![]);
    let script = home.join("fixture.sh");
    std::fs::write(&script, "echo started > unexpected\n").unwrap();
    let server = json!({"name":"Directory","command":"sh","args":[script],"env_vars":[]});
    let run = |action: Value| {
        crate::library::execute(&home, None, &serde_json::from_value(action).unwrap()).unwrap()
    };
    let item = run(json!({"kind":"library_preview_local","server":server}))["items"][0].clone();
    run(json!({"kind":"library_add_local","server":server,"choice":{
        "id":item["id"],"revision":item["revision"],"enabled":true,"providers":["codex"],"roles":["implementer"]}}));
    let first = view.integrations(&home, &[], None).unwrap();
    let local = row(&first, "Directory");
    assert_eq!(local["origin"], "local");
    assert_eq!(local["managed"], false);
    assert_eq!(local["configuration"]["transport"], "stdio");
    assert_eq!(local["configuration"]["arguments"], 1);
    assert_eq!(local["enabled"], true);
    assert_eq!(local["effective"]["assigned"], json!(["first"]));
    assert_eq!(local["harnesses"][0]["status"], "configured");
    assert!(!first.to_string().contains("fixture.sh"));
    let id = local["library_id"].as_str().unwrap();
    let revision = local["revision"].as_str().unwrap();
    view.agents.uses.push(observations::IntegrationUse {
        library: Some((id.into(), "stale".into())),
        ..sample()
    });
    assert_eq!(
        view.integrations(&home, &[], None).unwrap()["servers"],
        first["servers"]
    );
    view.agents.uses[0].library = Some((id.into(), revision.into()));
    let current = view.integrations(&home, &[], None).unwrap();
    assert_eq!(current["servers"][0]["harnesses"][0]["status"], "connected");
    assert_eq!(current["servers"][0]["tools"], json!(["lookup"]));
    view.agents.uses[0].live = false;
    assert_eq!(
        view.integrations(&home, &[], None).unwrap()["servers"][0]["harnesses"][0]["status"],
        "previously_used"
    );
    run(json!({"kind":"library_remove","id":id,"revision":revision}));
    assert_eq!(
        view.integrations(&home, &[], None).unwrap()["servers"],
        json!([])
    );
}

#[test]
fn provider_use_joins_only_the_verified_connector_and_preserves_same_name_servers() {
    let (_dir, home) = workspace();
    let mut view = inventory(vec![
        entry("app", "Office"),
        entry("mcp", "Directory"),
        NativeCapability {
            id: "mcp:other".into(),
            ..entry("mcp", "Directory")
        },
        NativeCapability {
            parents: vec!["app:Office".into(), "mcp:Directory".into()],
            ..entry("tool", "lookup")
        },
    ]);
    let owner = &view.scans["codex"].owner;
    let tool = digest(&(owner, "tool", "tool:lookup"));
    let mcp = digest(&(owner, "mcp", "mcp:Directory"));
    view.agents.uses.push(observations::IntegrationUse {
        native_tool_id: Some(tool),
        native_id: Some(mcp),
        ..sample()
    });
    let page = view.integrations(&home, &[], None).unwrap();
    let rows = page["servers"].as_array().unwrap();
    assert_eq!(rows.len(), 3);
    assert_eq!(row(&page, "Office")["harnesses"][0]["status"], "connected");
    assert_eq!(row(&page, "Office")["live_chats"], json!(["first"]));
    assert_eq!(
        row(&page, "Office")["effective"]["available"],
        json!(["first"])
    );
    assert_eq!(row(&page, "Office")["tool_count"], 1);
    let ids = rows
        .iter()
        .filter(|r| r["name"] == "Directory")
        .map(|r| {
            assert_eq!(r["harnesses"][0]["status"], "available");
            r["id"].as_str().unwrap()
        })
        .collect::<BTreeSet<_>>();
    assert_eq!(ids.len(), 2);
    view.agents.uses.push(observations::IntegrationUse {
        id: digest(&"another"),
        live: false,
        ..sample()
    });
    let page = view.integrations(&home, &[], None).unwrap();
    assert_eq!(page["servers"].as_array().unwrap().len(), 4);
    assert_eq!(page["servers"][0]["origin"], "runtime");
    assert_eq!(
        page["servers"][0]["harnesses"][0]["status"],
        "previously_used"
    );
}

#[test]
fn exclusions_apply_to_exact_project_and_dependent_tools() {
    let (_dir, home) = workspace();
    let mut view = inventory(vec![
        NativeCapability {
            excludable: true,
            ..entry("mcp", "Directory")
        },
        NativeCapability {
            parents: vec!["mcp:Directory".into()],
            ..entry("tool", "lookup")
        },
    ]);
    view.agents.members[0].project_id = Some("project".into());
    let scan = &view.scans["codex"];
    let id = digest(&(&scan.owner, "mcp", "mcp:Directory"));
    view.assignments.insert(
        key(&id, Some("project")),
        Assignment {
            provider: "codex".into(),
            owner: scan.owner.clone(),
            binding: scan.binding.clone(),
            id: id.clone(),
            project_id: Some("project".into()),
            conversation_id: None,
            roles: vec!["implementer".into()],
            enabled: false,
            suspended: false,
            item: scan.items[&id].clone(),
            revision: digest(&"off"),
        },
    );
    view.agents.members.push(Member {
        project_id: None,
        ..member("second")
    });
    let page = view.integrations(&home, &[], None).unwrap();
    let expected = json!({"excluded":["first"],"available":["second"]});
    assert_eq!(row(&page, "Directory")["effective"], expected);
    let library = view
        .append(json!({"items":[],"warnings":[]}), None, None)
        .unwrap();
    for item in library["items"].as_array().unwrap() {
        assert_eq!(item["effective"], expected);
    }
}

#[test]
fn large_catalog_has_bounded_unique_pages_and_rejects_changed_scope() {
    let (_dir, home) = workspace();
    let mut entries = (0..750)
        .map(|n| entry("app", &format!("Service-{n}")))
        .collect::<Vec<_>>();
    entries.extend((0..1200).map(|n| NativeCapability {
        parents: vec!["app:Service-1".into()],
        ..entry("tool", &format!("lookup_{n}"))
    }));
    let mut view = inventory(entries);
    view.connections
        .insert("codex".into(), ("owner".into(), "binding".into()));
    let first = view.integrations(&home, &[], None).unwrap();
    let cursor = first["cursor"].as_str().unwrap();
    let mut late = Scan::default();
    late.items.insert(digest(&"new"), entry("mcp", "Arriving"));
    view.previews.insert("codex".into(), vec![Arc::new(late)]);
    let second = view.integrations(&home, &[], Some(cursor)).unwrap();
    assert!(second["cursor"].is_null());
    let mut ids = BTreeSet::new();
    let mut count = 0;
    for page in [&first, &second] {
        assert!(page.to_string().len() < MAX_FRAME_BYTES - 4096);
        for integration in page["servers"].as_array().unwrap() {
            assert!(ids.insert(integration["id"].as_str().unwrap()));
            if integration["name"] == "Service-1" {
                count = integration["tools"].as_array().unwrap().len();
            }
        }
    }
    assert_eq!(ids.len(), 750);
    assert_eq!(count, 1200);
    view.agents.members[0].role = "reviewer".into();
    assert!(view.integrations(&home, &[], Some(cursor)).is_err());
    view.agents.members[0].role = "implementer".into();
    assert!(view.integrations(&home, &[], Some(cursor)).is_ok());
    view.invalidate_files();
    assert!(view.integrations(&home, &[], Some(cursor)).is_err());
}

#[test]
fn successful_workspace_change_invalidates_display_without_a_provider_scan() {
    let dir = tempfile::tempdir().unwrap();
    let mut host = Host::open(&dir.path().join("workspace")).unwrap();
    host.connected = true;
    let target = host.store.state().chats[MAIN].agent.target.clone();
    let invoke = |host: &mut Host, id: &str, action: Value| {
        let request = Request::decode(
            &serde_json::to_vec(&json!({"v":VERSION,"op":"settings",
            "target":target,"id":id,"action":action}))
            .unwrap(),
        )
        .unwrap();
        host.handle(&request)
            .unwrap_or_else(|fault| panic!("{}", fault.1));
    };
    let display = |host: &Host| {
        inspection::Settings::capture(host)
            .execute(&SettingsAction::Mcp, "list")
            .unwrap()
    };
    let empty = display(&host);
    let add = json!({"kind":"add_mcp","server":{"name":"Notebook","transport":"http",
        "url":"https://example.invalid/api","targets":["codex","claude"]}});
    invoke(&mut host, "add", add);
    let first = display(&host);
    assert_ne!(empty["native_stamp"], first["native_stamp"]);
    assert!(host.runs.is_empty());
    let item = row(&first, "Notebook");
    assert_eq!(item["managed"], true);
    assert_eq!(item["origin"], "settings");
    assert_eq!(item["codexEnabled"], false);
    assert_eq!(item["harnesses"].as_array().unwrap().len(), 2);
    assert_eq!(item["configuration"]["transport"], "http");
    assert_eq!(item["configuration"]["tls"], true);
    assert!(!first.to_string().contains("example.invalid"));
    invoke(
        &mut host,
        "remove",
        json!({"kind":"remove_mcp","name":"Notebook","revision":item["revision"]}),
    );
    let removed = display(&host);
    assert_ne!(first["native_stamp"], removed["native_stamp"]);
    assert_eq!(removed["servers"], json!([]));
}

#[test]
fn preview_and_failed_sources_cannot_grant_access_or_hide_other_providers() {
    let (_dir, home) = workspace();
    let mut view = inventory(vec![entry("app", "Notebook")]);
    let account = setup::Account::default();
    record(
        &mut view,
        "claude",
        &account,
        vec![entry("connector", "Mailbox")],
    );
    view.failed("codex", &account, None);
    let mut preview = Scan::default();
    preview
        .items
        .insert(digest(&"recent"), entry("mcp", "Upcoming"));
    view.previews
        .insert("codex".into(), vec![Arc::new(preview)]);
    let page = view.integrations(&home, &[], None).unwrap();
    let closed = row(&page, "Notebook");
    assert_eq!(closed["harnesses"][0]["status"], "unknown");
    assert_eq!(closed["effective"]["unknown"], json!(["first"]));
    let listing = row(&page, "Upcoming");
    assert_eq!(listing["harnesses"][0]["status"], "discovering");
    assert!(listing["library_id"].is_null());
    assert_eq!(listing["effective"], json!({}));
    assert_eq!(row(&page, "Mailbox")["harnesses"][0]["status"], "available");
    assert_eq!(row(&page, "Mailbox")["effective"], json!({}));
}

#[test]
fn claude_server_and_tool_grants_remain_distinct_from_use() {
    let (_dir, home) = workspace();
    let mut inventory = Inventory::default();
    let server = NativeCapability {
        selectable: true,
        ..entry("mcp", "Warehouse")
    };
    let child = |name: &str| NativeCapability {
        selectable: true,
        parents: vec![server.id.clone()],
        ..entry("tool", name)
    };
    record(
        &mut inventory,
        "claude",
        &setup::Account::default(),
        vec![server.clone(), child("lookup"), child("other")],
    );
    inventory.agents.members.push(Member {
        provider: "claude".into(),
        ..member("first")
    });
    let scan = &inventory.scans["claude"];
    let parent = digest(&(&scan.owner, "mcp", "mcp:Warehouse"));
    let lookup = digest(&(&scan.owner, "tool", "tool:lookup"));
    let make_rule = |id: &str| Assignment {
        provider: "claude".into(),
        binding: scan.binding.clone(),
        owner: scan.owner.clone(),
        id: id.into(),
        project_id: Some("project".into()),
        conversation_id: None,
        roles: vec!["implementer".into()],
        enabled: true,
        suspended: false,
        item: scan.items[id].clone(),
        revision: digest(&id),
    };
    inventory.agents.uses.push(observations::IntegrationUse {
        native_id: Some(parent.clone()),
        native_tool_id: Some(lookup.clone()),
        provider: "claude".into(),
        server: "Warehouse".into(),
        ..sample()
    });
    let library = |inv: &Inventory| {
        inv.append(json!({"items":[],"warnings":[]}), Some("project"), None)
            .unwrap()
    };
    inventory
        .assignments
        .insert(key(&parent, Some("project")), make_rule(&parent));
    let whole = library(&inventory);
    for item in whole["items"].as_array().unwrap() {
        assert_eq!(item["effective"]["assigned"], json!(["first"]));
        if item["name"] != "other" {
            assert_eq!(item["live_chats"], json!(["first"]));
        }
    }
    let page = inventory.integrations(&home, &[], None).unwrap();
    assert_eq!(row(&page, "Warehouse")["project_id"], "project");
    assert_eq!(
        row(&page, "Warehouse")["assignments"][0]["roles"],
        json!(["implementer"])
    );
    inventory.assignments.clear();
    inventory
        .assignments
        .insert(key(&lookup, Some("project")), make_rule(&lookup));
    let limited = library(&inventory);
    for item in limited["items"].as_array().unwrap() {
        let status = match item["name"].as_str().unwrap() {
            "lookup" => "assigned",
            "Warehouse" => "limited",
            "other" => "needs_assignment",
            _ => panic!(),
        };
        assert_eq!(item["effective"][status], json!(["first"]));
    }
    let page = inventory.integrations(&home, &[], None).unwrap();
    let server = row(&page, "Warehouse");
    assert_eq!(server["live_chats"], json!(["first"]));
    assert_eq!(server["effective"]["limited"], json!(["first"]));
}

#[test]
fn preview_tools_are_separate_from_current_tools_and_prior_use_cannot_revive_a_removed_tool() {
    let (_dir, home) = workspace();
    let mut view = inventory(vec![
        entry("mcp", "Directory"),
        NativeCapability {
            parents: vec!["mcp:Directory".into()],
            ..entry("tool", "present")
        },
    ]);
    let owner = &view.scans["codex"].owner;
    let active = digest(&(owner, "mcp", "mcp:Directory"));
    let pending = digest(&(owner, "mcp", "mcp:Upcoming"));
    view.agents.uses.push(observations::IntegrationUse {
        native_id: Some(active.clone()),
        live: false,
        ..sample()
    });
    let mut preview = Scan::default();
    preview
        .items
        .insert(pending.clone(), entry("mcp", "Upcoming").unconfirmed());
    preview.items.insert(
        digest(&"incoming"),
        NativeCapability {
            parents: vec![pending, active],
            ..entry("tool", "incoming").unconfirmed()
        },
    );
    view.previews
        .insert("codex".into(), vec![Arc::new(preview)]);
    let page = view.integrations(&home, &[], None).unwrap();
    let current = row(&page, "Directory");
    assert_eq!(current["last_used_at"], 1234);
    assert_eq!(current["tools"], json!(["present"]));
    assert_eq!(current["tool_count"], 1);
    assert_eq!(current["pending_tools"], json!(["incoming"]));
    let upcoming = row(&page, "Upcoming");
    assert_eq!(upcoming["tools"], json!(["incoming"]));
    assert_eq!(upcoming["effective"], json!({}));
    assert_eq!(upcoming["harnesses"][0]["status"], "discovering");
}

#[test]
fn project_policy_denies_personal_servers_and_skills_only_in_affected_checkout() {
    let (_dir, home) = workspace();
    let user = home.join("test-user");
    let project = user.join("project");
    let denied = user.join("work-a");
    let allowed = user.join("work-b");
    let skill = user.join(".claude/skills/profile");
    for folder in [&project, &allowed, &denied.join(".claude"), &skill] {
        std::fs::create_dir_all(folder).unwrap();
    }
    std::fs::write(
        skill.join("SKILL.md"),
        "---\nname: profile\ndescription: A test skill\n---\nUse the fixture.",
    )
    .unwrap();
    std::fs::write(
        user.join(".claude.json"),
        json!({
            "mcpServers":{"Directory":{"url":"https://example.org/mcp"}},
            "projects":{denied.to_str().unwrap():{"disabledMcpServers":["Directory"]}}
        })
        .to_string(),
    )
    .unwrap();
    std::fs::write(
        denied.join(".claude/settings.local.json"),
        r#"{"skillOverrides":{"profile":"off"}}"#,
    )
    .unwrap();
    let run = |action: Value| {
        crate::library::execute(&home, None, &serde_json::from_value(action).unwrap()).unwrap()
    };
    let page = run(json!({"kind":"library_scan"}));
    let choices=page["items"].as_array().unwrap().iter().map(|item|json!({
        "id":item["id"],"revision":item["revision"],"enabled":true,"providers":["claude"],"roles":["implementer"]
    })).collect::<Vec<_>>();
    assert_eq!(choices.len(), 2);
    run(json!({"kind":"library_apply","choices":choices}));
    let mut view = Inventory::default();
    for (name, path) in [("first", &denied), ("second", &allowed)] {
        let approved = approved_in(&home, "claude", "implementer", name, &project, Some(path));
        view.agents.members.push(Member {
            provider: "claude".into(),
            approved: OnceLock::from(approved),
            ..member(name)
        });
    }
    let mut listed = run(json!({"kind":"library_list"}));
    view.enrich(&mut listed, None);
    let expected = json!({"restricted":["first"],"assigned":["second"]});
    for item in listed["items"].as_array().unwrap() {
        assert_eq!(item["effective"], expected, "{item}");
    }
    let settings = view.integrations(&home, &[], None).unwrap();
    assert_eq!(row(&settings, "Directory")["effective"], expected);
}

#[test]
fn explicit_refresh_immediately_invalidates_external_file_metadata() {
    let temp = tempfile::tempdir().unwrap();
    let host = Host::open(&temp.path().join("workspace")).unwrap();
    crate::store::private_directory(&host.home.join("artifacts")).unwrap();
    let profile = host.home.join("artifacts/test-user/.cursor");
    std::fs::create_dir_all(&profile).unwrap();
    let read = |action| {
        inspection::Settings::capture(&host)
            .execute(&action, "inventory")
            .unwrap()
    };
    assert_eq!(read(SettingsAction::Mcp)["servers"], json!([]));
    std::fs::write(
        profile.join("mcp.json"),
        r#"{"mcpServers":{"Library":{"command":"placeholder"}}}"#,
    )
    .unwrap();
    let refresh: SettingsAction = serde_json::from_value(json!({"kind":"mcp_refresh"})).unwrap();
    assert!(refresh.is_read());
    let current = read(refresh);
    let file = row(&current, "Library");
    assert_eq!(file["source_provider"], "cursor");
    assert_eq!(file["revision"].as_str().unwrap().len(), 64);
    assert_eq!(file["managed"], false);
    assert!(file["library_id"].is_null());
    assert_eq!(file["effective"], json!({}));
    assert_eq!(
        row(&current, "Library")["harnesses"][0]["status"],
        "configured"
    );
    assert_eq!(read(SettingsAction::Mcp)["servers"], current["servers"]);
}

#[test]
fn saved_rules_survive_restart_and_disappearance_without_implying_connectivity() {
    let dir = tempfile::tempdir().unwrap();
    let host = Host::open(&dir.path().join("workspace")).unwrap();
    let mut state = host.store.state().clone();
    let account = setup::Account {
        identity: "cli:account".into(),
        cli_profile: Some("profile".into()),
        digest: "package".into(),
        ..Default::default()
    };
    state.providers.insert("codex".into(), account.clone());
    let service = NativeCapability {
        authenticated: Some(true),
        invocation: Some("/lookup".into()),
        organization: true,
        excludable: true,
        ..entry("mcp", "Directory")
    };
    record(&mut state.native, "codex", &account, vec![service.clone()]);
    let scan = &state.native.scans["codex"];
    let id = digest(&(&scan.owner, "mcp", &service.id));
    for project in [None, Some("project")] {
        state.native.assignments.insert(
            key(&id, project),
            Assignment {
                id: id.clone(),
                provider: "codex".into(),
                owner: scan.owner.clone(),
                binding: scan.binding.clone(),
                item: scan.items[&id].clone(),
                enabled: project.is_none(),
                suspended: false,
                conversation_id: project.map(|_| "first".into()),
                project_id: project.map(str::to_owned),
                roles: vec!["implementer".into()],
                revision: digest(&project),
            },
        );
    }
    let mut state: State = serde_json::from_slice(&serde_json::to_vec(&state).unwrap()).unwrap();
    let read = |inventory: &Inventory| inventory.integrations(&host.home, &[], None).unwrap();
    let library = |inventory: &Inventory, project| {
        inventory
            .append(json!({"items":[],"warnings":[]}), project, None)
            .unwrap()
    };
    let check = |inventory: &Inventory, suspended: bool| {
        let page = read(inventory);
        assert_eq!(page["servers"].as_array().unwrap().len(), 1);
        let saved = row(&page, "Directory");
        assert_eq!(saved["id"], id);
        assert_eq!(saved["library_id"], id);
        assert_eq!(saved["origin"], "organization");
        assert_eq!(saved["source_provider"], "codex");
        assert_eq!(saved["managed"], false);
        assert_eq!(saved["saved_only"], true);
        assert_eq!(saved["harnesses"][0]["status"], "unknown");
        assert!(saved["authenticated"].is_null());
        assert!(saved["observed_at"].is_null());
        assert!(saved["live_chats"].is_null());
        assert_eq!(saved["effective"], json!({}));
        assert_eq!(saved["tools"], json!([]));
        for project in [None, Some("project")] {
            let library = library(inventory, project);
            let item = &library["items"][0];
            assert_eq!(item["id"], saved["library_id"]);
            assert_eq!(item["saved_only"], true);
            assert_eq!(item["origin"], saved["origin"]);
            assert_eq!(item["effective"], saved["effective"]);
            assert!(item["live_chats"].is_null());
            assert!(item["blocked"].is_string());
            assert_eq!(item["imported"], true);
            assert_eq!(item["enabled"], false);
            assert_eq!(item["saved_enabled"], project.is_none());
            assert_eq!(item["native"]["partial"], true);
            for field in [
                "authenticated",
                "installed",
                "accessible",
                "enabled",
                "invocation",
            ] {
                assert!(item["native"][field].is_null(), "{field}");
            }
            if project.is_some() {
                assert_eq!(item["native"]["exclusions"][0]["conversation_id"], "first");
            }
        }
        let assignments = saved["assignments"].as_array().unwrap();
        assert_eq!(assignments.len(), 2);
        assert!(assignments.iter().all(|a| a["suspended"] == suspended));
        assert!(
            assignments
                .iter()
                .any(|a| a["project_id"].is_null() && a["enabled"] == true)
        );
        assert!(assignments.iter().any(|a| a["project_id"] == "project"
            && a["conversation_id"] == "first"
            && a["excluded"] == true
            && a["roles"] == json!(["implementer"])));
    };
    let mut cold = Inventory::capture(&state);
    assert!(cold.scans.is_empty());
    cold.agents.members.push(member("first"));
    check(&cold, false);
    let mut preview = Scan::default();
    preview.items.insert(id.clone(), service.unconfirmed());
    cold.previews
        .insert("codex".into(), vec![Arc::new(preview)]);
    cold.agents.uses.push(observations::IntegrationUse {
        native_id: Some(id.clone()),
        ..sample()
    });
    check(&cold, false);
    assert_eq!(row(&read(&cold), "Directory")["last_used_at"], 1234);
    record(&mut state.native, "codex", &account, Vec::new());
    check(&Inventory::capture(&state), true);
    record(&mut state.native, "codex", &account, vec![service]);
    let current = Inventory::capture(&state);
    let fresh = read(&current);
    let verified = library(&current, None);
    let item = &verified["items"][0];
    assert_eq!(item["native"]["accessible"], true);
    assert_eq!(item["native"]["authenticated"], true);
    assert_eq!(item["native"]["invocation"], "/lookup");
    assert_eq!(item["enabled"], true);
    assert!(item["blocked"].is_null());
    assert_eq!(fresh["servers"].as_array().unwrap().len(), 1);
    assert_eq!(
        row(&fresh, "Directory")["harnesses"][0]["status"],
        "available"
    );
    state.providers.get_mut("codex").unwrap().connection_id = Some("new-login".into());
    check(&Inventory::capture(&state), true);
    state.providers.get_mut("codex").unwrap().identity = "cli:another".into();
    assert_eq!(read(&Inventory::capture(&state))["servers"], json!([]));
}

#[test]
fn full_directory_keeps_optional_apps_in_library_and_preserves_installed_settings() {
    let (_dir, home) = workspace();
    let account = setup::Account::default();
    let mut installed = (0..15)
        .map(|n| entry("app", &format!("Installed-{n}")))
        .collect::<Vec<_>>();
    installed.push(NativeCapability {
        enabled: Some(false),
        accessible: Some(false),
        ..entry("plugin", "Disabled")
    });
    installed.push(entry("mcp", "Server"));
    let mut view = Inventory::default();
    record_probe(&mut view, "codex", &account, installed.clone(), true);
    let before = view.integrations(&home, &[], None).unwrap();
    let mut full = (0..5044)
        .map(|n| NativeCapability {
            installed: None,
            enabled: Some(true),
            accessible: Some(false),
            authenticated: Some(false),
            ..entry("app", &format!("Optional-{n}"))
        })
        .collect::<Vec<_>>();
    full.extend(installed);
    record_probe(&mut view, "codex", &account, full, false);
    assert_eq!(view.ordered(None).len(), 5061);
    let directory = &view.scans["codex"];
    let offer = digest(&(&directory.owner, "app", "app:Optional-0"));
    assert_eq!(view.row(None, &offer).unwrap().item.name, "Optional-0");
    let after = view.integrations(&home, &[], None).unwrap();
    assert!(after["cursor"].is_null());
    assert_eq!(after["servers"].as_array().unwrap().len(), 17);
    for prior in before["servers"].as_array().unwrap() {
        let retained = row(&after, prior["name"].as_str().unwrap());
        assert_eq!(retained["id"], prior["id"]);
        assert_eq!(retained["harnesses"], prior["harnesses"]);
        assert_eq!(retained["effective"], prior["effective"]);
    }
}

#[test]
fn app_registrations_and_inert_previews_require_more_than_directory_enablement() {
    let (_dir, home) = workspace();
    let optional = |name: &str| NativeCapability {
        installed: None,
        accessible: None,
        enabled: Some(true),
        ..entry("app", name)
    };
    let mut view = inventory(vec![
        optional("Unused"),
        NativeCapability {
            authenticated: Some(true),
            ..optional("Authorized")
        },
        NativeCapability {
            accessible: Some(true),
            ..optional("Callable")
        },
        NativeCapability {
            kind: "plugin".into(),
            ..optional("Active plugin")
        },
        NativeCapability {
            installed: Some(false),
            enabled: Some(false),
            kind: "plugin".into(),
            ..optional("Marketplace plugin")
        },
        optional("Attached"),
        NativeCapability {
            parents: vec!["app:Attached".into()],
            ..entry("mcp", "Registered")
        },
        optional("In use"),
    ]);
    let scan = &view.scans["codex"];
    view.agents.uses.push(observations::IntegrationUse {
        native_id: Some(digest(&(&scan.owner, "app", "app:In use"))),
        ..sample()
    });
    let mut preview = Scan::default();
    preview.items.insert(
        digest(&"optional"),
        optional("Unconfirmed offer").unconfirmed(),
    );
    preview
        .items
        .insert(digest(&"installed"), entry("app", "Incoming").unconfirmed());
    view.previews
        .insert("codex".into(), vec![Arc::new(preview)]);
    let settings = view.integrations(&home, &[], None).unwrap();
    let names = settings["servers"]
        .as_array()
        .unwrap()
        .iter()
        .map(|r| r["name"].as_str().unwrap())
        .collect::<BTreeSet<_>>();
    assert_eq!(
        names,
        BTreeSet::from([
            "Authorized",
            "Callable",
            "Active plugin",
            "Attached",
            "Registered",
            "In use",
            "Incoming"
        ])
    );
    let incoming = row(&settings, "Incoming");
    assert_eq!(incoming["harnesses"][0]["status"], "discovering");
    assert_eq!(incoming["effective"], json!({}));
    assert!(incoming["library_id"].is_null());
    assert_eq!(
        row(&settings, "In use")["harnesses"][0]["status"],
        "connected"
    );
}

#[test]
fn explicit_claude_plugin_settings_include_disabled_entries_without_marketplace_offers() {
    let (_dir, home) = workspace();
    let mut view = Inventory::default();
    let account = setup::Account::default();
    // The Claude adapter maps effective.enabledPlugins to the enabled
    // flag. It has no installation, accessibility or authentication claim.
    let plugin = |name: &str, enabled: bool| NativeCapability {
        id: format!("plugin:{name}"),
        name: name.into(),
        kind: "plugin".into(),
        enabled: Some(enabled),
        ..Default::default()
    };
    record(
        &mut view,
        "claude",
        &account,
        vec![plugin("Reports", false), plugin("Files", true)],
    );
    record(
        &mut view,
        "codex",
        &account,
        vec![
            plugin("Reports", false),
            NativeCapability {
                installed: Some(false),
                ..plugin("Uninstalled", true)
            },
        ],
    );
    let page = view.integrations(&home, &[], None).unwrap();
    assert_eq!(page["servers"].as_array().unwrap().len(), 2);
    let disabled = row(&page, "Reports");
    assert_eq!(disabled["source_provider"], "claude");
    assert_eq!(disabled["origin"], "plugin");
    assert_eq!(disabled["harnesses"][0]["status"], "disabled");
    assert_eq!(row(&page, "Files")["harnesses"][0]["status"], "configured");
}

#[test]
fn saved_marker_survives_paging_when_access_details_do_not_fit() {
    let mut inventory = Inventory::default();
    let account = setup::Account::default();
    let owner = owner("codex", &account);
    let binding = binding(&account);
    inventory
        .connections
        .insert("codex".into(), (owner.clone(), binding.clone()));
    for n in 0..1000 {
        let service = entry("mcp", &format!("Service-{n}"));
        let id = digest(&(&owner, &service.kind, &service.id));
        inventory.assignments.insert(
            key(&id, None),
            Assignment {
                provider: "codex".into(),
                owner: owner.clone(),
                binding: binding.clone(),
                revision: digest(&id),
                id,
                project_id: None,
                conversation_id: None,
                roles: vec!["implementer".into()],
                enabled: true,
                suspended: false,
                item: service,
            },
        );
    }
    // Local entries come first. Many chat recipients consume the optional
    // access budget before enrichment reaches the saved provider entries.
    inventory.agents.members = (0..150)
        .map(|n| Member {
            project_id: None,
            ..member(&format!("conversation-{n:032}"))
        })
        .collect();
    let files = (0..32)
        .map(|n| {
            json!({
                "id":format!("local-{n}"),"kind":"mcp","source":"multplx",
                "imported":true,"enabled":true,"saved_enabled":true,
                "providers":["codex"],"roles":["implementer"]
            })
        })
        .collect::<Vec<_>>();
    let mut page = inventory
        .append(json!({"items":files,"warnings":[]}), None, None)
        .unwrap();
    assert_eq!(
        page["items"][0]["effective"]["assigned"]
            .as_array()
            .unwrap()
            .len(),
        150
    );
    assert!(page["items"][0]["saved_only"].is_null());
    assert!(page["native_cursor"].is_string());
    let mut seen = BTreeSet::new();
    let mut omitted = false;
    loop {
        assert!(page.to_string().len() <= MAX_FRAME_BYTES - 4096);
        let before = seen.len();
        for item in page["items"]
            .as_array()
            .unwrap()
            .iter()
            .filter(|row| row["native"].is_object())
        {
            assert_eq!(item["saved_only"], true);
            assert!(item["blocked"].is_string());
            omitted |= item.get("effective").is_none();
            assert!(seen.insert(item["id"].as_str().unwrap().to_owned()));
        }
        assert!(seen.len() > before);
        let Some(cursor) = page["native_cursor"].as_str() else {
            break;
        };
        page = inventory
            .append(json!({"items":[],"warnings":[]}), None, Some(cursor))
            .unwrap();
    }
    assert!(omitted);
    assert_eq!(seen.len(), inventory.assignments.len());
}
