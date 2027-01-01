use super::*;
use crate::store::private_directory;
use std::{fs, os::unix::fs::PermissionsExt};
use tempfile::TempDir;

fn open(temp: &TempDir) -> (Host, Target) {
    let mut host = Host::open(&temp.path().join("Workspace")).unwrap();
    let Reply::Snapshot { snapshot, .. } = handle(&mut host, "hello", Command::Hello) else {
        panic!("missing snapshot")
    };
    let target = snapshot.agents[0].target.clone();
    (host, target)
}

fn request(id: &str, command: Command) -> Request {
    Request {
        v: VERSION,
        id: id.into(),
        command,
    }
}

fn handle(host: &mut Host, id: &str, command: Command) -> Reply {
    let wire = serde_json::to_vec(&request(id, command)).unwrap();
    let req = Request::decode(&wire).unwrap();
    host.handle(&req)
        .unwrap_or_else(|Fault(code, reason)| panic!("{code}: {reason}"))
}

fn send(target: &Target, attachments: Vec<String>) -> Command {
    Command::Send {
        chat_reference_ids: vec![],
        target: target.clone(),
        mode: BusyMode::Queue,
        text: "Same input".into(),
        attachments,
    }
}

fn inspect(target: &Target, id: &str) -> Command {
    Command::InspectSend {
        target: target.clone(),
        request_id: id.into(),
    }
}

fn check(host: &mut Host, target: &Target, id: &str, expected: &str) {
    let Reply::Receipt { status, cursor, .. } = handle(host, "lookup", inspect(target, id)) else {
        panic!("missing disposition")
    };
    assert_eq!(status, expected);
    assert!(cursor <= host.store.cursor());
}

#[test]
fn missing_receipt_fences_delayed_send_across_owner_change() {
    let temp = TempDir::new().unwrap();
    let (mut host, target) = open(&temp);
    let original = request("late", send(&target, vec![]));
    let start = host.store.cursor();
    let stale = Target {
        epoch: target.epoch + 1,
        ..target.clone()
    };
    assert!(matches!(
        host.handle(&request("stale", inspect(&stale, "late"))),
        Err(Fault("stale_target", _))
    ));
    assert!(
        request("late", inspect(&target, "late"))
            .validate()
            .is_err()
    );
    assert!(request("check", inspect(&target, "")).validate().is_err());
    assert_eq!(host.store.cursor(), start);

    check(&mut host, &target, "late", "not_saved");
    assert_eq!(host.store.cursor(), start + 1);
    assert!(matches!(host.handle(&original), Err(Fault("conflict", _))));
    drop(host);

    let (mut host, current) = open(&temp);
    assert_ne!(current.owner_id, target.owner_id);
    let before = host.store.cursor();
    check(&mut host, &current, "late", "not_saved");
    assert!(matches!(host.handle(&original), Err(Fault("conflict", _))));
    assert!(matches!(
        host.handle(&request("late", send(&current, vec![]))),
        Err(Fault("conflict", _))
    ));
    assert_eq!(host.store.cursor(), before);
    assert!(host.snapshot().agents[0].queue.is_empty());
    handle(&mut host, "fresh", send(&current, vec![]));
    assert_eq!(host.snapshot().agents[0].queue.len(), 1);
}

#[test]
fn identical_sends_keep_separate_identity_after_edit_deletion_and_restart() {
    let temp = TempDir::new().unwrap();
    let (mut host, target) = open(&temp);
    let first = handle(&mut host, "one@a", send(&target, vec![]));
    handle(&mut host, "two", send(&target, vec![]));
    let snapshot = host.snapshot();
    let rows = &snapshot.agents[0].queue;
    assert_eq!(rows.len(), 2);
    assert_eq!(rows[0].client_message_id.as_deref(), Some("one@a"));
    assert_eq!(rows[1].client_message_id.as_deref(), Some("two"));
    assert_eq!(rows[0].text, rows[1].text);
    handle(
        &mut host,
        "hold",
        Command::Hold {
            target: target.clone(),
            item_id: rows[0].id.clone(),
        },
    );
    let held = host.snapshot().agents[0].queue[0].clone();
    assert_ne!(held.id, rows[0].id);
    assert_eq!(held.client_message_id, rows[0].client_message_id);
    handle(
        &mut host,
        "edit",
        Command::Edit {
            chat_reference_ids: vec![],
            target: target.clone(),
            item_id: held.id,
            text: "Edited".into(),
            attachments: vec![],
        },
    );
    handle(
        &mut host,
        "remove",
        Command::Delete {
            target: target.clone(),
            item_id: rows[1].id.clone(),
        },
    );
    drop(host);

    let (mut host, current) = open(&temp);
    let cursor = host.store.cursor();
    check(&mut host, &current, "one@a", "saved");
    check(&mut host, &current, "two", "removed");
    assert!(matches!(
        host.handle(&request("inspect", inspect(&current, "edit"))),
        Err(Fault("conflict", _))
    ));
    assert_eq!(handle(&mut host, "one@a", send(&target, vec![])), first);
    handle(&mut host, "two", send(&target, vec![]));
    assert_eq!(host.store.cursor(), cursor);
    let current = host.snapshot();
    let rows = &current.agents[0].queue;
    assert_eq!(rows.len(), 1);
    assert_eq!(rows[0].client_message_id.as_deref(), Some("one@a"));
    assert_eq!(rows[0].text, "Edited");
}

