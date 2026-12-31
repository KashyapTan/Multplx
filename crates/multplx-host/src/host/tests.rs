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
            chat_reference_ids: vec![],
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
        chat_reference_ids: vec![],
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
    assert_eq!(connect(&mut host).queue[0].routed, Some(true));
    assert!(host.handle(&queued(&target, "User follow-up")).is_ok());
    let items = connect(&mut host).queue;
    assert_eq!(items[1].routed, Some(false));
    let old: QueueItem =
        serde_json::from_str(r#"{"id":"old@1","text":"old","held":false}"#).unwrap();
    assert_eq!(old.routed, None);
    let item_id = items[0].id.clone();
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
fn suggestions_default_on_and_explicit_opt_out_survive_owner_changes() {
    let tmp = TempDir::new().unwrap();
    let home = tmp.path().join("workspace");
    let mut host = Host::open(&home).unwrap();
    let target = connect(&mut host).target;
    assert_eq!(host.snapshot().prompt_suggestions_enabled, Some(true));
    let change = |target: &Target, id: &str, enabled: bool| {
        request(
            id,
            Command::Settings {
                target: target.clone(),
                action: SettingsAction::SetPromptSuggestions {
                    expected: !enabled,
                    enabled,
                },
            },
        )
    };
    let off = change(&target, "disable", false);
    let Ok(saved) = host.handle(&off) else {
        panic!()
    };
    assert!(matches!(&saved, Reply::Receipt {status,..} if status=="saved"));
    assert_eq!(host.snapshot().prompt_suggestions_enabled, Some(false));
    drop(host);

    let mut host = Host::open(&home).unwrap();
    let current = connect(&mut host).target;
    assert_ne!(current.epoch, target.epoch);
    assert_eq!(host.handle(&off).ok(), Some(saved));
    assert_eq!(host.snapshot().prompt_suggestions_enabled, Some(false));
    assert!(matches!(
        host.handle(&change(&current, "stale", false)),
        Err(Fault("conflict", _))
    ));
    assert_eq!(host.snapshot().prompt_suggestions_enabled, Some(false));
    assert!(matches!(
        host.handle(&change(&current, "enable", true)),
        Ok(Reply::Receipt { .. })
    ));
    drop(host);

    let mut host = Host::open(&home).unwrap();
    connect(&mut host);
    assert_eq!(host.snapshot().prompt_suggestions_enabled, Some(true));
    assert!(host.store.state().operations.is_empty());
}

#[test]
fn concurrency_wire_requires_positive_representable_main_settings() {
    let tmp = TempDir::new().unwrap();
    let mut host = Host::open(&tmp.path().join("workspace")).unwrap();
    let mut target = connect(&mut host).target;
    let save = |target: &Target, expected: usize, limit: usize| {
        concurrency_request(
            target,
            "change",
            SettingsAction::SaveConcurrency { expected, limit },
        )
    };
    let req = save(&target, 8, usize::MAX);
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
        serde_json::json!(""),
        serde_json::json!(3.5),
        serde_json::json!("8"),
        serde_json::json!(null),
    ] {
        wire["action"]["limit"] = value;
        assert!(Request::decode(&serde_json::to_vec(&wire).unwrap()).is_err());
    }
    for field in ["expected", "limit"] {
        let mut invalid = serde_json::to_value(&req).unwrap();
        invalid["action"][field] = serde_json::json!("overflow");
        let overflow = invalid
            .to_string()
            .replace("\"overflow\"", &format!("{}0", usize::MAX));
        assert_eq!(
            Request::decode(overflow.as_bytes()).unwrap_err(),
            INVALID_CONCURRENCY
        );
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
    assert_eq!(value, serde_json::json!({"min":1,"limit":8,"active":0}));
    assert_eq!(host.store.cursor(), before);
    let saved = concurrency_request(
        &target,
        "change",
        SettingsAction::SaveConcurrency {
            expected: 8,
            limit: 100_000,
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
                expected: 100_000,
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
    assert_eq!(value["limit"], 100_000);
    assert_eq!(host.store.cursor(), before);
}

#[test]
fn concurrency_default_keeps_chat_available_after_eight_stalled_workers_and_reload() {
    let tmp = TempDir::new().unwrap();
    let home = tmp.path().join("workspace");
    let mut host = Host::open(&home).unwrap();
    let target = connect(&mut host).target;
    let mut state = host.store.state().clone();
    assert_eq!(state.tree.concurrency(), 8);
    state.providers.insert(
        "codex".into(),
        setup::Account {
            identity: "cli:verified".into(),
            cli_profile: Some("profile".into()),
            digest: "fixture".into(),
            ..Default::default()
        },
    );
    let items: Vec<_> = (0..9)
        .map(|i| BatchItem {
            id: format!("worker{i}"),
            name: format!("Worker {i}"),
            role: "researcher".into(),
            text: "Review".into(),
            provider: "codex".into(),
            model: "fixture".into(),
            project_id: None,
            hold_seconds: 0,
        })
        .collect();
    let children = state.batch(&host.home, &target, "batch", &items).unwrap();
    for child in &children[..8] {
        assert!(state.tree.admit(child, 1).unwrap());
        let chat = state.chat(child).unwrap();
        let Some(QueueEffect::Start { turn_id, .. }) = chat.queue.release().unwrap() else {
            panic!()
        };
        chat.queue
            .observe(
                &turn_id,
                TurnEvent::Uncertain {
                    reason: "Session lost".into(),
                },
            )
            .unwrap();
        state
            .tree
            .startup(child, "missing", "uncertain", "Session lost")
            .unwrap();
    }
    let waiting = &children[8];
    let queue = state.chats[&waiting.conversation_id].queue.items();
    assert!(!state.tree.admit(waiting, 1).unwrap());
    assert!(state.tree.next(&children, 1).is_none());
    host.store.commit(state).unwrap();
    drop(host);

    let mut host = Host::open(&home).unwrap();
    let current = connect(&mut host).target;
    assert_ne!(current.owner_id, target.owner_id);
    assert!(host.handle(&queued(&current, "What is blocked?")).is_ok());
    let mut state = host.store.state().clone();
    let queued_worker = state.chats[&waiting.conversation_id].agent.target.clone();
    assert_eq!(state.tree.active(), 8);
    assert!(!state.tree.admit(&queued_worker, 2).unwrap());
    assert_eq!(
        state
            .tree
            .next(&[queued_worker.clone(), current.clone()], 2),
        Some(current.clone())
    );
    assert!(state.tree.admit(&current, 2).unwrap());
    assert!(
        matches!(state.chat(&current).unwrap().queue.release().unwrap(),
        Some(QueueEffect::Start { message, .. }) if message.text == "What is blocked?")
    );
    assert_eq!(state.tree.active(), 9);
    assert_eq!(state.concurrency_settings()["active"], 8);
    assert!(!state.tree.admit(&queued_worker, 3).unwrap());
    assert_eq!(state.chats[&waiting.conversation_id].queue.items(), queue);
    for child in &children[..8] {
        assert_eq!(
            state.chats[&child.conversation_id].queue.state(),
            "uncertain"
        );
    }
}

#[test]
fn concurrency_increase_schedules_queued_worker_without_releasing_uncertainty() {
    let tmp = TempDir::new().unwrap();
    let mut host = Host::open(&tmp.path().join("workspace")).unwrap();
    let target = connect(&mut host).target;
    let mut state = host.store.state().clone();
    state.tree.set_concurrency(1).unwrap();
    state.providers.insert(
        "codex".into(),
        setup::Account {
            identity: "verified".into(),
            digest: "fixture".into(),
            ..Default::default()
        },
    );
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
    let ready = std::slice::from_ref(waiting);
    assert_eq!(state.tree.next(ready, 1), None);
    let queued = &state.chats[&waiting.conversation_id];
    let pending = queued.queue.items();
    let projection = queued.project(&state);
    // The UI adds routing provenance to the stored brief.
    let mut expected = pending.clone();
    assert_eq!(expected.len(), 1);
    expected[0].routed = Some(true);
    assert_eq!(projection.queue, expected);
    assert!(projection.reason.unwrap().contains("background agent slot"));
    host.store.commit(state).unwrap();
    let save = |t: &Target, id: &str, expected, limit| {
        concurrency_request(t, id, SettingsAction::SaveConcurrency { expected, limit })
    };
    assert!(host.handle(&save(first, "wrong", 1, 20)).is_err());
    host.schedule = false;
    assert!(host.handle(&save(&target, "raise", 1, 2)).is_ok());
    assert!(host.schedule);
    let state = host.store.state();
    assert_eq!(
        state.tree.next(&[waiting.clone(), target.clone()], 2),
        Some(target.clone())
    );
    assert_eq!(state.tree.next(ready, 2), Some(waiting.clone()));
    let eligible = &state.chats[&waiting.conversation_id];
    assert_eq!(eligible.queue.items(), pending);
    assert_eq!(eligible.project(state).queue, projection.queue);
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
            identity: "cli:replacement".into(),
            cli_profile: Some("connected".into()),
            digest: "fixture".into(),
            ..Default::default()
        },
    );
    host.store.commit(state).unwrap();
    // Publish the fixture's changed profile before testing command rejection.
    assert!(host.recheck().is_ok());
    let before = host.store.cursor();
    let refresh = request(
        "quota",
        Command::RefreshUsage {
            discovery: false,
            installed_only: false,
            target: target.clone(),
            provider: "codex".into(),
            account: "cli:previous".into(),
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
            account: "cli:previous".into(),
        },
    );
    let value = serde_json::to_value(&reviewed).unwrap();
    assert_eq!(value["op"], "sign_out");
    let decoded = Request::decode(value.to_string().as_bytes()).unwrap();
    assert!(matches!(
        host.handle(&decoded),
        Err(Fault("stale_target", _))
    ));
    let mut current = decoded;
    if let Command::SignOut { account, .. } = &mut current.command {
        *account = "cli:replacement".into();
    }
    assert!(matches!(
        host.handle(&current),
        Err(Fault("unsupported", _))
    ));
    assert_eq!(host.store.cursor(), before);
    assert_eq!(
        host.store.state().providers["codex"].identity,
        "cli:replacement"
    );
    assert!(host.runs.is_empty());
    assert!(host.store.state().operations.is_empty());
}

#[test]
fn inspect_batch_recovers_only_the_exact_lost_receipt_after_restart() {
    let tmp = TempDir::new().unwrap();
    let home = tmp.path().join("workspace");
    let mut host = Host::open(&home).unwrap();
    let original = connect(&mut host).target;
    let items = vec![BatchItem {
        id: "audit".into(),
        name: "Audit".into(),
        role: "researcher".into(),
        text: "Check sources".into(),
        provider: "codex".into(),
        model: "fixture".into(),
        project_id: None,
        hold_seconds: 0,
    }];
    let batch = request(
        "submit",
        Command::Batch {
            target: original.clone(),
            items: items.clone(),
        },
    );
    let before = host.store.cursor();
    // The host commits, but the client never receives its response.
    assert!(host.handle(&batch).is_ok());
    let accepted = host.store.lookup("app:submit", &batch).unwrap().unwrap();
    assert_eq!(accepted.cursor, before + 1);
    assert_eq!(accepted.status, "saved");
    let children = host.store.state().tree.children(&original).unwrap();
    assert_eq!(children.len(), 1);
    let child = &children[0];
    let brief = host.store.state().chats[&child.conversation_id]
        .queue
        .items();
    assert_eq!(brief.len(), 1);
    drop(host);

    let mut host = Host::open(&home).unwrap();
    let current = connect(&mut host).target;
    assert_ne!(current.owner_id, original.owner_id);
    let cursor = host.store.cursor();
    let inspect = |caller: &Target, prior: &Target, id: &str, items: &[BatchItem]| {
        let lookup = request(
            "inspect",
            Command::InspectBatch {
                target: caller.clone(),
                original_target: prior.clone(),
                request_id: id.into(),
                items: items.to_vec(),
            },
        );
        lookup.validate().unwrap();
        lookup
    };
    let lookup = inspect(&current, &original, "submit", &items);
    for _ in 0..2 {
        assert_eq!(
            host.handle(&lookup).ok(),
            Some(receipt(lookup.id.clone(), accepted.clone()))
        );
    }
    let mut changed = items.clone();
    changed[0].text = "Different request".into();
    for (request, code) in [
        (
            inspect(&original, &original, "submit", &items),
            "stale_target",
        ),
        (inspect(&current, &current, "submit", &items), "conflict"),
        (inspect(&current, &original, "submit", &changed), "conflict"),
        (
            inspect(&current, &original, "unknown", &items),
            "unconfirmed",
        ),
    ] {
        assert!(matches!(host.handle(&request), Err(Fault(actual, _)) if actual == code));
    }
    assert_eq!(host.store.cursor(), cursor);
    assert_eq!(
        host.store.lookup("app:submit", &batch).unwrap(),
        Some(accepted)
    );
    assert!(host.store.lookup("app:inspect", &lookup).unwrap().is_none());
    let state = host.store.state();
    let restored = state.tree.children(&current).unwrap();
    assert_eq!(restored.len(), 1);
    assert_eq!(restored[0].attempt_id, child.attempt_id);
    assert_eq!(restored[0].home_id, child.home_id);
    assert_eq!(state.chats[&child.conversation_id].queue.items(), brief);
    assert!(host.runs.is_empty());
}

#[test]
fn project_admission_preserves_slots_and_never_reuses_a_previous_batch_check() {
    use std::{fs, os::unix::fs::symlink, process::Command as Process};
    let temp = TempDir::new().unwrap();
    let git = crate::projects::git_directory().unwrap().join("git");
    let run = |repo: &Path, args: &[&str]| {
        let out = Process::new(&git)
            .env_clear()
            .env("GIT_CONFIG_GLOBAL", "/dev/null")
            .env("GIT_CONFIG_NOSYSTEM", "1")
            .arg("-C")
            .arg(repo)
            .args(args)
            .output()
            .unwrap();
        assert!(
            out.status.success(),
            "{:?}",
            String::from_utf8_lossy(&out.stderr)
        );
        String::from_utf8(out.stdout).unwrap().trim().to_owned()
    };
    let mut host = Host::open(&temp.path().join("workspace")).unwrap();
    let parent = connect(&mut host).target;
    let mut state = host.store.state().clone();
    let mut create = |name: &str| {
        let path = temp.path().join(name);
        fs::create_dir(&path).unwrap();
        run(&path, &["init", "-b", "main"]);
        run(&path, &["config", "user.name", "Fixture"]);
        run(&path, &["config", "user.email", "fixture@example.invalid"]);
        run(&path, &["commit", "--allow-empty", "-m", name]);
        let id = state.projects.add(&host.home, &path).unwrap().id;
        (path, id)
    };
    let (first, one) = create("first");
    let (last, two) = create("last");
    let alias = temp.path().join("alias");
    symlink(&first, &alias).unwrap();
    let via_alias = state.projects.add(&host.home, &alias).unwrap().id;
    assert_eq!(one, via_alias);
    let before = host.store.commit(state).unwrap();
    let item = |name: &str, project_id: Option<String>| BatchItem {
        id: name.into(),
        name: name.into(),
        text: format!("Check {name}"),
        project_id,
        role: "researcher".into(),
        provider: "codex".into(),
        model: "test".into(),
        hold_seconds: 0,
    };
    let items = vec![
        item("zulu", Some(one.clone())),
        item("free", None),
        item("alpha", Some(via_alias)),
        item("middle", Some(two)),
    ];
    let batch = request(
        "many",
        Command::Batch {
            target: parent.clone(),
            items: items.clone(),
        },
    );

    // Invalid later source must reject even the valid earlier slots.
    run(&last, &["config", "filter.untrusted.clean", "unused"]);
    assert!(matches!(
        host.handle(&batch),
        Err(Fault("invalid_state", _))
    ));
    assert_eq!(host.store.cursor(), before);
    assert!(host.store.lookup("app:many", &batch).unwrap().is_none());
    assert_eq!(host.store.state().chats.len(), 1);
    run(&last, &["config", "--unset", "filter.untrusted.clean"]);
    run(&first, &["commit", "--allow-empty", "-m", "latest"]);
    let head = run(&first, &["rev-parse", "HEAD"]);
    let saved = host.handle(&batch).unwrap_or_else(|e| panic!("{}", e.1));
    assert_eq!(host.store.cursor(), before + 1);
    let mut accepted = host.store.state().clone();
    let slots = accepted
        .tree
        .batch(&parent, "app:many", &items, now())
        .unwrap();
    let bindings = serde_json::to_value(&accepted.projects).unwrap();
    let mut requests = std::collections::BTreeSet::new();
    for (target, item) in slots.iter().zip(&items) {
        assert_eq!(target.task_id, item.id);
        let chat = &accepted.chats[&target.conversation_id];
        assert_eq!(chat.agent.project_id, item.project_id);
        assert_eq!(chat.queue.items()[0].text, item.text);
        let reservation = &bindings["assignments"][&target.conversation_id]["reservation"];
        if let Some(id) = &item.project_id {
            assert_eq!(reservation["source"]["checkout_id"], *id);
            assert!(requests.insert(reservation["request"].as_str().unwrap()));
            assert!(reservation["allocation"].is_null());
            if id == &one {
                assert_eq!(reservation["source"]["starting_revision"], head);
            }
        } else {
            assert!(reservation.is_null());
        }
    }
    assert_eq!(requests.len(), 3);

    // Old receipts remain idempotent, but an unrelated batch must revalidate.
    run(&first, &["config", "filter.new.clean", "unused"]);
    assert_eq!(host.handle(&batch).ok(), Some(saved));
    let another = request(
        "fresh",
        Command::Batch {
            target: parent,
            items: vec![item("new", Some(one))],
        },
    );
    assert!(matches!(
        host.handle(&another),
        Err(Fault("invalid_state", _))
    ));
    assert_eq!(host.store.cursor(), before + 1);
}

#[test]
fn project_admission_rejects_an_oversized_projection_before_publication() {
    let tmp = TempDir::new().unwrap();
    let mut host = Host::open(&tmp.path().join("workspace")).unwrap();
    let target = connect(&mut host).target;
    let before = host.store.cursor();
    let items = (0..12)
        .map(|n| BatchItem {
            id: format!("task-{n}"),
            name: "Test".into(),
            role: "researcher".into(),
            text: "a".repeat(60_000),
            project_id: None,
            provider: "codex".into(),
            model: "test".into(),
            hold_seconds: 0,
        })
        .collect();
    let batch = request("many", Command::Batch { target, items });
    assert!(Request::decode(&serde_json::to_vec(&batch).unwrap()).is_ok());
    assert!(
        matches!(host.handle(&batch),Err(Fault("invalid_state",message)) if message.contains("Pending conversations"))
    );
    assert!(host.store.lookup("app:many", &batch).unwrap().is_none());
    assert_eq!(host.store.cursor(), before);
    assert_eq!(host.store.state().chats.len(), 1);
}

#[test]
fn read_performance_is_owner_bound_and_stateless() {
    let tmp = TempDir::new().unwrap();
    let mut host = Host::open(&tmp.path().join("workspace")).unwrap();
    let target = connect(&mut host).target;
    let cursor = host.store.cursor();
    let mut req = request(
        "sample",
        Command::ReadPerformance {
            target: target.clone(),
        },
    );
    let mut json = serde_json::to_value(&req).unwrap();
    assert_eq!(json["op"], "read_performance");
    json["pid"] = 1.into();
    assert!(Request::decode(&serde_json::to_vec(&json).unwrap()).is_err());
    let result = host.handle(&req);
    #[cfg(target_os = "macos")]
    {
        let Ok(Reply::Performance {
            owner_id,
            observed_at_ms,
            monotonic_ns,
            cpu_ns,
            footprint_bytes,
            ..
        }) = result
        else {
            panic!("expected a local runtime sample");
        };
        assert_eq!(owner_id, target.owner_id);
        assert!(observed_at_ms > 0 && monotonic_ns > 0 && cpu_ns > 0 && footprint_bytes > 0);
    }
    #[cfg(not(target_os = "macos"))]
    assert!(matches!(result, Err(Fault("metrics_unavailable", _))));
    req.command = Command::ReadPerformance {
        target: Target {
            owner_id: "expired".into(),
            ..target
        },
    };
    assert!(matches!(host.handle(&req), Err(Fault("stale_target", _))));
    assert_eq!(host.store.cursor(), cursor);
}

#[test]
fn library_settings_review_reopen_revoke_and_remove() {
    use serde_json::json;
    let dir = TempDir::new().unwrap();
    let home = dir.path().join("workspace");
    let mut host = Host::open(&home).unwrap();
    let target = connect(&mut host).target;
    crate::store::private_directory(&host.home.join("artifacts")).unwrap();
    let skill = host.home.join("artifacts/test-user/.agents/skills/brief");
    std::fs::create_dir_all(&skill).unwrap();
    std::fs::write(
        skill.join("SKILL.md"),
        "---\nname: brief\ndescription: Concise\n---\nWrite briefly.",
    )
    .unwrap();
    let read = |host: &Host, action| {
        inspection::Settings::capture(host)
            .execute(&action, "read")
            .unwrap()["items"][0]
            .clone()
    };
    let row = read(&host, SettingsAction::LibraryScan { project_id: None });
    let save = |target: &Target, id: &str, row: &serde_json::Value, enabled: bool| {
        let req = concurrency_request(
            target,
            id,
            serde_json::from_value(json!({
                "kind":"library_apply","choices":[{"id":row["id"],"revision":row["revision"],
                "enabled":enabled,"providers":["codex"],"roles":["orchestrator"]}]
            }))
            .unwrap(),
        );
        Request::decode(&serde_json::to_vec(&req).unwrap()).unwrap()
    };
    let req = save(&target, "approve", &row, true);
    let mut forged = serde_json::to_value(&req).unwrap();
    forged["action"]["choices"][0]["roles"] = json!(["invalid"]);
    assert!(Request::decode(&serde_json::to_vec(&forged).unwrap()).is_err());
    let receipt = host
        .handle(&req)
        .unwrap_or_else(|fault| panic!("{}", fault.1));
    assert!(matches!(&receipt,Reply::Receipt{status,..} if status=="saved"));
    drop(host);
    let mut host = Host::open(&home).unwrap();
    let target = connect(&mut host).target;
    let list = |host: &Host| read(host, SettingsAction::LibraryList { project_id: None });
    let saved = list(&host);
    assert_eq!(saved["enabled"], true);
    std::fs::remove_dir_all(&skill).unwrap();
    assert_eq!(host.handle(&req).ok(), Some(receipt.clone()));
    assert_eq!(list(&host)["changed"], true);
    assert!(host.handle(&save(&target, "revoke", &saved, false)).is_ok());
    drop(host);
    let mut host = Host::open(&home).unwrap();
    let target = connect(&mut host).target;
    let disabled = list(&host);
    assert_eq!(disabled["saved_enabled"], false);
    assert!(disabled["blocked"].is_string());
    let remove = concurrency_request(
        &target,
        "remove",
        SettingsAction::LibraryRemove {
            id: disabled["id"].as_str().unwrap().into(),
            revision: disabled["revision"].as_str().unwrap().into(),
            project_id: None,
        },
    );
    assert!(host.handle(&remove).is_ok());
    assert_eq!(host.handle(&req).ok(), Some(receipt));
    assert!(list(&host).is_null());
}

#[test]
fn approved_effect_and_receipt_share_the_confirmation_across_restart() {
    let temp = TempDir::new().unwrap();
    let home = temp.path().join("workspace");
    let mut host = Host::open(&home).unwrap();
    let target = connect(&mut host).target;
    let cursor = host.store.cursor();
    let proposal = |allow| {
        concurrency_request(
            &target,
            "respond",
            SettingsAction::Application {
                request: Box::new(crate::application::Request::Decide {
                    id: "proposal".into(),
                    allow,
                }),
            },
        )
    };
    let original = proposal(true);
    let mut approved = host.store.state().application.clone();
    approved.revision += 1;
    let effect = |id: &str| {
        concurrency_request(
            &target,
            id,
            SettingsAction::SaveConcurrency {
                expected: 8,
                limit: 4,
            },
        )
    };
    let change = effect("respond");
    for (inner, outer) in [
        (&change, proposal(false)),
        (&effect("wrong"), original.clone()),
        (&original, original.clone()),
    ] {
        assert!(matches!(
            host.handle_approved(inner, &outer, Some(approved.clone())),
            Err(Fault("invalid_request", _))
        ));
    }
    assert!(matches!(
        host.handle_approved(&change, &original, Some(Default::default())),
        Err(Fault("conflict", _))
    ));
    assert_eq!(host.store.cursor(), cursor);
    let Ok(receipt) = host.handle_approved(&change, &original, Some(approved)) else {
        panic!("valid confirmation rejected")
    };
    drop(host);
    let mut host = Host::open(&home).unwrap();
    let current = connect(&mut host).target;
    assert_eq!(host.snapshot().application_revision, Some(1));
    let cursor = host.store.cursor();
    assert_eq!(host.handle(&original).ok(), Some(receipt));
    assert!(matches!(host.handle(&change), Err(Fault("conflict", _))));
    let Ok(Reply::Settings { value, .. }) = host.handle(&concurrency_request(
        &current,
        "read",
        SettingsAction::Concurrency,
    )) else {
        panic!()
    };
    assert_eq!(value["limit"], 4);
    assert_eq!(host.store.cursor(), cursor);
}
