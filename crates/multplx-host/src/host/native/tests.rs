mod incremental;

use super::*;
use serde_json::{Value, json};

fn capability(name: &str) -> NativeCapability {
    NativeCapability {
        kind: "app".into(),
        name: name.into(),
        id: format!("app:{name}"),
        enabled: Some(true),
        accessible: Some(true),
        installed: Some(true),
        ..Default::default()
    }
}

fn fixture(entries: Vec<NativeCapability>) -> (tempfile::TempDir, Host) {
    let temp = tempfile::tempdir().unwrap();
    let mut host = Host::open(&temp.path().join("workspace")).unwrap();
    host.connected = true;
    let mut state = host.store.state().clone();
    let account = setup::Account {
        identity: "cli:account".into(),
        cli_profile: Some("profile".into()),
        digest: "package".into(),
        ..Default::default()
    };
    record(&mut state.native, "codex", &account, entries);
    state.providers.insert("codex".into(), account);
    host.store.commit(state).unwrap();
    (temp, host)
}

fn view(host: &Host) -> Value {
    inspection::Settings::capture(host)
        .execute(&SettingsAction::LibraryList { project_id: None }, "tools")
        .unwrap()
}

fn choice(row: &Value) -> NativeChoice {
    NativeChoice {
        id: row["id"].as_str().unwrap().into(),
        revision: row["revision"].as_str().unwrap().into(),
        providers: vec!["codex".into()],
        roles: vec!["orchestrator".into()],
        enabled: true,
        conversation_id: Some(MAIN.into()),
        remove: false,
    }
}

fn launch(state: &State, agent: &Agent) -> Config {
    let account = &state.providers["codex"];
    let mut config = Config {
        provider: "codex".into(),
        sha256: account.digest.clone(),
        account: Some(account.identity.clone()),
        ..Default::default()
    };
    state.native.configure(&mut config, agent, account);
    config
}