#[test]
fn reservation_and_non_submission_preserve_identity_and_pinned_attachment() {
    let temp = TempDir::new().unwrap();
    let (mut host, target) = open(&temp);
    let path = stage(&host);
    let Reply::Receipt {
        attachment_id: Some(file),
        ..
    } = handle(
        &mut host,
        "add",
        Command::AddAttachment {
            target: target.clone(),
            path: path.to_str().unwrap().into(),
        },
    )
    else {
        panic!("missing file receipt")
    };
    let files = vec![file.clone()];
    let saved = handle(&mut host, "outgoing", send(&target, files.clone()));
    fs::remove_file(&path).unwrap();
    let mut state = host.store.state().clone();
    let chat = state.chat(&target).unwrap();
    let Some(QueueEffect::Start { turn_id, message }) = chat.queue.release().unwrap() else {
        panic!()
    };
    host.store.commit(state).unwrap();
    let snapshot = host.snapshot();
    let agent = &snapshot.agents[0];
    assert!(agent.queue.is_empty());
    assert_eq!(agent.messages.len(), 1);
    assert_eq!(agent.messages[0].id, "outgoing");
    assert_eq!(agent.messages[0].status, "starting");
    assert_eq!(agent.messages[0].attachments, files);
    assert!(host.store.state().chats[MAIN].agent.messages.is_empty());
    check(&mut host, &target, "outgoing", "saved");
    assert_eq!(
        handle(&mut host, "outgoing", send(&target, files.clone())),
        saved
    );

    let mut state = host.store.state().clone();
    let chat = state.chat(&target).unwrap();
    chat.queue
        .observe(
            &turn_id,
            TurnEvent::NotSubmitted {
                reason: "Blocked".into(),
            },
        )
        .unwrap();
    host.store.commit(state).unwrap();
    let snapshot = host.snapshot();
    let agent = &snapshot.agents[0];
    assert!(agent.messages.is_empty());
    assert_eq!(
        agent.queue[0].client_message_id.as_deref(),
        Some("outgoing")
    );
    assert_eq!(agent.queue[0].attachments, files);
    let mut state = host.store.state().clone();
    assert!(state.attachments.remove(&target, &file).is_err());
    assert_eq!(
        state
            .attachments
            .resolve(&host.home, &target, &files)
            .unwrap()[0]
            .bytes,
        b"attached"
    );
    let chat = state.chat(&target).unwrap();
    chat.queue.apply("resume", QueueCommand::Resume).unwrap();
    assert!(matches!(
        chat.queue.release().unwrap(),
        Some(QueueEffect::Start { .. })
    ));
    let row = chat.submission_row(&message, "sent", Some(now()));
    chat.agent.messages.push(row.clone());
    host.store.commit(state).unwrap();
    assert_eq!(host.snapshot().agents[0].messages, [row]);
    drop(host);
    let (mut host, current) = open(&temp);
    check(&mut host, &current, "outgoing", "saved");
    let agent = &host.snapshot().agents[0];
    assert_eq!(agent.messages.len(), 1);
    assert!(agent.queue.is_empty());
    assert_eq!(agent.state, "uncertain");
}

fn assert_disposition(host: &mut Host, target: &Target, id: &str, expected: &str) {
    let before = host.store.cursor();
    let reply = handle(host, "inspect", inspect(target, id));
    let wire = Frame::new(reply).encode().unwrap();
    let value: serde_json::Value = serde_json::from_slice(&wire).unwrap();
    assert_eq!(value["type"], "receipt");
    assert_eq!(value["status"], "saved");
    assert_eq!(value["submission_state"], expected);
    assert_eq!(value["cursor"], before);
    assert_eq!(host.store.cursor(), before);
}

