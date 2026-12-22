use super::*;
use crate::providers::{Error, Event, Observation};

fn stage(discovery: &Discovery, event: Event) {
    assert!(discovery.observe(Observation::Event(event)).is_none());
}

fn complete(discovery: &Discovery) {
    assert!(matches!(
        discovery.observe(Observation::Event(Event::Probed)),
        Some(Observation::Event(Event::Probed))
    ));
}

fn read(current: &Inventory, cursor: Option<&str>) -> Value {
    current
        .append(json!({"items":[],"warnings":[]}), None, cursor)
        .unwrap()
}

#[test]
fn a_preview_never_grants_access_or_changes_the_previous_catalog() {
    let (_temp, mut host) = fixture(vec![capability("Previous")]);
    let feed = Discovery::new(host.store.state(), "codex", true);
    let before = Inventory::capture(host.store.state());
    let observed = before.progress();
    let new = NativeCapability {
        id: "app:opaque".into(),
        description: "token=secret".into(),
        invocation: Some("inspect".into()),
        selectable: true,
        ..capability("New")
    };
    stage(
        &feed,
        Event::NativePreview(vec![
            capability("Previous"),
            new.clone(),
            capability("token=secret"),
        ]),
    );
    stage(&feed, Event::NativePreview(vec![new.clone()]));
    let mut preview = before.clone();
    feed.display(&mut preview);
    let progress = preview.progress();
    assert_eq!(progress["native_discovery"]["codex"], "discovering");
    assert_ne!(progress["native_revision"], observed["native_revision"]);
    assert_eq!(progress["native_stamp"], observed["native_stamp"]);
    assert!(progress["items"].is_null());
    let rows = read(&preview, None);
    assert_eq!(rows["native_revision"], progress["native_revision"]);
    assert_eq!(rows["items"].as_array().unwrap().len(), 2);
    assert_eq!(rows["items"][0]["name"], "Previous");
    assert!(rows["items"][0]["blocked"].is_null());
    let next = &rows["items"][1];
    assert_eq!(next["name"], "New");
    assert!(next["blocked"].is_string());
    assert_eq!(next["native"]["preview"], true);
    assert_eq!(next["native"]["selectable"], false);
    assert!(next["native"]["accessible"].is_null());
    for private in ["opaque", "secret", "inspect"] {
        assert!(!next.to_string().contains(private));
    }
    let old_choice = choice(next);
    assert!(
        preview
            .review(None, std::slice::from_ref(&old_choice))
            .is_err()
    );
    assert!(
        host.native_apply(None, std::slice::from_ref(&old_choice))
            .is_err()
    );
    assert!(!serde_json::to_string(&preview).unwrap().contains("New"));
    stage(&feed, Event::NativeInventory(vec![new]));
    let mut state = host.store.state().clone();
    let account = &state.providers["codex"];
    assert!(feed.publish(&mut state.native, "codex", account).is_err());
    complete(&feed);
    assert_eq!(before.progress(), Inventory::capture(&state).progress());
    feed.publish(&mut state.native, "codex", account).unwrap();
    host.store.commit(state).unwrap();
    assert!(host.native_apply(None, &[old_choice]).is_err());
    let ready = view(&host);
    assert_eq!(ready["native_discovery"]["codex"], "available");
    assert_eq!(ready["items"][0]["native"]["selectable"], true);
    host.native_apply(None, &[choice(&ready["items"][0])])
        .unwrap();
}