#[test]
fn native_apply_is_account_bound_atomic_and_restores_only_assignments() {
    let (_temp, mut host) = fixture(vec![capability("Calendar"), capability("Files")]);
    let state = host.store.state();
    let agent = state.chats[MAIN].agent.clone();
    assert!(launch(state, &agent).instructions.is_empty());
    let list = view(&host);
    let rows = list["items"].as_array().unwrap();
    let first = choice(&rows[0]);
    let second = choice(&rows[1]);
    let request = |choices: Value| {
        Request::decode(
            &serde_json::to_vec(&json!({
                "v":VERSION,"id":"assign","op":"settings","target":agent.target,
                "action":{"kind":"native_apply","choices":choices}
            }))
            .unwrap(),
        )
    };
    assert!(request(json!([first, first])).is_err());
    for (field, value) in [
        ("id", json!("stale")),
        ("revision", json!("input")),
        ("roles", json!(["owner"])),
        ("providers", json!(["codex", "cursor"])),
        ("enabled", json!("yes")),
        ("untrusted", json!(true)),
    ] {
        let mut row = json!(first);
        row[field] = value;
        assert!(request(json!([row])).is_err(), "{field}");
    }
    for invalid in [
        NativeChoice {
            revision: "f".repeat(64),
            ..second.clone()
        },
        NativeChoice {
            conversation_id: Some("unknown".into()),
            ..second.clone()
        },
        NativeChoice {
            providers: vec!["cursor".into()],
            ..second.clone()
        },
        NativeChoice {
            roles: vec!["reviewer".into()],
            ..second.clone()
        },
    ] {
        assert!(host.native_apply(None, &[first.clone(), invalid]).is_err());
        assert!(host.store.state().native.assignments.is_empty());
    }
    let apply = request(json!([first])).unwrap();
    assert!(matches!(host.handle(&apply),Ok(Reply::Receipt{status,..}) if status=="saved"));
    assert!(
        host.native_apply(None, std::slice::from_ref(&first))
            .is_err()
    );
    let state = host.store.state();
    let launched = launch(state, &agent);
    assert!(
        launched
            .instructions
            .contains(rows[0]["name"].as_str().unwrap())
    );
    assert!(
        !launched
            .instructions
            .contains(rows[1]["name"].as_str().unwrap())
    );
    assert!(launched.native_capabilities.is_empty());
    let mut other = agent.clone();
    other.target.conversation_id = "worker".into();
    assert!(launch(state, &other).instructions.is_empty());
    other = agent.clone();
    other.role = "reviewer".into();
    assert!(launch(state, &other).instructions.is_empty());
    other = agent.clone();
    other.provider = "cursor".into();
    assert!(launch(state, &other).instructions.is_empty());
    let mut reloaded: State = serde_json::from_slice(&serde_json::to_vec(state).unwrap()).unwrap();
    assert_eq!(Inventory::capture(&reloaded).ordered(None).len(), 1);
    assert_eq!(
        launch(&reloaded, &agent).instructions,
        launched.instructions
    );
    reloaded.providers.get_mut("codex").unwrap().connection_id = Some("new-login".into());
    assert!(launch(&reloaded, &agent).instructions.is_empty());
    let mut switched = state.clone();
    switched.providers.get_mut("codex").unwrap().cli_profile = Some("separate-profile".into());
    assert!(Inventory::capture(&switched).ordered(None).is_empty());
    assert!(launch(&switched, &agent).instructions.is_empty());
    reloaded.providers.get_mut("codex").unwrap().identity = "cli:different".into();
    assert!(Inventory::capture(&reloaded).ordered(None).is_empty());
    assert!(launch(&reloaded, &agent).instructions.is_empty());
    let mut remove = choice(&view(&host)["items"][0]);
    remove.enabled = false;
    remove.remove = true;
    for invalid in [
        NativeChoice {
            roles: vec![],
            ..remove.clone()
        },
        NativeChoice {
            conversation_id: None,
            ..remove.clone()
        },
    ] {
        assert!(
            Inventory::capture(host.store.state())
                .review(None, std::slice::from_ref(&invalid))
                .is_err()
        );
        assert!(host.native_apply(None, &[invalid]).is_err());
    }
    host.native_apply(None, &[remove]).unwrap();
    assert!(launch(host.store.state(), &agent).instructions.is_empty());
}

#[test]
fn native_partial_discovery_sanitizes_and_reports_unavailable_items() {
    let mut app = capability("Files");
    app.id = "https://internal.invalid/mcp".into();
    app.description = "token=fixture-value".into();
    app.invocation = Some("name\ncommand".into());
    let mut rows = vec![
        app.clone(),
        app,
        capability("token=fixture-value"),
        capability("Conflict"),
        NativeCapability {
            id: "app:Conflict".into(),
            ..capability("Conflict 2")
        },
    ];
    rows.extend([
        NativeCapability {
            enabled: Some(false),
            ..capability("Disabled")
        },
        NativeCapability {
            installed: Some(false),
            ..capability("Install")
        },
        NativeCapability {
            authenticated: Some(false),
            ..capability("Authenticate")
        },
        NativeCapability {
            accessible: Some(false),
            ..capability("Unavailable")
        },
        NativeCapability {
            restricted: true,
            ..capability("Managed")
        },
    ]);
    let (_temp, mut host) = fixture(rows);
    let list = view(&host);
    let wire = list.to_string();
    assert!(
        !wire.contains("internal.invalid")
            && !wire.contains("fixture-value")
            && !wire.contains("Conflict")
    );
    assert!(list["warnings"][0].as_str().unwrap().contains("partial"));
    let rows = list["items"].as_array().unwrap();
    assert_eq!(rows.len(), 6);
    for row in rows {
        if row["name"] == "Files" {
            assert_eq!(row["summary"], "");
            assert!(row["blocked"].is_null() && row["native"]["invocation"].is_null());
        } else {
            assert!(row["blocked"].is_string());
            assert!(host.native_apply(None, &[choice(row)]).is_err());
        }
    }
}

