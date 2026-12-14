use super::*;
use tempfile::TempDir;

fn request(id: &str, command: Command) -> Request {
    Request {
        v: VERSION,
        id: id.into(),
        command,
    }
}

fn connect(host: &mut Host) -> Agent {
    let Ok(Reply::Snapshot { snapshot, .. }) = host.handle(&request("hello", Command::Hello))
    else {
        panic!()
    };
    snapshot
        .agents
        .into_iter()
        .find(|x| x.target.conversation_id == MAIN)
        .unwrap()
}

fn queued(target: &Target, text: &str) -> Request {
    request(
        "send",
        Command::Send {
            target: target.clone(),
            text: text.into(),
            attachments: vec![],
            mode: BusyMode::Queue,
        },
    )
}

#[test]
fn hello_required_and_exact_target_before_any_effect() {
    let tmp = TempDir::new().unwrap();
    let mut host = Host::open(&tmp.path().join("workspace")).unwrap();
    assert!(matches!(
        host.handle(&request("s", Command::Snapshot)),
        Err(Fault("hello_required", _))
    ));
    let target = connect(&mut host).target;
    let cursor = host.store.cursor();
    for stale in [
        Target {
            owner_id: "previous".into(),
            ..target.clone()
        },
        Target {
            attempt_id: "replacement".into(),
            ..target.clone()
        },
        Target {
            home_id: "other".into(),
            ..target.clone()
        },
        Target {
            execution_id: "other".into(),
            ..target.clone()
        },
        Target {
            session_id: Some("thread".into()),
            ..target.clone()
        },
        Target {
            turn_id: Some("turn".into()),
            ..target.clone()
        },
        Target {
            revision: 2,
            ..target.clone()
        },
    ] {
        for command in [
            queued(&stale, "review").command,
            Command::Stop {
                target: stale.clone(),
            },
            Command::Cleanup {
                target: stale.clone(),
            },
            Command::Retire {
                target: stale.clone(),
            },
            Command::Open {
                target: stale.clone(),
            },
            Command::Quit {
                target: stale.clone(),
            },
        ] {
            assert!(matches!(
                host.handle(&request("wrong", command)),
                Err(Fault("stale_target", _))
            ));
        }
    }
    assert_eq!(host.store.cursor(), cursor);
    assert!(!host.quitting);
}

#[test]
fn held_edit_and_receipt_survive_lost_connection_without_resubmitting() {
    let tmp = TempDir::new().unwrap();
    let mut first = Host::open(&tmp.path().join("workspace")).unwrap();
    assert!(Host::open(&tmp.path().join("workspace")).is_err());
    let target = connect(&mut first).target;
    let send = queued(&target, "Original");
    let Ok(saved) = first.handle(&send) else {
        panic!()
    };
    let item_id = connect(&mut first).queue[0].id.clone();
    assert!(
        first
            .handle(&request(
                "hold",
                Command::Hold {
                    target: target.clone(),
                    item_id
                }
            ))
            .is_ok()
    );
    drop(first);
    let mut second = Host::open(&tmp.path().join("workspace")).unwrap();
    let agent = connect(&mut second);
    assert_ne!(target.owner_id, agent.target.owner_id);
    assert_eq!(target.home_id, agent.target.home_id);
    assert!(agent.queue[0].held);
    let cursor = second.store.cursor();
    assert_eq!(second.handle(&send).ok(), Some(saved));
    assert!(matches!(
        second.handle(&queued(&target, "Changed")),
        Err(Fault("conflict", _))
    ));
    assert_eq!(second.store.cursor(), cursor);
    let edit = Command::Edit {
        target: agent.target,
        item_id: agent.queue[0].id.clone(),
        text: "Revised".into(),
        attachments: vec![],
    };
    assert!(second.handle(&request("edit", edit)).is_ok());
    let edited = connect(&mut second);
    assert_eq!(edited.queue.len(), 1);
    assert_eq!(edited.queue[0].text, "Revised");
    assert!(!edited.queue[0].held);
    assert!(edited.messages.is_empty());
}

#[test]
fn routed_delivery_is_not_an_editable_draft() {
    let tmp = TempDir::new().unwrap();
    let mut host = Host::open(&tmp.path().join("workspace")).unwrap();
    let target = connect(&mut host).target;
    let mut next = host.store.state().clone();
    next.route(
        &target,
        queue::Message {
            id: "answer-1".into(),
            text: "Brief 1".into(),
            attachments: vec![],
        },
    )
    .unwrap();
    host.store.commit(next).unwrap();
    let item_id = connect(&mut host).queue[0].id.clone();
    for command in [
        Command::Delete {
            target: target.clone(),
            item_id: item_id.clone(),
        },
        Command::Hold {
            target: target.clone(),
            item_id: item_id.clone(),
        },
    ] {
        assert!(matches!(
            host.handle(&request("change", command)),
            Err(Fault("invalid_state", _))
        ));
    }
    assert_eq!(connect(&mut host).queue[0].text, "Brief 1");
}