#[test]
fn inspect_uses_full_user_history_even_when_an_answer_clips_the_snapshot() {
    let temp = TempDir::new().unwrap();
    let (mut host, target) = open(&temp);
    let saved = handle(&mut host, "prior", send(&target, vec![]));
    let wire = Frame::new(saved.clone()).encode().unwrap();
    let value: serde_json::Value = serde_json::from_slice(&wire).unwrap();
    assert!(value.get("submission_state").is_none());
    assert_eq!(serde_json::from_slice::<Frame>(&wire).unwrap().body, saved);
    handle(&mut host, "next", send(&target, vec![]));
    handle(&mut host, "waiting", send(&target, vec![]));
    assert_disposition(&mut host, &target, "prior", "queued");
    let mut state = host.store.state().clone();
    let chat = state.chat(&target).unwrap();
    let Some(QueueEffect::Start { turn_id, message }) = chat.queue.release().unwrap() else {
        panic!()
    };
    let prior = chat.submission_row(&message, "completed", Some(now()));
    chat.agent.messages.push(prior);
    chat.agent.messages.push(Message {
        id: "reply".into(),
        role: "assistant".into(),
        text: "a".repeat(MAX_FRAME_BYTES),
        timestamp_ms: None,
        images: vec![],
        actual_model: None,
        status: "completed".into(),
        attachments: vec![],
    });
    chat.queue
        .observe(
            &turn_id,
            TurnEvent::Verified {
                provider_turn_id: "turn".into(),
                outcome: Outcome::Completed,
            },
        )
        .unwrap();
    assert!(chat.queue.release().unwrap().is_some());
    host.store.commit(state).unwrap();
    let agent = &host.snapshot().agents[0];
    assert!(agent.history_truncated);
    assert_eq!(agent.messages.len(), 1);
    assert_eq!(agent.messages[0].id, "next");
    assert_disposition(&mut host, &target, "prior", "settled");
    assert_disposition(&mut host, &target, "next", "active");
    assert_disposition(&mut host, &target, "waiting", "queued");
    assert_eq!(handle(&mut host, "prior", send(&target, vec![])), saved);

    drop(host);
    let (mut host, current) = open(&temp);
    let agent = &host.snapshot().agents[0];
    assert_eq!(agent.messages[0].status, "uncertain");
    assert_disposition(&mut host, &current, "prior", "settled");
    assert_disposition(&mut host, &current, "next", "uncertain");
    assert_disposition(&mut host, &current, "waiting", "queued");
}

#[test]
fn settlement_requires_a_terminal_user_row_without_a_reservation() {
    let temp = TempDir::new().unwrap();
    let (mut host, target) = open(&temp);
    handle(&mut host, "input", send(&target, vec![]));
    let mut state = host.store.state().clone();
    let chat = state.chat(&target).unwrap();
    let Some(QueueEffect::Start { turn_id, message }) = chat.queue.release().unwrap() else {
        panic!()
    };
    let mut row = chat.submission_row(&message, "completed", Some(now()));
    chat.agent.messages.push(row.clone());
    assert_eq!(
        chat.submission_state("input"),
        Some(SubmissionState::Active)
    );
    chat.queue
        .observe(
            &turn_id,
            TurnEvent::Verified {
                provider_turn_id: "turn".into(),
                outcome: Outcome::Completed,
            },
        )
        .unwrap();
    for status in ["completed", "interrupted", "failed"] {
        chat.agent.messages[0].status = status.into();
        assert_eq!(
            chat.submission_state("input"),
            Some(SubmissionState::Settled)
        );
    }
    for status in ["uncertain", "sent", "starting", "unknown"] {
        chat.agent.messages[0].status = status.into();
        assert_eq!(
            chat.submission_state("input"),
            Some(SubmissionState::Uncertain)
        );
    }
    row.role = "assistant".into();
    chat.agent.messages.push(row);
    assert_eq!(
        chat.submission_state("input"),
        Some(SubmissionState::Uncertain)
    );
}

#[test]
fn lifecycle_preview_and_removal_agree_without_mistaking_user_input_for_routes() {
    let temp = TempDir::new().unwrap();
    let (mut host, target) = open(&temp);
    let mut state = host.store.state().clone();
    state
        .route(
            &target,
            queue::Message {
                id: "internal".into(),
                text: "Same input".into(),
                attachments: vec![],
            },
        )
        .unwrap();
    let chat = state.chat(&target).unwrap();
    assert!(chat.queue.only_unsent_routes(&chat.routed));
    host.store.commit(state).unwrap();
    assert!(matches!(
        host.handle(&request("lookup", inspect(&target, "internal"))),
        Err(Fault("unconfirmed", _))
    ));
    handle(&mut host, "direct", send(&target, vec![]));
    let rows = &host.snapshot().agents[0].queue;
    assert!(rows[0].client_message_id.is_none());
    assert_eq!(rows[1].client_message_id.as_deref(), Some("direct"));
    let mut state = host.store.state().clone();
    let chat = state.chat(&target).unwrap();
    assert_eq!(chat.queue.pending_count(), 2);
    assert!(!chat.queue.only_unsent_routes(&chat.routed));
    let removed = chat.queue.take_unsent_routes(&chat.routed);
    assert_eq!(removed.len(), 1);
    assert_eq!(removed[0].id, "internal");
    assert_eq!(chat.queue.pending_count(), 1);
    assert!(chat.queue.outstanding("direct"));
}

fn stage(host: &Host) -> std::path::PathBuf {
    let folder = host
        .home
        .parent()
        .unwrap()
        .join("Attachments/00000000-0000-4000-8000-000000000001");
    private_directory(&folder).unwrap();
    let path = folder.join("example.txt");
    fs::write(&path, "attached").unwrap();
    fs::set_permissions(&path, fs::Permissions::from_mode(0o600)).unwrap();
    path
}