#[test]
fn native_permissions_distinguish_provider_defaults_from_explicit_exclusions() {
    let selected = NativeCapability {
        selectable: true,
        ..capability("Selected")
    };
    let excluded = NativeCapability {
        excludable: true,
        ..capability("Excluded")
    };
    let (_temp, mut host) = fixture(vec![selected.clone(), excluded.clone()]);
    let rows = view(&host);
    let choices = rows["items"]
        .as_array()
        .unwrap()
        .iter()
        .map(|row| NativeChoice {
            enabled: row["name"] == "Selected",
            ..choice(row)
        })
        .collect::<Vec<_>>();
    host.native_apply(None, &choices).unwrap();
    let mut state = host.store.state().clone();
    let agent = state.chats[MAIN].agent.clone();
    let launched = launch(&state, &agent);
    assert_eq!(launched.native_capabilities, ["app:Selected"]);
    assert_eq!(launched.native_disabled, ["app:Excluded"]);
    assert!(!launched.instructions.contains("Excluded"));
    let mut side = Config {
        role: "side_chat".into(),
        instructions: "Answer the question.".into(),
        ..launched
    };
    state
        .native
        .configure_side(&mut side, &agent, &state.providers["codex"]);
    assert_eq!(side.native_disabled, ["app:Excluded"]);
    assert!(side.native_capabilities.is_empty());
    assert_eq!(side.instructions, "Answer the question.");
    let account = state.providers.get_mut("codex").unwrap();
    account.digest = "upgrade".into();
    assert!(launch(&state, &agent).native_capabilities.is_empty());
    record(
        &mut state.native,
        "codex",
        &state.providers["codex"],
        vec![selected, excluded],
    );
    assert_eq!(launch(&state, &agent).native_capabilities, ["app:Selected"]);
    record(
        &mut state.native,
        "codex",
        &state.providers["codex"],
        vec![NativeCapability {
            partial: true,
            ..Default::default()
        }],
    );
    assert!(launch(&state, &agent).native_capabilities.is_empty());
    assert_eq!(launch(&state, &agent).native_disabled, ["app:Excluded"]);
}

#[test]
fn native_pages_fit_the_pipe_and_are_bound_to_provider_project_and_revision() {
    // A large marketplace followed by actual user integrations and a
    // separate tool listing. Only normalized, synthetic metadata here.
    let mut entries = (0..5055)
        .map(|n| NativeCapability {
            installed: Some(n >= 5040),
            enabled: Some(n >= 5040),
            accessible: Some(n >= 5040),
            ..capability(&format!("marketplace-{n}"))
        })
        .collect::<Vec<_>>();
    entries.extend((0..472).map(|n| NativeCapability {
        kind: "tool".into(),
        ..capability(&format!("tool-{n}"))
    }));
    entries.extend((0..23).map(|n| NativeCapability {
        kind: "plugin".into(),
        enabled: Some(n > 0),
        ..capability(&format!("installed-{n}"))
    }));
    entries.push(entries[5054].clone());
    let (_temp, host) = fixture(entries);
    let state = host.store.state();
    assert!(
        launch(state, &state.chats[MAIN].agent)
            .instructions
            .is_empty()
    );
    let mut page = view(&host);
    assert!(page["native_observed_at"]["codex"].is_number());
    assert_eq!(page["warnings"], json!([]));
    let initial = page["items"].as_array().unwrap();
    assert!(initial.iter().any(|row| row["name"] == "marketplace-5054"));
    assert!(
        initial
            .iter()
            .any(|row| row["name"] == "installed-0" && row["disabled"] == true)
    );
    assert!(
        initial[..510]
            .iter()
            .all(|row| row["native"]["installed"] == true)
    );
    let mut seen = BTreeSet::new();
    let first = page["native_cursor"].as_str().unwrap().to_owned();
    let settings = inspection::Settings::capture(&host);
    loop {
        assert!(serde_json::to_vec(&page).unwrap().len() < MAX_FRAME_BYTES - 1024);
        for item in page["items"].as_array().unwrap() {
            assert!(seen.insert(item["id"].as_str().unwrap().to_owned()));
        }
        let Some(cursor) = page["native_cursor"].as_str() else {
            break;
        };
        page = settings
            .execute(
                &SettingsAction::NativePage {
                    cursor: cursor.into(),
                    project_id: None,
                },
                "page",
            )
            .unwrap();
    }
    assert_eq!(seen.len(), 5055 + 472 + 23);
    let tail = &page["items"][0];
    assert_eq!(tail["native"]["installed"], false);
    let saved = Inventory::capture(host.store.state())
        .review(
            None,
            &[NativeChoice {
                enabled: false,
                ..choice(tail)
            }],
        )
        .unwrap();
    assert_eq!(saved[0]["name"], tail["name"]);
    let mut inventory = Inventory::capture(host.store.state());
    let empty = json!({"items":[],"warnings":[]});
    assert!(
        inventory
            .append(empty.clone(), Some("project"), Some(&first))
            .is_err()
    );
    assert!(
        inventory
            .append(empty.clone(), None, Some("stale"))
            .is_err()
    );
    inventory.generation += 1;
    assert!(inventory.append(empty, None, Some(&first)).is_err());
}