#[test]
fn independent_sources_can_publish_and_retry_without_leaking_late_results() {
    let (_temp, host) = fixture(vec![capability("Cached")]);
    let mut state = host.store.state().clone();
    let account = state.providers["codex"].clone();
    state.providers.insert("claude".into(), account.clone());
    let slow = Discovery::new(&state, "codex", false);
    let healthy = Discovery::new(&state, "claude", false);
    stage(&slow, Event::NativePreview(vec![capability("Unverified")]));
    stage(
        &healthy,
        Event::NativeInventory(vec![capability("Healthy")]),
    );
    complete(&healthy);
    healthy
        .publish(&mut state.native, "claude", &account)
        .unwrap();
    let mut snapshot = Inventory::capture(&state);
    slow.display(&mut snapshot);
    assert_eq!(snapshot.discovery["claude"], "available");
    assert_eq!(snapshot.discovery["codex"], "discovering");
    assert_eq!(snapshot.ordered(None).len(), 3);
    let stale = choice(&read(&Inventory::capture(host.store.state()), None)["items"][0]);
    for (error, expected) in [
        (Error::Timeout, "temporarily_unavailable"),
        (
            Error::Deadline(crate::providers::Deadline::Discovery),
            "temporarily_unavailable",
        ),
        (Error::InvalidAuth, "needs_authentication"),
        (Error::Protocol, "failed"),
    ] {
        state.native.failed("codex", &account, Some(&error));
        let snapshot = Inventory::capture(&state);
        assert_eq!(snapshot.discovery["codex"], expected);
        assert_eq!(snapshot.discovery["claude"], "available");
        assert!(snapshot.review(None, std::slice::from_ref(&stale)).is_err());
        assert_eq!(snapshot.ordered(None).len(), 2);
    }
    let retry = Discovery::new(&state, "codex", false);
    stage(&retry, Event::NativeInventory(vec![capability("Current")]));
    complete(&retry);
    retry.publish(&mut state.native, "codex", &account).unwrap();
    let current = Inventory::capture(&state);
    assert_eq!(current.discovery["codex"], "available");
    assert!(!read(&current, None).to_string().contains("Cached"));
    let prior_stamp = current.stamp();
    let other = state.providers.get_mut("codex").unwrap();
    other.connection_id = Some("next".into());
    stage(&slow, Event::NativeInventory(vec![capability("Late")]));
    complete(&slow);
    assert!(slow.publish(&mut state.native, "codex", other).is_err());
    let mut current = Inventory::capture(&state);
    slow.display(&mut current);
    assert_ne!(current.stamp(), prior_stamp);
    assert!(!current.discovery.contains_key("codex"));
    assert_eq!(current.ordered(None).len(), 1);
}

#[test]
fn mixed_partial_pages_preserve_every_healthy_tool_and_reject_old_cursors() {
    let (_temp, host) = fixture(vec![]);
    let mut state = host.store.state().clone();
    let feed = Discovery::new(&state, "codex", false);
    let mut total = 0;
    for count in [10, 100, 500, 1001] {
        let page: Vec<_> = (total..total + count)
            .map(|n| NativeCapability {
                kind: "tool".into(),
                ..capability(&format!("Tool {n}"))
            })
            .collect();
        stage(&feed, Event::NativePreview(page.clone()));
        stage(&feed, Event::NativeInventory(page));
        total += count;
        let mut snapshot = Inventory::capture(&state);
        feed.display(&mut snapshot);
        assert_eq!(snapshot.ordered(None).len(), total);
    }
    let mut preview = Inventory::capture(&state);
    feed.display(&mut preview);
    let old = read(&preview, None);
    let old_cursor = old["native_cursor"].as_str().unwrap();
    stage(
        &feed,
        Event::NativePreview(vec![capability("Later preview")]),
    );
    let mut newer = Inventory::capture(&state);
    feed.display(&mut newer);
    assert_ne!(
        preview.progress()["native_revision"],
        newer.progress()["native_revision"]
    );
    let mut pinned = read(&newer, Some(old_cursor));
    let mut visible = old["items"].as_array().unwrap().len();
    loop {
        assert_eq!(old["native_revision"], pinned["native_revision"]);
        assert!(!pinned.to_string().contains("Later preview"));
        visible += pinned["items"].as_array().unwrap().len();
        let Some(cursor) = pinned["native_cursor"].as_str() else {
            break;
        };
        pinned = read(&newer, Some(cursor));
    }
    assert_eq!(visible, total);
    stage(
        &feed,
        Event::NativeInventory(vec![NativeCapability {
            partial: true,
            ..Default::default()
        }]),
    );
    complete(&feed);
    feed.publish(&mut state.native, "codex", &state.providers["codex"])
        .unwrap();
    let current = Inventory::capture(&state);
    assert_eq!(current.discovery["codex"], "partial");
    assert!(
        current
            .append(json!({"items":[],"warnings":[]}), None, Some(old_cursor))
            .is_err()
    );
    let mut page = read(&current, None);
    assert!(page["warnings"][0].as_str().unwrap().contains("partial"));
    let mut seen = BTreeSet::new();
    loop {
        assert!(page.to_string().len() < MAX_FRAME_BYTES - 1024);
        for item in page["items"].as_array().unwrap() {
            assert!(item["blocked"].is_null());
            assert!(seen.insert(item["name"].as_str().unwrap().to_owned()));
        }
        let Some(cursor) = page["native_cursor"].as_str() else {
            break;
        };
        page = read(&current, Some(cursor));
    }
    assert_eq!(seen.len(), total);
}