const FIRST: &str = "00000000-0000-4000-8000-000000000011";
const RETRY: &str = "00000000-0000-4000-8000-000000000012";

fn add(target: &Target, path: &Path) -> Command {
    Command::AddAttachment {
        target: target.clone(),
        path: path.to_str().unwrap().into(),
    }
}

fn register(host: &mut Host, target: &Target, path: &Path, id: &str) -> String {
    let Reply::Receipt {
        attachment_id: Some(handle),
        ..
    } = handle(host, id, add(target, path))
    else {
        panic!()
    };
    handle
}

#[test]
fn lost_add_and_remove_acknowledgements_release_only_this_attempt() {
    let temp = TempDir::new().unwrap();
    let (mut host, target) = open(&temp);
    let path = stage(&host);
    let token = format!("chat-add-{FIRST}-0");
    let lost = register(&mut host, &target, &path, &token);
    assert_eq!(lost, register(&mut host, &target, &path, &token));
    let unrelated = register(&mut host, &target, &path, "legacy-add");
    assert!(host.store.state().attachments.has_drafts(&target).unwrap());

    let mut state = host.store.state().clone();
    let next = Target {
        execution_id: "new-execution".into(),
        ..target.clone()
    };
    state.chat(&target).unwrap().agent.target = next.clone();
    state.tree.update_target(&next).unwrap();
    host.store.commit(state).unwrap();
    let remove = Command::RemoveAttachment {
        target: target.clone(),
        attachment_id: lost.clone(),
    };
    assert!(matches!(
        host.handle(&request("stale-remove", remove)),
        Err(Fault("stale_target", _))
    ));
    drop(host);

    let (mut host, current) = open(&temp);
    check(&mut host, &current, FIRST, "not_saved");
    let blob = host.home.join("artifacts/attachments");
    assert!(!blob.join(&lost).exists());
    assert!(blob.join(&unrelated).exists());
    assert!(host.store.state().attachments.has_drafts(&current).unwrap());
    let late = request(&format!("chat-add-{FIRST}-1"), add(&current, &path));
    assert!(matches!(host.handle(&late), Err(Fault("conflict", _))));
    let remove = Command::RemoveAttachment {
        target: current.clone(),
        attachment_id: unrelated,
    };
    let ack = handle(&mut host, "remove", remove.clone());
    assert_eq!(handle(&mut host, "remove", remove), ack);
    assert!(!host.store.state().attachments.has_drafts(&current).unwrap());
    assert!(path.exists());

    let file = register(&mut host, &current, &path, &format!("chat-add-{RETRY}-0"));
    let unused = register(&mut host, &current, &path, &format!("chat-add-{RETRY}-7"));
    handle(&mut host, RETRY, send(&current, vec![file.clone()]));
    check(&mut host, &current, RETRY, "saved");
    assert!(!host.store.state().attachments.has_drafts(&current).unwrap());
    assert!(blob.join(file).exists());
    assert!(!blob.join(unused).exists());
    let late = request(&format!("chat-add-{RETRY}-3"), add(&current, &path));
    assert!(matches!(host.handle(&late), Err(Fault("conflict", _))));
}

#[test]
fn edit_inspection_distinguishes_a_lost_upload_from_an_applied_edit() {
    let temp = TempDir::new().unwrap();
    let (mut host, target) = open(&temp);
    let path = stage(&host);
    handle(&mut host, "original", send(&target, vec![]));
    handle(
        &mut host,
        "hold",
        Command::Hold {
            target: target.clone(),
            item_id: "original@1".into(),
        },
    );
    let edit = |file| Command::Edit {
        chat_reference_ids: vec![],
        target: target.clone(),
        item_id: "original@2".into(),
        text: "Edited".into(),
        attachments: vec![file],
    };
    let inspect = |target: &Target, id: &str| Command::InspectEdit {
        target: target.clone(),
        request_id: id.into(),
    };
    let lost = register(&mut host, &target, &path, &format!("chat-edit-{FIRST}-0"));
    assert!(
        matches!(handle(&mut host, "check", inspect(&target,FIRST)), Reply::Receipt {status,..} if status == "not_saved")
    );
    assert!(!host.store.state().attachments.has_drafts(&target).unwrap());
    assert!(matches!(
        host.handle(&request(FIRST, edit(lost))),
        Err(Fault("conflict", _))
    ));
    let applied = register(&mut host, &target, &path, &format!("chat-edit-{RETRY}-0"));
    handle(&mut host, RETRY, edit(applied.clone()));
    drop(host);

    let (mut host, current) = open(&temp);
    assert!(
        matches!(handle(&mut host, "check", inspect(&current,RETRY)), Reply::Receipt {status,..} if status == "saved")
    );
    let item = &host.snapshot().agents[0].queue[0];
    assert_eq!(item.attachments, [applied]);
    assert_eq!(item.client_message_id.as_deref(), Some("original"));
    assert!(!item.held);
    assert!(!host.store.state().attachments.has_drafts(&current).unwrap());
}