#[test]
fn native_provider_preference_is_never_an_exclusion_or_a_cross_account_grant() {
    let (_temp, mut host) = fixture(vec![capability("Messages")]);
    let first = view(&host);
    let row = &first["items"][0];
    assert!(
        row["detail"]
            .as_str()
            .unwrap()
            .contains("provider controls access")
    );
    assert_eq!(row["native"]["excludable"], false);
    assert_eq!(row["native"]["selectable"], false);
    let disabled = NativeChoice {
        enabled: false,
        ..choice(row)
    };
    host.native_apply(None, &[disabled]).unwrap();
    let prior = view(&host);
    assert_eq!(prior["items"][0]["native"]["accessible"], true);
    assert_eq!(prior["items"][0]["disabled"], false);
    let old_choice = choice(&prior["items"][0]);
    let mut state = host.store.state().clone();
    let agent = state.chats[MAIN].agent.clone();
    let current = launch(&state, &agent);
    assert!(current.native_disabled.is_empty() && current.native_capabilities.is_empty());
    let account = state.providers.get_mut("codex").unwrap();
    account.identity = "cli:second-workspace".into();
    host.store.commit(state.clone()).unwrap();
    assert_eq!(view(&host)["items"], json!([]));
    assert!(
        host.native_apply(None, std::slice::from_ref(&old_choice))
            .is_err()
    );
    host.readers.insert("slow".into(), agent.target);
    let stale = Reply::Settings {
        id: "slow".into(),
        value: prior,
    };
    assert!(
        host.finish_inspection("slow".into(), false, Ok(stale))
            .is_ok()
    );
    assert!(matches!(&host.results[..],[Reply::Error{code,..}] if code=="stale_target"));
    record(
        &mut state.native,
        "codex",
        &state.providers["codex"],
        vec![capability("Messages")],
    );
    host.store.commit(state).unwrap();
    let latest = view(&host);
    assert_ne!(latest["items"][0]["id"], old_choice.id);
    assert_eq!(latest["items"][0]["imported"], false);
    assert!(host.native_apply(None, &[old_choice]).is_err());
}

#[test]
fn native_override_is_bounded_by_project_role_and_conversation() {
    let (_temp, mut host) = fixture(vec![NativeCapability {
        selectable: true,
        ..capability("Files")
    }]);
    let workspace = NativeChoice {
        conversation_id: None,
        roles: vec!["reviewer".into()],
        ..choice(&view(&host)["items"][0])
    };
    host.native_apply(None, std::slice::from_ref(&workspace))
        .unwrap();
    let mut state = host.store.state().clone();
    let mut scoped = state.native.assignments[&key(&workspace.id, None)].clone();
    scoped.project_id = Some("checkout".into());
    scoped.roles = vec!["implementer".into()];
    scoped.conversation_id = Some("worker".into());
    state
        .native
        .assignments
        .insert(key(&workspace.id, Some("checkout")), scoped);
    let mut agent = state.chats[MAIN].agent.clone();
    agent.target.conversation_id = "worker".into();
    agent.role = "reviewer".into();
    assert_eq!(launch(&state, &agent).native_capabilities, ["app:Files"]);
    agent.project_id = Some("checkout".into());
    assert!(launch(&state, &agent).native_capabilities.is_empty());
    agent.role = "implementer".into();
    assert_eq!(launch(&state, &agent).native_capabilities, ["app:Files"]);
    agent.target.conversation_id = "elsewhere".into();
    assert!(launch(&state, &agent).native_capabilities.is_empty());
    agent.target.conversation_id = "worker".into();
    agent.project_id = Some("different-checkout".into());
    assert!(launch(&state, &agent).native_capabilities.is_empty());
}