#[test]
fn an_in_flight_refresh_rechecks_live_assignments_and_dependency_scope() {
    let selected = NativeCapability {
        selectable: true,
        parents: vec!["mcp:original".into()],
        ..capability("Lookup")
    };
    let (_temp, mut host) = fixture(vec![selected.clone()]);
    let feed = Discovery::new(host.store.state(), "codex", true);
    let progress = inspection::Settings::capture(&host)
        .execute(&SettingsAction::NativeProgress {}, "status")
        .unwrap();
    let current = view(&host);
    assert_eq!(progress["native_revision"], current["native_revision"]);
    assert!(progress["items"].is_null());
    host.native_apply(None, &[choice(&current["items"][0])])
        .unwrap();
    let mut state = host.store.state().clone();
    let agent = state.chats[MAIN].agent.clone();
    assert_eq!(launch(&state, &agent).native_capabilities, ["app:Lookup"]);
    stage(
        &feed,
        Event::NativeInventory(vec![NativeCapability {
            parents: vec!["mcp:different".into()],
            ..selected
        }]),
    );
    complete(&feed);
    feed.publish(&mut state.native, "codex", &state.providers["codex"])
        .unwrap();
    assert!(launch(&state, &agent).native_capabilities.is_empty());
    let updated = read(&Inventory::capture(&state), None);
    assert_eq!(updated["items"][0]["changed"], true);
    assert_eq!(updated["items"][0]["saved_enabled"], true);
    assert_eq!(updated["items"][0]["enabled"], false);
}

#[test]
fn a_cold_timeout_can_show_source_relationships_but_never_grants_access() {
    let (_temp, mut host) = fixture(vec![]);
    let mut state = host.store.state().clone();
    let feed = Discovery::new(&state, "codex", true);
    let server = NativeCapability {
        kind: "mcp".into(),
        id: "mcp:opaque-provider-id".into(),
        organization: true,
        excludable: true,
        ..capability("Directory")
    };
    let tool = NativeCapability {
        kind: "tool".into(),
        parents: vec![server.id.clone()],
        selectable: true,
        ..capability("Search")
    };
    stage(&feed, Event::NativePreview(vec![server, tool]));
    let mut active = Inventory::capture(&state);
    feed.display(&mut active);
    let items = &active.previews["codex"][0].items;
    let (id, server) = items.iter().find(|(_, row)| row.kind == "mcp").unwrap();
    assert!(server.organization && !server.excludable && server.id.is_empty());
    let tool = items.values().find(|row| row.kind == "tool").unwrap();
    assert!(!tool.selectable && tool.accessible.is_none());
    assert_eq!(tool.parents.as_slice(), std::slice::from_ref(id));
    let error = Error::Deadline(crate::providers::Deadline::Discovery);
    state.native.failed_probe(
        "codex",
        &state.providers["codex"],
        Some(&error),
        Some(&feed),
    );
    assert!(
        !serde_json::to_string(&state.native)
            .unwrap()
            .contains("Search")
    );
    host.store.commit(state.clone()).unwrap();
    let catalog = view(&host);
    assert_eq!(
        catalog["native_discovery"]["codex"],
        "temporarily_unavailable"
    );
    assert_eq!(catalog["items"].as_array().unwrap().len(), 2);
    assert!(!catalog.to_string().contains("opaque-provider-id"));
    for row in catalog["items"].as_array().unwrap() {
        assert!(row["blocked"].is_string());
        assert!(row["native"]["accessible"].is_null());
        assert_ne!(row["native"]["preview"], true);
        assert!(host.native_apply(None, &[choice(row)]).is_err());
    }
    for error in [Error::InvalidAuth, Error::Uncertain, Error::Protocol] {
        state.native.failed_probe(
            "codex",
            &state.providers["codex"],
            Some(&error),
            Some(&feed),
        );
        host.store.commit(state.clone()).unwrap();
        assert!(view(&host)["items"].as_array().unwrap().is_empty());
    }
    state.providers.get_mut("codex").unwrap().connection_id = Some("changed".into());
    state.native.failed_probe(
        "codex",
        &state.providers["codex"],
        Some(&error),
        Some(&feed),
    );
    host.store.commit(state).unwrap();
    assert!(view(&host)["items"].as_array().unwrap().is_empty());
}