#[test]
fn read_only_settings_run_outside_the_writer_and_leave_no_receipt() {
    let tmp = TempDir::new().unwrap();
    let mut host = Host::open(&tmp.path().join("workspace")).unwrap();
    let target = connect(&mut host).target;
    let before = host.store.cursor();
    let read = request(
        "inspect",
        Command::Settings {
            target,
            action: SettingsAction::Models,
        },
    );
    assert!(matches!(host.handle(&read),Ok(Reply::Receipt{status,..}) if status=="pending"));
    assert!(matches!(host.handle(&read), Err(Fault("busy", _))));
    let end = Instant::now() + Duration::from_secs(5);
    while host.results.is_empty() && Instant::now() < end {
        host.pump().unwrap_or_else(|e| panic!("{}", e.1));
        std::thread::yield_now();
    }
    assert!(matches!(host.results.pop(),Some(Reply::Settings{id,..}) if id=="inspect"));
    assert_eq!(host.store.cursor(), before);
}

#[test]
fn quit_receipt_is_final_only_after_settlement() {
    let tmp = TempDir::new().unwrap();
    let mut host = Host::open(&tmp.path().join("workspace")).unwrap();
    let target = connect(&mut host).target;
    let quit = request("quit", Command::Quit { target });
    assert!(matches!(host.handle(&quit),Ok(Reply::Receipt{status,..}) if status=="uncertain"));
    host.drain().unwrap_or_else(|e| panic!("{}", e.1));
    assert!(matches!(host.settle_quit("quit"), Ok(true)));
    assert!(matches!(host.handle(&quit),Ok(Reply::Receipt{status,..}) if status=="saved"));
}

#[test]
fn conditional_quit_never_stops_unseen_work() {
    let tmp = TempDir::new().unwrap();
    let mut host = Host::open(&tmp.path().join("workspace")).unwrap();
    let target = connect(&mut host).target;
    let cursor = host.store.cursor();
    host.handle(&queued(&target, "pending"))
        .unwrap_or_else(|e| panic!("{}", e.1));
    let current = host.store.cursor();
    for command in [
        Command::QuitConfirmed {
            target: target.clone(),
            cursor,
        },
        Command::QuitForUpdate {
            target: target.clone(),
            cursor,
        },
    ] {
        assert!(matches!(
            host.handle(&request("old", command)),
            Err(Fault("stale_target", _))
        ));
        assert_eq!(host.store.cursor(), current);
        assert!(!host.quitting);
    }
    let update = request(
        "update",
        Command::QuitForUpdate {
            target: target.clone(),
            cursor: current,
        },
    );
    assert!(matches!(
        host.handle(&update),
        Err(Fault("invalid_state", _))
    ));
    assert!(!host.quitting);
    let confirmed = request(
        "confirmed",
        Command::QuitConfirmed {
            target,
            cursor: current,
        },
    );
    assert!(matches!(host.handle(&confirmed),Ok(Reply::Receipt{status,..}) if status=="uncertain"));
    assert!(host.quitting);
    assert!(host.store.state().chats[MAIN].queue.paused());
}

#[test]
fn lifecycle_wire_checks_both_targets_and_requires_a_cursor() {
    let tmp = TempDir::new().unwrap();
    let mut host = Host::open(&tmp.path().join("workspace")).unwrap();
    let target = connect(&mut host).target;
    for command in [
        Command::EndSession {
            target: target.clone(),
        },
        Command::Transfer {
            target: target.clone(),
            parent: target.clone(),
        },
        Command::QuitConfirmed {
            target: target.clone(),
            cursor: 0,
        },
        Command::QuitForUpdate {
            target: target.clone(),
            cursor: 0,
        },
    ] {
        let expected = request("check", command);
        assert_eq!(
            Request::decode(&serde_json::to_vec(&expected).unwrap()).unwrap(),
            expected
        );
    }
    let invalid = Target {
        epoch: 0,
        ..target.clone()
    };
    assert!(
        request(
            "transfer",
            Command::Transfer {
                target: target.clone(),
                parent: invalid
            }
        )
        .validate()
        .is_err()
    );
    let missing = serde_json::json!({"v":1,"id":"bad","op":"quit_for_update","target":target});
    assert!(Request::decode(missing.to_string().as_bytes()).is_err());
}

#[test]
fn sign_out_is_bound_to_the_account_the_user_reviewed() {
    let tmp = TempDir::new().unwrap();
    let mut host = Host::open(&tmp.path().join("workspace")).unwrap();
    let target = connect(&mut host).target;
    let mut state = host.store.state().clone();
    state.providers.insert(
        "codex".into(),
        setup::Account {
            identity: "replacement".into(),
            ..Default::default()
        },
    );
    let before = host.store.commit(state).unwrap();
    let refresh = request(
        "quota",
        Command::RefreshUsage {
            target: target.clone(),
            provider: "codex".into(),
            account: "previous".into(),
        },
    );
    assert_eq!(
        serde_json::to_value(&refresh).unwrap()["op"],
        "refresh_usage"
    );
    assert!(matches!(
        host.handle(&refresh),
        Err(Fault("stale_target", _))
    ));
    let reviewed = request(
        "sign-out",
        Command::SignOut {
            target,
            provider: "codex".into(),
            account: "previous".into(),
        },
    );
    let value = serde_json::to_value(&reviewed).unwrap();
    assert_eq!(value["op"], "sign_out");
    let decoded = Request::decode(value.to_string().as_bytes()).unwrap();
    assert!(matches!(
        host.handle(&decoded),
        Err(Fault("stale_target", _))
    ));
    assert_eq!(host.store.cursor(), before);
    assert_eq!(
        host.store.state().providers["codex"].identity,
        "replacement"
    );
    assert!(host.runs.is_empty());
    assert!(host.store.state().operations.is_empty());
}