#[test]
fn native_command_expansion_requires_a_direct_receipt_for_the_active_reservation() {
    let (_temp, host) = fixture(vec![]);
    for prefix in ["routed", "legacy", "command"] {
        let mut chat = host.store.state().chats[MAIN].clone();
        chat.agent.provider = "claude".into();
        chat.queue
            .apply(
                &format!("{prefix}:draft"),
                QueueCommand::Send {
                    message: queue::Message {
                        id: "draft".into(),
                        text: "/example".into(),
                        attachments: vec![],
                    },
                    mode: BusyMode::Queue,
                    expected_turn: None,
                },
            )
            .unwrap();
        assert_eq!(chat.native_command_message(), None);
        chat.queue.release().unwrap();
        for provider in ["codex", "claude", "cursor"] {
            chat.agent.provider = provider.into();
            assert_eq!(
                chat.native_command_message().as_deref(),
                (prefix == "command" && provider != "cursor").then_some("draft")
            );
        }
        chat.agent.provider = "codex".into();
        chat.routed.insert("draft".into());
        assert_eq!(chat.native_command_message(), None);
    }
}

#[test]
fn native_exclusion_limit_is_checked_before_saving() {
    let entries = (0..=crate::providers::codex::MAX_EXCLUSIONS)
        .map(|i| NativeCapability {
            excludable: true,
            ..capability(&format!("integration{i}"))
        })
        .collect();
    let (_temp, mut host) = fixture(entries);
    let rows = view(&host);
    let choices = rows["items"]
        .as_array()
        .unwrap()
        .iter()
        .map(|r| NativeChoice {
            enabled: false,
            ..choice(r)
        })
        .collect::<Vec<_>>();
    assert!(
        host.native_apply(None, &choices)
            .unwrap_err()
            .contains("exclusions")
    );
    assert!(host.store.state().native.assignments.is_empty());
}

#[test]
fn native_and_file_sources_remain_independent_on_collision_or_file_failure() {
    let (_temp, host) = fixture(vec![NativeCapability {
        kind: "mcp".into(),
        ..capability("Tools")
    }]);
    let inventory = Inventory::capture(host.store.state());
    let combined = inventory
        .append(
            json!({"warnings":[],"items":[
                {"name":"tools","kind":"mcp","source":"codex","warnings":[]},
                {"name":"tools","kind":"mcp","source":"cursor","warnings":[]}
            ]}),
            None,
            None,
        )
        .unwrap();
    assert_eq!(combined["items"].as_array().unwrap().len(), 3);
    assert!(
        combined["items"][0]["warnings"][0]
            .as_str()
            .unwrap()
            .contains("native item")
    );
    assert_eq!(combined["items"][1]["warnings"], json!([]));
    let (_skill_temp, skill_host) = fixture(vec![NativeCapability {
        kind: "skill".into(),
        ..capability("guide")
    }]);
    let aliases=Inventory::capture(skill_host.store.state()).append(
        json!({"warnings":[],"items":[{"name":"guide","kind":"skill","source":"shared","alternate_sources":["cursor","codex"],"warnings":[]}]}),
        None,None
    ).unwrap();
    assert_eq!(aliases["items"].as_array().unwrap().len(), 2);
    assert!(
        aliases["items"][0]["warnings"][0]
            .as_str()
            .unwrap()
            .contains("native item")
    );
    assert_eq!(aliases["items"][1]["native"]["provider"], "codex");
    let directory = host.home.join("artifacts/settings");
    crate::store::private_directory(&directory).unwrap();
    std::fs::write(directory.join("tools-v1.json"), "corrupt").unwrap();
    let partial = view(&host);
    assert!(
        partial["warnings"][0]
            .as_str()
            .unwrap()
            .contains("file library")
    );
    assert_eq!(partial["items"][0]["name"], "Tools");
    let rejected = inspection::Settings::capture(&host).execute(
        &SettingsAction::LibraryApply {
            project_id: None,
            choices: vec![],
        },
        "attempt",
    );
    assert!(rejected.is_err());
}

