use super::*;

fn probe(installed_only: bool) -> Adapter {
    let mut a = new(&Config {
        provider: "codex".into(),
        version: "0.174.0".into(),
        home: "/provider".into(),
        cwd: "/test".into(),
        existing_codex: Some("a".repeat(64)),
        codex_home: Some("/cli".into()),
        codex_store: Some("file".into()),
        account: Some(format!("cli:{}", "a".repeat(64))),
        probe: true,
        usage_only: true,
        discovery: true,
        installed_only,
        ..Default::default()
    })
    .unwrap();
    a.phase = Phase::Opening;
    a.discovery.opened = Some(Instant::now());
    a
}

fn inventory(output: &[Output]) -> &[Capability] {
    let [
        Output::Event(Event::NativeInventory(rows)),
        Output::Event(Event::Probed),
    ] = output
    else {
        panic!("missing final discovery evidence")
    };
    rows
}

#[test]
fn idle_categories_complete_only_after_observed_rows() {
    let mut a = probe(true);
    a.discovery
        .configured(&json!({"mcp_servers":{"local":{"enabled":true}}}));
    a.begin_discovery(&mut vec![]);
    let deadline = *a.discovery.deadlines.values().max().unwrap();
    assert!(a.discovery_tick(deadline).is_empty());
    assert_eq!(a.waiting.len(), 4);
    let reply = a.frame(json!({"id":1,"result":{"data":[{"cwd":"/test","skills":[{"name":"guide","enabled":true}]}]}})).unwrap();
    assert!(matches!(
        &reply[..],
        [Output::Event(Event::NativePreview(_))]
    ));
    let completed = a.discovery_tick(deadline);
    let rows = inventory(&completed);
    let local = rows.iter().find(|row| row.name == "local").unwrap();
    assert!(local.partial && !local.selectable && !local.excludable);
    assert_eq!(local.accessible, Some(false));
    assert!(
        rows.iter()
            .any(|row| row.name == "guide" && row.accessible == Some(true))
    );
    assert_eq!(
        rows.iter()
            .filter(|row| row.kind == "partial" && row.partial)
            .map(|row| row.id.as_str())
            .collect::<Vec<_>>(),
        ["installed", "mcp", "plugins"]
    );
    assert!(a.discovery_tick(deadline + TOTAL).is_empty());
    assert!(
        a.handle(Input::Frame(json!({"id":2,"result":{"data":[]}})))
            .is_err()
    );
}

#[test]
fn expired_ids_cannot_change_a_later_live_page() {
    let mut a = probe(true);
    a.discover(Rpc::InstalledPlugins, None);
    a.discover(Rpc::Servers, None);
    let deadline = Instant::now();
    a.discovery.deadlines.insert(1, deadline);
    a.frame(json!({"id":2,"result":{"data":[{"name":"online","runtimeStatus":"connected"}],"nextCursor":"more"}})).unwrap();
    assert!(a.discovery_tick(deadline).is_empty());
    assert!(matches!(a.waiting.get(&3), Some(Rpc::Servers)));
    assert!(matches!(
        a.discovery.expired.get(&1),
        Some(Rpc::InstalledPlugins)
    ));
    let raw = br#"{"id":1,"result":{"marketplaces":[{"plugins":[{"name":"late","id":"late@org","installed":true}]}]}}"#;
    let reply = a.large_frame(raw).unwrap();
    assert!(a.frame(reply).unwrap().is_empty());
    assert!(a.large_frame(raw).is_err());
    let out = a
        .frame(json!({"id":3,"result":{"data":[{"name":"second","runtimeStatus":"connected"}]}}))
        .unwrap();
    let rows = inventory(&out);
    assert_eq!(rows.len(), 3);
    assert!(rows.iter().any(|row| row.id == "plugins" && row.partial));
    for name in ["online", "second"] {
        assert!(
            rows.iter()
                .any(|row| row.name == name && row.accessible == Some(true))
        );
    }
}

#[test]
fn explicit_refresh_allows_a_minute_and_caps_a_stream_of_new_pages() {
    let mut a = probe(false);
    a.discover(Rpc::Servers, None);
    a.discover(Rpc::Installed, None);
    a.frame(json!({"id":2,"result":{"apps":[{"id":"docs","callable":true}]}}))
        .unwrap();
    let start = a.discovery.opened.unwrap();
    assert!(a.discovery_tick(start + Duration::from_secs(60)).is_empty());
    assert!(matches!(a.waiting.get(&1), Some(Rpc::Servers)));
    a.frame(json!({"id":1,"result":{"data":[{"name":"delayed","runtimeStatus":"connected"}],"nextCursor":"more"}})).unwrap();
    // A page issued at second 60 would outlive the aggregate deadline.
    a.discovery
        .deadlines
        .insert(3, start + Duration::from_secs(60) + FULL_IDLE);
    assert!(a.discovery_tick(start + FULL_IDLE).is_empty());
    let out = a.discovery_tick(start + TOTAL);
    let rows = inventory(&out);
    assert!(
        rows.iter()
            .any(|row| row.name == "delayed" && row.accessible == Some(true))
    );
    assert!(rows.iter().any(|row| row.id == "mcp" && row.partial));
}

#[test]
fn conflicting_sources_across_pages_fence_the_server_and_all_its_tools() {
    for configured in [false, true] {
        for (source, connector) in [
            ("project", "second"),
            ("managed", "first"),
            ("managed", "second"),
        ] {
            let mut inventory = Inventory::default();
            if configured {
                inventory.configured(&json!({"mcp_servers":{"shared":{"enabled":true}}}));
            }
            let page = |source: &str, connector: &str, tool: &str| {
                json!({"data":[{
                    "name":"shared","source":source,"connectorId":connector,
                    "runtimeStatus":"connected","authStatus":"oAuth",
                    "tools":{(tool):{"name":tool}}
                }]})
            };
            inventory
                .servers(&page("project", "first", "earlier"))
                .unwrap();
            inventory
                .servers(&page(source, connector, "later"))
                .unwrap();
            inventory
                .servers(&page("project", "first", "again"))
                .unwrap();
            let Output::Event(Event::NativeInventory(rows)) = inventory.finish() else {
                panic!()
            };
            assert_eq!(rows.len(), 4);
            let server = rows.iter().find(|row| row.kind == "mcp").unwrap();
            assert_eq!(server.id == "mcp:shared", configured);
            assert!(server.parents.is_empty());
            for row in &rows {
                assert!(row.restricted && row.partial && !row.excludable && !row.selectable);
                assert!(row.authenticated.is_none() && row.accessible == Some(false));
                if row.kind == "tool" {
                    assert_eq!(row.parents.as_slice(), std::slice::from_ref(&server.id));
                }
            }
        }
    }
}

#[test]
fn matching_source_pages_keep_existing_configured_identity() {
    let mut inventory = Inventory::default();
    inventory.configured(&json!({"mcp_servers":{"shared":{"enabled":true}}}));
    for tool in ["one", "two"] {
        inventory
            .servers(&json!({"data":[{
                "name":"shared","source":"user","runtimeStatus":"connected",
                "tools":{(tool):{"name":tool}}
            }]}))
            .unwrap();
    }
    let Output::Event(Event::NativeInventory(rows)) = inventory.finish() else {
        panic!()
    };
    assert_eq!(rows.len(), 3);
    assert!(
        rows.iter()
            .all(|row| !row.restricted && !row.partial && row.accessible == Some(true))
    );
    assert!(
        rows.iter()
            .any(|row| row.id == "mcp:shared" && row.excludable)
    );
}