#[test]
fn only_the_current_user_follow_up_revision_projects_its_exact_send_id() {
    let temp = TempDir::new().unwrap();
    let (mut host, main) = open(&temp);
    let mut state = host.store.state().clone();
    let item = BatchItem {
        id: "child".into(),
        name: "Child".into(),
        role: "researcher".into(),
        text: "Review".into(),
        provider: "codex".into(),
        model: "fixture".into(),
        project_id: None,
        hold_seconds: 0,
    };
    let child = state
        .batch(&host.home, &main, "batch", &[item])
        .unwrap()
        .remove(0);
    let chat = state.chat(&child).unwrap();
    let Some(QueueEffect::Start { turn_id, .. }) = chat.queue.release().unwrap() else {
        panic!()
    };
    chat.queue
        .observe(
            &turn_id,
            TurnEvent::Verified {
                provider_turn_id: "settled".into(),
                outcome: Outcome::Completed,
            },
        )
        .unwrap();
    state
        .tree
        .record(
            &child,
            Evidence {
                id: "proof".into(),
                summary: "Completed report".into(),
                path: None,
                verified: true,
                target: Some(child.clone()),
            },
        )
        .unwrap();
    state
        .tree
        .report(&child, "complete", "done", "Results", Some("proof"))
        .unwrap();
    host.store.commit(state).unwrap();
    let path = stage(&host);
    let file = register(&mut host, &child, &path, &format!("chat-add-{FIRST}-0"));
    assert!(
        host.handle(&request("wrong-chat", inspect(&main, FIRST)))
            .is_err()
    );
    assert!(host.store.state().attachments.has_drafts(&child).unwrap());
    let ack = handle(&mut host, FIRST, send(&child, vec![file.clone()]));
    let agent = &host.snapshot().agents[1];
    assert_eq!(agent.follow_up_message_id.as_deref(), Some(FIRST));
    assert_eq!(agent.target.revision, child.revision + 1);
    assert!(
        !host
            .store
            .state()
            .attachments
            .has_drafts(&agent.target)
            .unwrap()
    );
    drop(host);

    let (mut host, main) = open(&temp);
    assert_eq!(handle(&mut host, FIRST, send(&child, vec![file])), ack);
    let agent = &host.snapshot().agents[1];
    assert_eq!(agent.follow_up_message_id.as_deref(), Some(FIRST));
    let mut state = host.store.state().clone();
    let next = state
        .tree
        .revise(&main, &agent.target, "revise", "Different request")
        .unwrap();
    state.chat(&agent.target).unwrap().agent.target = next;
    assert!(
        state.chats[&child.conversation_id]
            .project(&state)
            .follow_up_message_id
            .is_none()
    );
}

#[test]
fn recovered_attempt_can_settle_its_migrated_registration() {
    let temp = TempDir::new().unwrap();
    let (mut host, target) = open(&temp);
    let path = stage(&host);
    register(&mut host, &target, &path, &format!("chat-add-{FIRST}-0"));
    let mut state = host.store.state().clone();
    assert!(state.tree.admit(&target, now()).unwrap());
    let recovered = state.tree.recover_orphan(&target, true).unwrap();
    assert_ne!(target.attempt_id, recovered.attempt_id);
    state
        .attachments
        .recover_pending(&target, &recovered, &[])
        .unwrap();
    state.chat(&target).unwrap().agent.target = recovered.clone();
    assert!(state.attachments.has_drafts(&recovered).unwrap());
    host.store.commit(state).unwrap();
    assert!(matches!(
        host.handle(&request("stale", inspect(&target, FIRST))),
        Err(Fault("stale_target", _))
    ));
    check(&mut host, &recovered, FIRST, "not_saved");
    assert!(
        !host
            .store
            .state()
            .attachments
            .has_drafts(&recovered)
            .unwrap()
    );
}

fn live_stop_fixture(temp: &TempDir) -> (Host, Target, String) {
    let (mut host, mut target) = open(temp);
    handle(&mut host, "first", send(&target, vec![]));
    let mut state = host.store.state().clone();
    let chat = state.chat(&target).unwrap();
    let Some(QueueEffect::Start { turn_id, .. }) = chat.queue.release().unwrap() else {
        panic!()
    };
    chat.queue
        .observe(
            &turn_id,
            TurnEvent::Started {
                provider_turn_id: "bound".into(),
            },
        )
        .unwrap();
    target.session_id = Some("session".into());
    target.turn_id = Some("bound".into());
    chat.agent.target = target.clone();
    state.tree.update_target(&target).unwrap();
    host.store.commit(state).unwrap();
    (host, target, turn_id)
}