#[test]
fn native_workspace_exclusion_survives_project_chat_exception_for_siblings() {
    let parent = NativeCapability {
        kind: "mcp".into(),
        id: "mcp:books".into(),
        excludable: true,
        ..capability("Books")
    };
    let tool = NativeCapability {
        kind: "tool".into(),
        id: "tool:search".into(),
        parents: vec![parent.id.clone()],
        ..capability("Lookup")
    };
    let (_temp, mut host) = fixture(vec![parent, tool]);
    let before = view(&host);
    let rows = before["items"].as_array().unwrap();
    let mut disable = choice(rows.iter().find(|r| r["name"] == "Books").unwrap());
    disable.enabled = false;
    disable.roles = vec!["implementer".into(), "reviewer".into()];
    disable.conversation_id = None;
    let mut use_tool = choice(rows.iter().find(|r| r["name"] == "Lookup").unwrap());
    use_tool.roles = disable.roles.clone();
    use_tool.conversation_id = None;
    let scope = Inventory::capture(host.store.state());
    let review = scope
        .review(None, &[disable.clone(), use_tool.clone()])
        .unwrap();
    assert_eq!(review[0]["name"], "Books");
    assert!(
        scope
            .review(Some("elsewhere"), std::slice::from_ref(&disable))
            .is_err()
    );
    host.native_apply(None, &[disable.clone(), use_tool.clone()])
        .unwrap();
    let mut state = host.store.state().clone();
    assert!(
        Inventory::capture(&state)
            .review(None, &[use_tool])
            .is_err()
    );
    let mut exception = state.native.assignments[&key(&disable.id, None)].clone();
    exception.project_id = Some("checkout".into());
    exception.conversation_id = Some("chosen".into());
    exception.roles = vec!["implementer".into()];
    exception.enabled = true;
    let scoped_key = key(&disable.id, Some("checkout"));
    state
        .native
        .assignments
        .insert(scoped_key.clone(), exception);
    let library = Inventory::capture(&state)
        .append(json!({"items":[],"warnings":[]}), Some("checkout"), None)
        .unwrap();
    for row in library["items"].as_array().unwrap() {
        let rule = &row["native"]["exclusions"][0];
        assert_eq!(rule["roles"], json!(["implementer", "reviewer"]));
        assert_eq!(rule["except_roles"], json!(["implementer"]));
        assert_eq!(rule["except_conversation_id"], "chosen");
        assert!(!row.to_string().contains("mcp:books"));
    }
    let mut agent = state.chats[MAIN].agent.clone();
    agent.role = "implementer".into();
    agent.target.conversation_id = "chosen".into();
    agent.project_id = Some("checkout".into());
    let allowed = launch(&state, &agent);
    assert!(allowed.native_disabled.is_empty());
    assert!(allowed.instructions.contains("Lookup"));
    for (project, role, cid) in [
        ("checkout", "implementer", "sibling"),
        ("checkout", "reviewer", "chosen"),
        ("elsewhere", "implementer", "chosen"),
    ] {
        let mut other = agent.clone();
        other.project_id = Some(project.into());
        other.role = role.into();
        other.target.conversation_id = cid.into();
        let scoped = launch(&state, &other);
        assert_eq!(scoped.native_disabled, ["mcp:books"]);
        assert!(!scoped.instructions.contains("Lookup"));
    }
    state
        .native
        .assignments
        .get_mut(&scoped_key)
        .unwrap()
        .suspended = true;
    assert_eq!(launch(&state, &agent).native_disabled, ["mcp:books"]);
    state
        .native
        .assignments
        .get_mut(&scoped_key)
        .unwrap()
        .suspended = false;
    state.providers.get_mut("codex").unwrap().digest = "changed".into();
    assert_eq!(launch(&state, &agent).native_disabled, ["mcp:books"]);
    state.providers.get_mut("codex").unwrap().identity = "cli:other".into();
    assert!(launch(&state, &agent).native_disabled.is_empty());
}