#[test]
fn partial_verification_grants_only_returned_rows_and_retains_missing_labels_until_retry() {
    let previous = NativeCapability {
        selectable: true,
        invocation: Some("unused".into()),
        ..capability("Previous")
    };
    let (_temp, mut host) = fixture(vec![previous]);
    let before = view(&host);
    let healthy = NativeCapability {
        selectable: true,
        ..capability("Current")
    };
    for _ in 0..2 {
        let mut state = host.store.state().clone();
        let feed = Discovery::new(&state, "codex", true);
        let category = |id: &str| NativeCapability {
            id: id.into(),
            kind: "partial".into(),
            partial: true,
            ..Default::default()
        };
        stage(
            &feed,
            Event::NativeInventory(vec![
                healthy.clone(),
                category("plugins"),
                category("mcp"),
                category("opaque-category"),
            ]),
        );
        complete(&feed);
        feed.publish(&mut state.native, "codex", &state.providers["codex"])
            .unwrap();
        host.store.commit(state).unwrap();
        let updated = view(&host);
        assert_eq!(updated["native_discovery"]["codex"], "partial");
        assert_eq!(updated["file_warning_count"], 0);
        let mixed = Inventory::display(&host)
            .append(
                json!({"items":[],"warnings":["Local file unavailable."]}),
                None,
                None,
            )
            .unwrap();
        assert_eq!(mixed["file_warning_count"], 1);
        assert_eq!(mixed["warnings"][0], "Local file unavailable.");
        assert_eq!(mixed["warnings"].as_array().unwrap().len(), 2);
        assert!(!updated.to_string().contains("opaque-category"));
        let warning = updated["warnings"][0].as_str().unwrap();
        assert!(warning.contains("plugins") && warning.contains("MCP servers"));
        let rows = updated["items"].as_array().unwrap();
        assert_eq!(rows.len(), 2);
        let stale = rows.iter().find(|row| row["name"] == "Previous").unwrap();
        assert_eq!(stale["id"], before["items"][0]["id"]);
        assert!(stale["blocked"].is_string() && stale["native"]["invocation"].is_null());
        assert!(host.native_apply(None, &[choice(stale)]).is_err());
        assert!(
            host.native_apply(None, &[choice(&before["items"][0])])
                .is_err()
        );
        let verified = rows.iter().find(|row| row["name"] == "Current").unwrap();
        assert!(verified["blocked"].is_null());
        host.native_apply(None, &[choice(verified)]).unwrap();
        let state = host.store.state();
        assert_eq!(
            launch(state, &state.chats[MAIN].agent).native_capabilities,
            ["app:Current"]
        );
    }
    let mut state = host.store.state().clone();
    record(
        &mut state.native,
        "codex",
        &state.providers["codex"],
        vec![healthy],
    );
    host.store.commit(state).unwrap();
    let complete = view(&host);
    assert_eq!(complete["native_discovery"]["codex"], "available");
    assert_eq!(complete["items"].as_array().unwrap().len(), 1);
    assert!(!complete.to_string().contains("Previous"));
}