#[test]
fn live_stop_rejects_an_unsettled_turn_and_is_available_after_guidance() {
    for transition in ["steer", "uncertain", "terminal"] {
        let temp = TempDir::new().unwrap();
        let (mut host, target, ticket) = live_stop_fixture(&temp);
        let stop = request(
            "late-stop",
            Command::Stop {
                target: target.clone(),
            },
        );
        let mut state = host.store.state().clone();
        let chat = state.chat(&target).unwrap();
        match transition {
            "steer" => {
                let steer = Command::Send {
                    chat_reference_ids: vec![],
                    target: target.clone(),
                    text: "Guidance".into(),
                    mode: BusyMode::Steer,
                    attachments: vec![],
                };
                assert!(matches!(
                    chat.apply("steer", &steer),
                    Ok(Some(QueueEffect::Steer { .. }))
                ));
                assert_eq!(chat.queue.state(), "busy");
                assert!(!chat.queue.paused());
                host.store.commit(state).unwrap();
                assert!(matches!(host.handle(&stop), Ok(Reply::Receipt { .. })));
                assert!(host.store.state().chats[MAIN].queue.paused());
                continue;
            }
            "uncertain" => {
                chat.queue
                    .observe(
                        &ticket,
                        TurnEvent::Uncertain {
                            reason: "Lost acknowledgement".into(),
                        },
                    )
                    .unwrap();
            }
            _ => {
                chat.queue
                    .observe(
                        &ticket,
                        TurnEvent::Terminal {
                            outcome: Outcome::Completed,
                        },
                    )
                    .unwrap();
            }
        }
        let before = chat.queue.clone();
        assert!(!before.paused());
        host.store.commit(state).unwrap();
        let cursor = host.store.cursor();
        assert_eq!(host.snapshot().agents[0].target, target);
        assert!(matches!(host.handle(&stop), Err(Fault("stale_target", _))));
        assert_eq!(host.store.cursor(), cursor);
        assert_eq!(host.store.state().chats[MAIN].queue, before);
    }
}

#[test]
fn live_stop_accepts_busy_and_blocked_once_and_replays_the_saved_receipt() {
    for blocked in [false, true] {
        let temp = TempDir::new().unwrap();
        let (mut host, target, ticket) = live_stop_fixture(&temp);
        if blocked {
            let mut state = host.store.state().clone();
            state
                .chat(&target)
                .unwrap()
                .queue
                .observe(
                    &ticket,
                    TurnEvent::Blocked {
                        reason: "Permission pending".into(),
                    },
                )
                .unwrap();
            host.store.commit(state).unwrap();
        }
        let stop = Command::Stop {
            target: target.clone(),
        };
        let first = handle(&mut host, "stop", stop.clone());
        // This fixture has no provider pipe. The first interrupt is uncertain
        // and replay must not try to interrupt the same turn a second time.
        let queue = &host.store.state().chats[MAIN].queue;
        assert!(queue.paused());
        assert_eq!(queue.state(), "uncertain");
        let cursor = host.store.cursor();
        assert_eq!(handle(&mut host, "stop", stop.clone()), first);
        assert!(matches!(
            host.handle(&request("second", stop)),
            Err(Fault("stale_target", _))
        ));
        assert_eq!(host.store.cursor(), cursor);
    }
}

#[test]
fn saved_interruption_follow_up_is_bound_to_the_original_session_and_assignment() {
    let temp = TempDir::new().unwrap();
    let (host, target, ticket) = live_stop_fixture(&temp);
    let mut state = host.store.state().clone();
    let chat = state.chat(&target).unwrap();
    let send = Command::Send {
        chat_reference_ids: vec![],
        target: target.clone(),
        mode: BusyMode::InterruptAndFollowUp,
        text: "read this".into(),
        attachments: vec!["pinned".into()],
    };
    assert!(matches!(
        chat.apply("fallback", &send),
        Ok(Some(QueueEffect::Interrupt { .. }))
    ));
    chat.queue
        .observe(
            &ticket,
            TurnEvent::Terminal {
                outcome: Outcome::Interrupted,
            },
        )
        .unwrap();
    chat.queue
        .observe(
            &ticket,
            TurnEvent::Verified {
                provider_turn_id: target.turn_id.clone().unwrap(),
                outcome: Outcome::Interrupted,
            },
        )
        .unwrap();
    let mut idle = target.clone();
    idle.turn_id = None;
    chat.agent.target = idle.clone();
    assert!(chat.queue.ready());
    assert!(chat.queue.check_follow_up(&idle).is_ok());
    let restored: Chat = serde_json::from_slice(&serde_json::to_vec(chat).unwrap()).unwrap();
    for changed in [
        Target {
            session_id: None,
            ..idle.clone()
        },
        Target {
            session_id: Some("different".into()),
            ..idle.clone()
        },
        Target {
            revision: idle.revision + 1,
            ..idle.clone()
        },
        Target {
            attempt_id: "new".into(),
            ..idle.clone()
        },
    ] {
        let mut copy = restored.clone();
        copy.agent.target = changed.clone();
        assert!(copy.queue.hold_changed_follow_up(&changed));
        let resume = Command::Resume {
            target: changed,
            account: None,
        };
        assert!(copy.apply("resume", &resume).is_err());
        assert_eq!(copy.queue.release(), Ok(None));
        let row = &copy.queue.items()[0];
        assert_eq!(row.text, "read this");
        assert_eq!(row.attachments, ["pinned"]);
        copy.queue
            .apply(
                "hold",
                QueueCommand::Hold {
                    item_id: row.id.clone(),
                },
            )
            .unwrap();
        let item_id = copy.queue.items()[0].id.clone();
        copy.queue
            .apply(
                "edit",
                QueueCommand::Edit {
                    item_id,
                    text: "revised".into(),
                    attachments: vec![],
                },
            )
            .unwrap();
        assert!(copy.apply("resume", &resume).is_ok());
        assert!(
            matches!(copy.queue.release(), Ok(Some(QueueEffect::Start { message, .. })) if message.text == "revised")
        );
    }
}