#[test]
fn priority_and_explicit_omissions_survive_item_and_allocation_limits() {
    let mut selected = capability("Chosen");
    selected.accessible = None;
    let (_temp, mut host) = fixture(vec![selected.clone()]);
    host.native_apply(None, &[choice(&view(&host)["items"][0])])
        .unwrap();
    let state = host.store.state();
    let remote = NativeCapability {
        kind: "connector".into(),
        installed: Some(false),
        authenticated: Some(true),
        ..capability("Connected")
    };
    let mut inventory = state.native.clone();
    let entries = vec![
        NativeCapability {
            installed: Some(false),
            ..capability("Offer")
        },
        NativeCapability {
            enabled: Some(false),
            ..capability("Installed")
        },
        remote,
        selected,
    ];
    for (count, bytes) in [
        (2, MAX_METADATA_BYTES),
        (
            NativeCapability::MAX_ITEMS,
            entries[2].metadata_bytes() + entries[3].metadata_bytes(),
        ),
    ] {
        record_bounded(
            &mut inventory,
            "codex",
            &state.providers["codex"],
            entries.clone(),
            false,
            count,
            bytes,
        );
        let list = inventory
            .append(json!({"items":[],"warnings":[]}), None, None)
            .unwrap();
        assert!(
            list["warnings"][0]
                .as_str()
                .unwrap()
                .contains("2 items were omitted")
        );
        assert_eq!(list["items"][0]["name"], "Chosen");
        let second = &list["items"][1];
        assert_eq!(second["name"], "Connected");
        assert_eq!(second["native"]["requires_installation"], false);
        assert!(second["blocked"].is_null());
    }
}

#[test]
fn repeated_native_events_share_the_pending_catalog_budget() {
    let mut pending = None;
    accumulate(&mut pending, vec![capability("Existing")]);
    let mut batch = vec![NativeCapability::default(); NativeCapability::MAX_ITEMS - 1];
    batch.last_mut().unwrap().name = "Last".into();
    accumulate(&mut pending, batch);
    assert!(!pending.as_ref().unwrap()[0].partial);
    accumulate(&mut pending, vec![capability("Extra")]);
    let staged = pending.unwrap();
    assert_eq!(staged.len(), NativeCapability::MAX_ITEMS);
    assert!(staged[0].partial);
    assert_eq!(staged[0].name, "Existing");
    assert_eq!(staged.last().unwrap().name, "Last");
}

fn offer(name: &str) -> NativeCapability {
    NativeCapability {
        installed: Some(false),
        enabled: Some(false),
        accessible: Some(false),
        excludable: true,
        invocation: Some("old".into()),
        ..capability(name)
    }
}

