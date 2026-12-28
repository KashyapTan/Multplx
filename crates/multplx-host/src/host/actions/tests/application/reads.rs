use super::*;

fn inspect(name: &str) -> Value {
    json!({"request": json!({"action":"inspect","operation":name}).to_string()})
}

fn deferred(host: &mut Host, actor: &Target, call: &str, name: &str) {
    assert!(matches!(
        host.call(actor, call, "mx_application", inspect(name)),
        Ok(None)
    ));
}

fn finish(host: &mut Host) {
    let Update::Inspection(id, mcp, result) =
        host.inbox.recv_timeout(Duration::from_secs(10)).unwrap()
    else {
        panic!("expected application inspection");
    };
    host.finish_inspection(id, mcp, result)
        .unwrap_or_else(|e| panic!("{}", e.1));
}

#[test]
fn inventory_read_keeps_owner_available_and_commits_against_current_state() {
    let (_temp, mut host, main) = fixture();
    register(&mut host);
    let cursor = host.store.cursor();
    deferred(&mut host, &main, "scan", "library_scan");
    deferred(&mut host, &main, "scan", "library_scan");
    let edit = json!({"request":json!({"action":"set","revision":1,"values":{"chat.text_size":20}}).to_string()});
    assert!(matches!(
        host.call(&main, "scan", "mx_application", edit.clone()),
        Ok(None)
    ));
    assert_eq!(host.application_reads.len(), 1);
    assert_eq!(host.store.cursor(), cursor);
    assert_eq!(read(&mut host)["values"]["chat.text_size"], 16);
    for command in [
        Command::Health,
        Command::Send {
            chat_reference_ids: vec![],
            target: main.clone(),
            text: "while reading".into(),
            attachments: vec![],
            mode: BusyMode::Queue,
        },
    ] {
        assert!(
            host.handle(&Request {
                v: VERSION,
                id: "checking".into(),
                command
            })
            .is_ok()
        );
    }
    let cursor = host.store.cursor();
    let (pending, result) = receive_read(&mut host, &main, "scan");
    let saved = pending
        .accept(&mut host, &main, result)
        .unwrap_or_else(|e| panic!("{}", e.1));
    assert!(saved["items"].is_array());
    assert_eq!(host.store.cursor(), cursor + 1);
    assert_eq!(host.store.state().chats[MAIN].queue.items().len(), 1);
    assert_eq!(
        call(
            &mut host,
            &main,
            "scan",
            "mx_application",
            inspect("library_scan")
        ),
        saved
    );
    assert!(matches!(
        host.call(&main, "scan", "mx_application", edit),
        Err(Fault("conflict", _))
    ));
    assert_eq!(host.store.cursor(), cursor + 1);
}

#[test]
fn late_tool_results_never_cross_to_the_app_or_a_replacement_turn() {
    let (_temp, mut host, main) = fixture();
    for id in ["list", "scan"] {
        deferred(&mut host, &main, id, "library_list");
    }
    assert!(matches!(
        host.call(&main, "full", "mx_application", inspect("library_scan")),
        Err(Fault("busy", _))
    ));
    deferred(&mut host, &main, "servers", "mcp");
    let cursor = host.store.cursor();
    host.expire_change_reads(Instant::now() + Duration::from_secs(90))
        .unwrap_or_else(|e| panic!("{}", e.1));
    assert!(host.application_reads.is_empty());
    assert!(host.results.is_empty());
    assert_eq!(host.readers.len(), 3);
    assert!(matches!(
        host.call(&main, "list", "mx_application", inspect("library_list")),
        Err(Fault("busy", _))
    ));
    for _ in 0..3 {
        finish(&mut host);
    }
    assert!(host.readers.is_empty());
    assert!(host.results.is_empty());
    assert_eq!(host.store.cursor(), cursor);
    deferred(&mut host, &main, "replacement", "library_list");
    settle(&mut host, &main);
    let cursor = host.store.cursor();
    finish(&mut host);
    assert!(host.results.is_empty());
    assert_eq!(host.store.cursor(), cursor);
}

#[test]
fn inventory_reads_recheck_revisions_and_cli_authorization() {
    let (_temp, mut host, main) = fixture();
    deferred(&mut host, &main, "stale", "library_list");
    let mut state = host.store.state().clone();
    state.native.changed();
    host.store.commit(state).unwrap();
    let cursor = host.store.cursor();
    let (pending, result) = receive_read(&mut host, &main, "stale");
    assert!(pending.accept(&mut host, &main, result).is_err());
    assert_eq!(host.store.cursor(), cursor);
    let cli = json!({"action":"external","request":{"action":"inspect","operation":"mcp"}});
    assert!(app(&mut host, "disabled", cli.clone()).is_err());
    assert!(host.readers.is_empty());
    app(
        &mut host,
        "enable",
        json!({"action":"set","revision":0,"values":{"application.cli_access":true}}),
    )
    .unwrap();
    assert!(
        matches!(app(&mut host,"external",cli),Ok(Reply::Receipt{status,..}) if status=="pending")
    );
    app(
        &mut host,
        "revoke",
        json!({"action":"set","revision":1,"values":{"application.cli_access":false}}),
    )
    .unwrap();
    finish(&mut host);
    assert!(matches!(&host.results[..],[Reply::Error { id, .. }] if id=="external"));
}
