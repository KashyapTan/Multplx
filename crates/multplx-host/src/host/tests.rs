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

fn concurrency_request(target: &Target, id: &str, action: SettingsAction) -> Request {
    request(
        id,
        Command::Settings {
            target: target.clone(),
            action,
        },
    )
}

#[test]
fn concurrency_wire_requires_bounded_main_settings() {
    let tmp = TempDir::new().unwrap();
    let mut host = Host::open(&tmp.path().join("workspace")).unwrap();
    let mut target = connect(&mut host).target;
    let save = |target: &Target, expected: u16, limit: u16| {
        concurrency_request(
            target,
            "change",
            SettingsAction::SaveConcurrency { expected, limit },
        )
    };
    let req = save(&target, 8, 20);
    let mut wire = serde_json::to_value(&req).unwrap();
    assert_eq!(wire["action"]["kind"], "save_concurrency");
    assert_eq!(
        Request::decode(&serde_json::to_vec(&wire).unwrap()).unwrap(),
        req
    );
    let before = host.store.cursor();
    for value in [
        serde_json::json!(0),
        serde_json::json!(-1),
        serde_json::json!(21),
        serde_json::json!(3.5),
        serde_json::json!("8"),
        serde_json::json!(null),
    ] {
        wire["action"]["limit"] = value;
        assert!(Request::decode(&serde_json::to_vec(&wire).unwrap()).is_err());
    }
    assert!(save(&target, 0, 1).validate().is_err());
    assert!(host.handle(&save(&target, 8, 0)).is_err());
    target.turn_id = Some("stale".into());
    assert!(matches!(
        host.handle(&save(&target, 8, 1)),
        Err(Fault("stale_target", _))
    ));
    target.task_id = "child".into();
    assert!(save(&target, 8, 1).validate().is_err());
    assert_eq!(host.store.cursor(), before);
}

#[test]
fn concurrency_receipt_and_limit_survive_restart_without_resubmission() {
    let tmp = TempDir::new().unwrap();
    let home = tmp.path().join("workspace");
    let mut host = Host::open(&home).unwrap();
    let target = connect(&mut host).target;
    let read = |t: &Target| concurrency_request(t, "inspect", SettingsAction::Concurrency);
    assert!(SettingsAction::Concurrency.is_read());
    let before = host.store.cursor();
    let Ok(Reply::Settings { value, .. }) = host.handle(&read(&target)) else {
        panic!()
    };
    assert_eq!(
        value,
        serde_json::json!({"min":1,"max":20,"limit":8,"active":0})
    );
    assert_eq!(host.store.cursor(), before);
    let saved = concurrency_request(
        &target,
        "change",
        SettingsAction::SaveConcurrency {
            expected: 8,
            limit: 1,
        },
    );
    let Ok(receipt) = host.handle(&saved) else {
        panic!()
    };
    assert!(matches!(&receipt,Reply::Receipt{status,..} if status=="saved"));
    assert!(host.store.state().operations.is_empty());
    drop(host);
    let mut host = Host::open(&home).unwrap();
    let current = connect(&mut host).target;
    assert_ne!(target.epoch, current.epoch);
    let before = host.store.cursor();
    assert_eq!(host.handle(&saved).ok(), Some(receipt));
    assert!(matches!(
        host.handle(&concurrency_request(
            &current,
            "change",
            SettingsAction::SaveConcurrency {
                expected: 1,
                limit: 2
            }
        )),
        Err(Fault("conflict", _))
    ));
    assert!(matches!(
        host.handle(&concurrency_request(
            &current,
            "stale",
            SettingsAction::SaveConcurrency {
                expected: 8,
                limit: 2
            }
        )),
        Err(Fault("conflict", _))
    ));
    let Ok(Reply::Settings { value, .. }) = host.handle(&read(&current)) else {
        panic!()
    };
    assert_eq!(value["limit"], 1);
    assert_eq!(host.store.cursor(), before);
}

#[test]
fn concurrency_increase_schedules_queued_worker_without_releasing_uncertainty() {
    let tmp = TempDir::new().unwrap();
    let mut host = Host::open(&tmp.path().join("workspace")).unwrap();
    let target = connect(&mut host).target;
    let mut state = host.store.state().clone();
    state.tree.set_concurrency(1).unwrap();
    let items = ["first", "waiting"].map(|id| BatchItem {
        id: id.into(),
        name: id.into(),
        role: "researcher".into(),
        text: "Review".into(),
        provider: "codex".into(),
        model: "fixture".into(),
        project_id: None,
        hold_seconds: 0,
    });
    let children = state.batch(&host.home, &target, "batch", &items).unwrap();
    let first = &children[0];
    let waiting = &children[1];
    assert!(state.tree.admit(first, 0).unwrap());
    state.chat(first).unwrap().queue.release().unwrap();
    state
        .tree
        .startup(first, "missing", "uncertain", "Awaiting a receipt")
        .unwrap();
    state
        .providers
        .insert("codex".into(), setup::Account::default());
    let ready = std::slice::from_ref(waiting);
    assert_eq!(state.tree.next(ready, 1), None);
    let projection = state.chats[&waiting.conversation_id].project(&state);
    assert!(projection.reason.unwrap().contains("active turn slot"));
    host.store.commit(state).unwrap();
    let save = |t: &Target, id: &str, expected, limit| {
        concurrency_request(t, id, SettingsAction::SaveConcurrency { expected, limit })
    };
    assert!(host.handle(&save(first, "wrong", 1, 20)).is_err());
    host.schedule = false;
    assert!(host.handle(&save(&target, "raise", 1, 2)).is_ok());
    assert!(host.schedule);
    let state = host.store.state();
    assert_eq!(state.tree.next(ready, 2), Some(waiting.clone()));
    assert_eq!(
        state.chats[&waiting.conversation_id].queue.items(),
        projection.queue
    );
    assert_eq!(state.tree.active(), 1);
    let Ok(Reply::Settings { value, .. }) = host.handle(&concurrency_request(
        &target,
        "read",
        SettingsAction::Concurrency,
    )) else {
        panic!()
    };
    assert_eq!(value["active"], 1);
    assert!(host.handle(&save(&target, "lower", 2, 1)).is_ok());
    let state = host.store.state();
    assert_eq!(state.tree.next(ready, 3), None);
    assert_eq!(state.tree.active(), 1);
    assert!(state.chats[&first.conversation_id].queue.active().is_some());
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