fn sent_file_fixture(temp: &TempDir, bytes: &[u8]) -> (Host, Target, String) {
    let (mut host, target) = open(temp);
    let path = stage(&host);
    fs::write(&path, bytes).unwrap();
    let file = register(&mut host, &target, &path, "register");
    let files = vec![file.clone()];
    let command = send(&target, files.clone());
    if crate::attachments::mime(bytes) == "application/octet-stream" {
        // New sends reject opaque data. Older versions could still save it,
        // so retain the preview test for that historical queue record.
        assert!(matches!(
            host.handle(&request("rejected", command.clone())),
            Err(Fault("invalid_state", _))
        ));
        let mut state = host.store.state().clone();
        assert!(state.chat(&target).unwrap().queue.items().is_empty());
        state.attachments.pin(&target, &files).unwrap();
        state
            .chat(&target)
            .unwrap()
            .apply(FIRST, &command)
            .map_err(|e| e.1)
            .unwrap();
        host.store.commit(state).unwrap();
    } else {
        handle(&mut host, FIRST, command);
    }
    fs::remove_file(path).unwrap();
    let mut state = host.store.state().clone();
    state.providers.insert(
        "codex".into(),
        setup::Account {
            identity: "fixture".into(),
            digest: "verified".into(),
            ..Default::default()
        },
    );
    state.chat(&target).unwrap().account = Some("fixture".into());
    assert!(state.sent_attachment(&target, FIRST, &file).is_err());
    complete_file_send(state.chat(&target).unwrap());
    host.store.commit(state).unwrap();
    (host, target, file)
}

fn complete_file_send(chat: &mut Chat) {
    let Some(QueueEffect::Start { turn_id, message }) = chat.queue.release().unwrap() else {
        panic!()
    };
    chat.agent
        .messages
        .push(chat.submission_row(&message, "completed", Some(now())));
    chat.queue
        .observe(
            &turn_id,
            TurnEvent::Verified {
                provider_turn_id: "turn".into(),
                outcome: Outcome::Completed,
            },
        )
        .unwrap();
}

#[test]
fn sent_file_buttons_follow_handoff_and_reopening_even_when_separator_is_clipped() {
    for reopen in [false, true] {
        let temp = TempDir::new().unwrap();
        let (mut host, mut target, file) = sent_file_fixture(&temp, b"example");
        assert!(host.snapshot().agents[0].sent_file_previews.contains(FIRST));
        assert!(
            host.snapshot_for(&target.conversation_id).agents[0]
                .sent_file_previews
                .is_empty()
        );
        let mut state = host.store.state().clone();
        if reopen {
            let chat = state.chat(&target).unwrap();
            target.revision += 1;
            chat.agent.target = target.clone();
            chat.follow_up = Some((target.clone(), RETRY.into()));
            state.tree = Tree::new(&target, DEFAULT_ACTIVE_TURNS, 1);
        } else {
            let chat = state.chat(&target).unwrap();
            chat.handoff = Some(
                serde_json::from_value(serde_json::json!({
                    "id":"transfer", "source":target, "provider":"codex",
                    "input":"next", "hold_saved":false
                }))
                .unwrap(),
            );
            let mut boundary = chat.agent.messages[0].clone();
            boundary.id = crate::coordinator::key("handoff", &["transfer", "queued"]);
            boundary.role = "system".into();
            boundary.attachments.clear();
            chat.agent.messages.push(boundary);
        }
        let chat = state.chat(&target).unwrap();
        chat.apply(RETRY, &send(&target, vec![file.clone()]))
            .map_err(|e| e.1)
            .unwrap();
        complete_file_send(chat);
        assert!(state.sent_attachment(&target, FIRST, &file).is_err());
        assert!(state.sent_attachment(&target, RETRY, &file).is_ok());
        host.store.commit(state).unwrap();
        let mut snapshot = host.snapshot();
        let agent = &mut snapshot.agents[0];
        agent.messages.retain(|row| row.role == "user");
        assert_eq!(agent.messages.len(), 2);
        assert_eq!(agent.sent_file_previews, [RETRY.to_string()].into());
        assert!(
            host.store.state().chats[&target.conversation_id]
                .agent
                .sent_file_previews
                .is_empty()
        );
    }
}