#[test]
fn installed_only_keeps_inert_offers_and_suspends_unconfirmed_grants() {
    let chosen = NativeCapability {
        selectable: true,
        installed: Some(false),
        authenticated: Some(true),
        invocation: Some("old".into()),
        ..capability("Selected")
    };
    let (_temp, mut host) = fixture(vec![
        chosen.clone(),
        offer("Catalog"),
        offer("NowInstalled"),
        capability("Removed"),
        NativeCapability {
            restricted: true,
            ..offer("Restricted")
        },
        NativeCapability {
            accessible: Some(true),
            ..offer("Available")
        },
    ]);
    let full = view(&host);
    assert_eq!(full["native_full_catalog"]["codex"], true);
    let timestamp = &full["native_catalog_observed_at"]["codex"];
    assert_eq!(timestamp, &full["native_observed_at"]["codex"]);
    let initial = full["items"]
        .as_array()
        .unwrap()
        .iter()
        .find(|r| r["name"] == "Selected")
        .unwrap();
    host.native_apply(None, &[choice(initial)]).unwrap();
    let agent = host.store.state().chats[MAIN].agent.clone();
    assert_eq!(
        launch(host.store.state(), &agent).native_capabilities,
        ["app:Selected"]
    );
    for _ in 0..2 {
        let mut state = host.store.state().clone();
        record_probe(
            &mut state.native,
            "codex",
            &state.providers["codex"],
            vec![capability("NowInstalled")],
            true,
        );
        assert!(launch(&state, &agent).native_capabilities.is_empty());
        assert!(launch(&state, &agent).instructions.is_empty());
        host.store.commit(state).unwrap();
        let quick = view(&host);
        assert_eq!(quick["native_full_catalog"]["codex"], false);
        assert_eq!(&quick["native_catalog_observed_at"]["codex"], timestamp);
        let items = quick["items"].as_array().unwrap();
        assert_eq!(items.len(), 3);
        let suspended = &items[0];
        assert_eq!(suspended["name"], "Selected");
        assert_eq!(suspended["saved_enabled"], true);
        assert_eq!(suspended["enabled"], false);
        assert!(suspended["native"]["authenticated"].is_null());
        assert!(suspended["native"]["invocation"].is_null());
        assert!(host.native_apply(None, &[choice(suspended)]).is_err());
        assert_eq!(items[1]["name"], "NowInstalled");
        assert_eq!(items[1]["native"]["installed"], true);
        let cached = &items[2];
        assert_eq!(cached["name"], "Catalog");
        assert_eq!(cached["native"]["partial"], true);
        assert_eq!(cached["native"]["excludable"], false);
        assert!(cached["native"]["invocation"].is_null());
        assert!(cached["native"]["accessible"].is_null());
        assert!(
            cached["blocked"]
                .as_str()
                .unwrap()
                .contains("previous full")
        );
        assert!(host.native_apply(None, &[choice(cached)]).is_err());
        assert!(
            host.native_apply(
                None,
                &[NativeChoice {
                    enabled: false,
                    ..choice(cached)
                }]
            )
            .is_err()
        );
    }
    let mut state = host.store.state().clone();
    let mut revoked = chosen.clone();
    revoked.accessible = Some(false);
    record_probe(
        &mut state.native,
        "codex",
        &state.providers["codex"],
        vec![revoked],
        true,
    );
    assert!(launch(&state, &agent).native_capabilities.is_empty());
    record(
        &mut state.native,
        "codex",
        &state.providers["codex"],
        vec![chosen],
    );
    assert_eq!(launch(&state, &agent).native_capabilities, ["app:Selected"]);
    assert_eq!(state.native.ordered(None).len(), 1);
}

#[test]
fn installed_only_requires_the_same_binding_and_respects_budgets() {
    let (_temp, host) = fixture(vec![offer("Catalog")]);
    let state = host.store.state();
    let base = &state.providers["codex"];
    for change in 0..4 {
        let mut inventory = state.native.clone();
        let mut account = base.clone();
        match change {
            0 => account.digest = "upgrade".into(),
            1 => account.cli_profile = Some("different".into()),
            2 => account.identity = "cli:new".into(),
            _ => account.connection_id = Some("replaced".into()),
        }
        record_probe(&mut inventory, "codex", &account, vec![], true);
        assert!(!inventory.has_items());
        assert!(inventory.scans["codex"].catalog_observed.is_none());
    }
    for (items, bytes) in [
        (1, MAX_METADATA_BYTES),
        (10, capability("Current").metadata_bytes()),
    ] {
        let mut inventory = state.native.clone();
        record_bounded(
            &mut inventory,
            "codex",
            base,
            vec![capability("Current")],
            true,
            items,
            bytes,
        );
        assert_eq!(inventory.scans["codex"].omitted, 1);
        assert_eq!(inventory.ordered(None).len(), 1);
        assert!(inventory.scans["codex"].offers.is_empty());
    }
}
