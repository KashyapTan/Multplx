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