fn preview(host: &mut Host, target: &Target, handle_id: &str, switch_account: bool) -> Reply {
    let reply = handle(
        host,
        "read",
        Command::ReadSentAttachment {
            target: target.clone(),
            message_id: FIRST.into(),
            attachment_id: handle_id.into(),
        },
    );
    assert!(matches!(reply, Reply::Receipt {status,..} if status=="pending"));
    let Update::Inspection(id, mcp, result) =
        host.inbox.recv_timeout(Duration::from_secs(5)).unwrap()
    else {
        panic!("missing read")
    };
    if switch_account {
        let mut state = host.store.state().clone();
        state.providers.get_mut("codex").unwrap().identity = "other".into();
        host.store.commit(state).unwrap();
    }
    host.finish_inspection(id, mcp, result)
        .map_err(|e| e.1)
        .unwrap();
    host.results.pop().unwrap()
}

#[test]
fn sent_attachment_is_a_bounded_read_without_a_path_name_or_receipt() {
    for (bytes, expected) in [
        (vec![b'x'; 512 * 1024], "text/plain"),
        (b"\x89PNG\r\n\x1a\n".to_vec(), "image/png"),
        (vec![0, 1], "application/octet-stream"),
    ] {
        let temp = TempDir::new().unwrap();
        let (mut host, target, file) = sent_file_fixture(&temp, &bytes);
        let cursor = host.store.cursor();
        let reply = preview(&mut host, &target, &file, false);
        assert_eq!(host.store.cursor(), cursor);
        assert_eq!(format!("{reply:?}"), "SentAttachment");
        let wire = String::from_utf8(Frame::new(reply.clone()).encode().unwrap()).unwrap();
        assert!(!wire.contains("example.txt") && !wire.contains("Attachments/"));
        let Reply::SentAttachment {
            data,
            mime,
            message_id,
            attachment_id,
            ..
        } = reply
        else {
            panic!()
        };
        assert_eq!(mime, expected);
        assert_eq!(message_id, FIRST);
        assert_eq!(attachment_id, file);
        if expected == "application/octet-stream" {
            assert!(data.is_empty());
        } else {
            assert_eq!(data, crate::attachments::base64(&bytes));
        }
    }
}

#[test]
fn sent_attachment_denies_unrelated_or_stale_rows_and_rechecks_after_read() {
    let temp = TempDir::new().unwrap();
    let (mut host, target, file) = sent_file_fixture(&temp, b"private");
    let mut state = host.store.state().clone();
    assert!(state.sent_attachment(&target, RETRY, &file).is_err());
    assert!(
        state
            .sent_attachment(&target, FIRST, "skill_example")
            .is_err()
    );
    assert!(
        state
            .sent_attachment(
                &Target {
                    generation: 2,
                    ..target.clone()
                },
                FIRST,
                &file
            )
            .is_err()
    );
    for variant in 0..8 {
        let mut altered = state.clone();
        let chat = altered.chat(&target).unwrap();
        match variant {
            0 => altered.selected_session = Some("another".into()),
            1 => chat.account = None,
            2 => chat.agent.messages[0].role = "assistant".into(),
            3 => chat.agent.messages[0].status = "uncertain".into(),
            4 => {
                chat.routed.insert(FIRST.into());
            }
            5 => chat.agent.messages[0].attachments.clear(),
            6 => chat.agent.messages.push(chat.agent.messages[0].clone()),
            _ => altered.providers.clear(),
        }
        assert!(altered.sent_attachment(&target, FIRST, &file).is_err());
    }
    let other = state
        .attachments
        .add(&host.home, &target, "unsent", &stage(&host))
        .unwrap();
    state.chat(&target).unwrap().agent.messages[0]
        .attachments
        .push(other.clone());
    assert!(state.sent_attachment(&target, FIRST, &other).is_err());
    assert!(matches!(
        preview(&mut host, &target, &file, true),
        Reply::Error { .. }
    ));
}

#[test]
fn sent_attachment_rejects_replaced_bytes_even_at_the_same_size() {
    let temp = TempDir::new().unwrap();
    let (mut host, target, file) = sent_file_fixture(&temp, b"private");
    let path = host.home.join("artifacts/attachments").join(&file);
    fs::write(&path, b"altered").unwrap();
    assert!(matches!(
        preview(&mut host, &target, &file, false),
        Reply::Error { .. }
    ));
    fs::remove_file(&path).unwrap();
    std::os::unix::fs::symlink(stage(&host), path).unwrap();
    assert!(matches!(
        preview(&mut host, &target, &file, false),
        Reply::Error { .. }
    ));
}
