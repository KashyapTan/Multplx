use super::*;
use base64::{Engine as _, engine::general_purpose::STANDARD};
use std::{
    fs,
    io::Write,
    os::unix::fs::{PermissionsExt, symlink},
};
use tempfile::TempDir;

fn open(temp: &TempDir) -> Host {
    let mut host = Host::open(&temp.path().join("Workspace")).unwrap();
    host.connected = true;
    host
}

fn request(id: &str, command: Command) -> Request {
    let request = Request {
        v: VERSION,
        id: id.into(),
        command,
    };
    Request::decode(&serde_json::to_vec(&request).unwrap()).unwrap()
}

fn live(host: &Host) -> (State, Target) {
    let mut state = host.store.state().clone();
    let mut target = state.chats[MAIN].agent.target.clone();
    let chat = state.chat(&target).unwrap();
    chat.apply(
        "input",
        &Command::Send {
            chat_reference_ids: vec![],
            target: target.clone(),
            text: "Show the result".into(),
            mode: BusyMode::Queue,
            attachments: vec![],
        },
    )
    .map_err(|e| e.1)
    .unwrap();
    let Some(QueueEffect::Start { turn_id, .. }) = chat.queue.release().unwrap() else {
        panic!("missing reservation");
    };
    chat.queue
        .observe(
            &turn_id,
            TurnEvent::Started {
                provider_turn_id: "turn".into(),
            },
        )
        .unwrap();
    target.execution_id = "run-current".into();
    target.session_id = Some("session".into());
    target.turn_id = Some("turn".into());
    chat.agent.target = target.clone();
    chat.execution = Some(provider::Dispatch {
        submitted: true,
        ..Default::default()
    });
    state.tree.update_target(&target).unwrap();
    (state, target)
}

fn png(seed: u8, size: u32) -> Vec<u8> {
    let mut bytes = b"\x89PNG\r\n\x1a\n".to_vec();
    let mut chunk = |kind: &[u8], data: &[u8]| {
        let mut sum = flate2::Crc::new();
        sum.update(kind);
        sum.update(data);
        bytes.extend((data.len() as u32).to_be_bytes());
        bytes.extend(kind);
        bytes.extend(data);
        bytes.extend(sum.sum().to_be_bytes());
    };
    let mut header = size.to_be_bytes().repeat(2);
    header.extend([8, 2, 0, 0, 0]);
    chunk(b"IHDR", &header);
    let mut encoder = flate2::write::ZlibEncoder::new(vec![], flate2::Compression::none());
    let mut line = vec![seed; 1 + 3 * size as usize];
    line[0] = 0;
    for _ in 0..size {
        encoder.write_all(&line).unwrap();
    }
    chunk(b"IDAT", &encoder.finish().unwrap());
    chunk(b"IEND", &[]);
    bytes
}

fn payload(seed: u8) -> ImagePayload {
    ImagePayload::from_bytes(png(seed, 2), None).unwrap()
}

fn capture(
    host: &Host,
    state: &mut State,
    target: &Target,
    batch: Vec<ImagePayload>,
) -> Vec<ChatImage> {
    let images = state.capture_images(&host.home, target, batch).unwrap();
    let chat = state.chat(target).unwrap();
    chat.agent.messages.push(Message {
        id: format!(
            "{}:tool:capture-{}",
            target.execution_id,
            chat.agent.messages.len()
        ),
        timestamp_ms: Some(now()),
        actual_model: None,
        role: "system".into(),
        status: "completed".into(),
        text: "Integration tool".into(),
        attachments: vec![],
        images: images.clone(),
    });
    images
}

fn read(host: &mut Host, target: &Target, image: &ChatImage, offset: u64) -> Reply {
    let req = request(
        &format!("read-{offset}"),
        Command::ReadChatImage {
            target: target.clone(),
            image_id: image.id.clone(),
            offset,
        },
    );
    assert!(matches!(host.handle(&req),Ok(Reply::Receipt {status,..}) if status=="pending"));
    let Update::Inspection(id, mcp, result) =
        host.inbox.recv_timeout(Duration::from_secs(10)).unwrap()
    else {
        panic!("missing image read")
    };
    host.finish_inspection(id, mcp, result)
        .map_err(|e| e.1)
        .unwrap();
    host.results.pop().unwrap()
}

#[test]
fn tool_refs_become_assistant_outputs_only_on_request_and_keep_order() {
    let temp = TempDir::new().unwrap();
    let host = open(&temp);
    let (mut state, target) = live(&host);
    let captured = capture(
        &host,
        &mut state,
        &target,
        vec![payload(1), payload(2), payload(1)],
    );
    assert_eq!(captured.len(), 2);
    assert_eq!(state.turn_images(&target).unwrap(), captured);
    assert_eq!(state.chats[MAIN].agent.messages.len(), 1);
    let present = |index: usize| Selection::Existing(captured[index].id.clone());
    let shown = state
        .show_images(
            &host.home,
            &target,
            vec![present(1), present(0), present(1)],
        )
        .unwrap();
    assert_eq!(shown, [captured[1].clone(), captured[0].clone()]);
    state
        .show_images(&host.home, &target, vec![present(0)])
        .unwrap();
    let rows = &state.chats[MAIN].agent.messages;
    assert_eq!(rows.len(), 2);
    assert_eq!(rows[0].role, "system");
    assert_eq!(rows[0].images, captured);
    assert_eq!(rows[1].role, "assistant");
    assert_eq!(rows[1].images, shown);
    assert_eq!(
        fs::read_dir(host.home.join("artifacts/chat-images"))
            .unwrap()
            .count(),
        2
    );
    let mut stale = target.clone();
    stale.turn_id = Some("old".into());
    assert!(state.turn_images(&stale).is_err());
    assert!(
        state
            .show_images(&host.home, &stale, vec![present(0)])
            .is_err()
    );
    let mut later = target.clone();
    later.execution_id = "run-later".into();
    state.chat(&target).unwrap().agent.target = later.clone();
    assert!(state.turn_images(&later).unwrap().is_empty());
    assert!(
        state
            .show_images(&host.home, &later, vec![present(0)])
            .is_err()
    );
    assert!(state.image_for_app(&later, &captured[0].id).is_ok());
    state
        .chat(&later)
        .unwrap()
        .execution
        .as_mut()
        .unwrap()
        .terminal = Some(Outcome::Completed);
    assert!(
        state
            .capture_images(&host.home, &later, vec![payload(1)])
            .is_err()
    );
}

#[test]
fn saved_original_survives_restart_and_reads_in_bounded_verified_frames() {
    let temp = TempDir::new().unwrap();
    let mut host = open(&temp);
    let (mut state, target) = live(&host);
    let bytes = png(123, 512);
    let encoded = STANDARD.encode(&bytes);
    assert!(encoded.len() > MAX_FRAME_BYTES);
    let payload = ImagePayload::from_base64(&encoded, Some("image/png")).unwrap();
    let image = capture(&host, &mut state, &target, vec![payload]).remove(0);
    state
        .show_images(
            &host.home,
            &target,
            vec![Selection::Existing(image.id.clone())],
        )
        .unwrap();
    host.store.commit(state).unwrap();
    let save = request(
        "save",
        Command::SaveChatImage {
            target: target.clone(),
            image_id: image.id.clone(),
        },
    );
    for _ in 0..2 {
        assert!(matches!(host.handle(&save),Ok(Reply::Receipt{status,..}) if status=="saved"));
    }
    let snapshot = host.snapshot();
    assert_eq!(snapshot.agents[0].saved_images.len(), 1);
    assert!(snapshot.agents[0].saved_images[0].saved);
    assert!(
        snapshot.agents[0]
            .messages
            .iter()
            .all(|m| m.images[0].saved)
    );
    for value in [
        serde_json::to_string(&snapshot).unwrap(),
        fs::read_to_string(host.home.join("host.state")).unwrap(),
    ] {
        assert!(!value.contains(&encoded[..128]));
        assert!(!value.contains("chat-images"));
    }
    let directory = host.home.join("artifacts/chat-images");
    assert_eq!(fs::read_dir(&directory).unwrap().count(), 1);
    let path = directory.join(&image.sha256);
    assert_eq!(
        directory.metadata().unwrap().permissions().mode() & 0o7777,
        0o700
    );
    assert_eq!(
        path.metadata().unwrap().permissions().mode() & 0o7777,
        0o600
    );
    assert_eq!(fs::read(&path).unwrap(), bytes);
    drop(host);
    let mut host = open(&temp);
    let agent = &host.snapshot().agents[0];
    assert_eq!(agent.saved_images[0].id, image.id);
    assert_ne!(target.owner_id, agent.target.owner_id);
    assert!(
        host.store
            .state()
            .image_for_app(&target, &image.id)
            .is_err()
    );
    assert!(host.store.state().images.reader(image.clone(), 1).is_err());
    assert!(
        host.store
            .state()
            .images
            .reader(image.clone(), image.size)
            .is_err()
    );
    let cursor = host.store.cursor();
    let mut output = vec![];
    while output.len() < bytes.len() {
        let reply = read(&mut host, &agent.target, &image, output.len() as u64);
        assert_eq!(format!("{reply:?}"), "ChatImage");
        assert!(Frame::new(reply.clone()).encode().unwrap().len() < MAX_FRAME_BYTES);
        let Reply::ChatImage {
            image_id,
            offset,
            data,
            size,
            sha256,
            ..
        } = reply
        else {
            panic!("missing chunk")
        };
        assert_eq!(image_id, image.id);
        assert_eq!(offset, output.len() as u64);
        assert_eq!(size, image.size);
        assert_eq!(sha256, image.sha256);
        let block = STANDARD.decode(data).unwrap();
        assert_eq!(block.len(), (bytes.len() - output.len()).min(384 * 1024));
        output.extend(block);
    }
    assert_eq!(output, bytes);
    assert_eq!(host.store.cursor(), cursor);
}

#[test]
fn invalid_scope_or_corrupt_original_does_not_mutate_a_turn_or_disclose_bytes() {
    let temp = TempDir::new().unwrap();
    let host = open(&temp);
    let (mut state, target) = live(&host);
    let image = capture(&host, &mut state, &target, vec![payload(5)]).remove(0);
    let directory = host.home.join("artifacts/chat-images");
    let path = directory.join(&image.sha256);
    let previous = serde_json::to_string(&state).unwrap();
    let mut stale = target.clone();
    stale.owner_id = "old".into();
    assert!(state.image_for_app(&stale, &image.id).is_err());
    assert!(state.image_for_app(&target, "../host.state").is_err());
    assert!(
        state
            .image_for_app(&target, &format!("img_{}", "a".repeat(32)))
            .is_err()
    );
    let mut foreign = state.clone();
    foreign.selected_session = Some("elsewhere".into());
    assert!(foreign.image_for_app(&target, &image.id).is_err());
    assert!(foreign.save_image(&host.home, &target, &image.id).is_err());
    let other = directory.join("backup");
    fs::rename(&path, &other).unwrap();
    symlink(&other, &path).unwrap();
    let denied = |state: &mut State| {
        let reader = state.images.reader(image.clone(), 0).unwrap();
        assert!(reader.read(&host.home, "test".into()).is_err());
        assert!(state.save_image(&host.home, &target, &image.id).is_err());
        assert!(
            state
                .show_images(
                    &host.home,
                    &target,
                    vec![Selection::Existing(image.id.clone())]
                )
                .is_err()
        );
        assert_eq!(serde_json::to_string(state).unwrap(), previous);
    };
    denied(&mut state);
    fs::remove_file(&path).unwrap();
    fs::hard_link(&other, &path).unwrap();
    denied(&mut state);
    fs::remove_file(&other).unwrap();
    fs::set_permissions(&path, fs::Permissions::from_mode(0o644)).unwrap();
    denied(&mut state);
    fs::set_permissions(&path, fs::Permissions::from_mode(0o600)).unwrap();
    let mut data = fs::read(&path).unwrap();
    data[0] ^= 1;
    fs::write(&path, data).unwrap();
    denied(&mut state);
    fs::remove_file(&path).unwrap();
    denied(&mut state);
}

#[test]
fn failed_batch_is_atomic_and_expiry_preserves_outputs_and_saved_captures() {
    let temp = TempDir::new().unwrap();
    let host = open(&temp);
    let (mut state, target) = live(&host);
    let captures = capture(
        &host,
        &mut state,
        &target,
        vec![payload(1), payload(2), payload(3)],
    );
    let directory = host.home.join("artifacts/chat-images");
    let before = serde_json::to_string(&state).unwrap();
    let mut pending = [payload(4), payload(5)];
    pending.sort_by_key(|p| p.describe(&target).sha256);
    let conflict = directory.join(pending[1].describe(&target).sha256);
    symlink("no-target", &conflict).unwrap();
    assert!(
        state
            .capture_images(&host.home, &target, pending.to_vec())
            .is_err()
    );
    assert!(!directory.join(pending[0].describe(&target).sha256).exists());
    assert!(conflict.is_symlink());
    fs::remove_file(conflict).unwrap();
    assert!(
        state
            .capture_images(&host.home, &target, vec![payload(4); MAX_IMAGES + 1])
            .is_err()
    );
    assert!(
        state
            .show_images(
                &host.home,
                &target,
                vec![
                    Selection::Import(payload(5)),
                    Selection::Existing("foreign".into())
                ]
            )
            .is_err()
    );
    assert_eq!(serde_json::to_string(&state).unwrap(), before);
    assert_eq!(fs::read_dir(&directory).unwrap().count(), 3);
    state
        .show_images(
            &host.home,
            &target,
            vec![Selection::Existing(captures[0].id.clone())],
        )
        .unwrap();
    state
        .save_image(&host.home, &target, &captures[1].id)
        .unwrap();
    let later = now() + MAX_INTERMEDIATE_AGE_MS + 1;
    assert!(!state.expire_images(later));
    state.chat(&target).unwrap().execution = None;
    assert!(state.expire_images(later));
    state.images.collect(&host.home).unwrap();
    assert_eq!(fs::read_dir(directory).unwrap().count(), 2);
    assert!(state.image_for_app(&target, &captures[0].id).is_ok());
    assert!(state.image_for_app(&target, &captures[1].id).unwrap().saved);
    assert!(state.image_for_app(&target, &captures[2].id).is_err());
}

#[test]
fn pending_read_is_fenced_when_the_selected_session_changes() {
    let temp = TempDir::new().unwrap();
    let mut host = open(&temp);
    let (mut state, target) = live(&host);
    let image = capture(&host, &mut state, &target, vec![payload(42)]).remove(0);
    host.store.commit(state).unwrap();
    let req = request(
        "pending-read",
        Command::ReadChatImage {
            target: target.clone(),
            image_id: image.id.clone(),
            offset: 0,
        },
    );
    let mut malicious = serde_json::to_value(&req).unwrap();
    malicious["path"] = serde_json::json!("/arbitrary/source");
    assert!(Request::decode(&serde_json::to_vec(&malicious).unwrap()).is_err());
    assert!(matches!(host.handle(&req),Ok(Reply::Receipt {status,..}) if status=="pending"));
    let Update::Inspection(id, mcp, result) =
        host.inbox.recv_timeout(Duration::from_secs(10)).unwrap()
    else {
        panic!("missing image read");
    };
    assert!(matches!(result, Ok(Reply::ChatImage { .. })));
    let navigate = request(
        "switch",
        Command::CreateWorkspaceSession {
            target: target.clone(),
            expected_workspace_session_id: MAIN.into(),
        },
    );
    host.handle(&navigate).map_err(|e| e.1).unwrap();
    let other = &host.snapshot().agents[0].target;
    assert_ne!(other.conversation_id, target.conversation_id);
    assert!(host.store.state().image_for_app(other, &image.id).is_err());
    host.finish_inspection(id, mcp, result)
        .map_err(|e| e.1)
        .unwrap();
    assert!(matches!(&host.results[..], [Reply::Error{code,..}] if code=="stale_target"));
}

#[test]
fn saved_images_remain_discoverable_after_snapshot_clipping() {
    let temp = TempDir::new().unwrap();
    let mut host = open(&temp);
    let (mut state, target) = live(&host);
    let image = capture(&host, &mut state, &target, vec![payload(9)]).remove(0);
    state.save_image(&host.home, &target, &image.id).unwrap();
    let chat = state.chat(&target).unwrap();
    chat.agent.messages[0].text = "x".repeat(MAX_FRAME_BYTES);
    host.store.commit(state).unwrap();
    let agent = &host.snapshot().agents[0];
    assert!(agent.history_truncated);
    assert!(agent.messages.is_empty());
    assert_eq!(agent.saved_images[0].id, image.id);
    let mut state = host.store.state().clone();
    state.chat(&target).unwrap().agent.messages.clear();
    state.expire_images(now());
    host.store.commit(state).unwrap();
    assert!(
        matches!(read(&mut host,&target,&image,0),Reply::ChatImage{ image_id,.. } if image_id==image.id)
    );
}

#[test]
fn provider_images_cannot_bypass_stop_or_a_saved_completion_report() {
    let temp = TempDir::new().unwrap();
    let host = open(&temp);
    let (mut state, target) = live(&host);
    let captured = capture(&host, &mut state, &target, vec![payload(3)]).remove(0);
    let assert_closed = |mut closed: State| {
        let before = serde_json::to_value(&closed).unwrap();
        assert!(
            closed
                .present_images(
                    &host.home,
                    &target,
                    Some("reply"),
                    vec![Selection::Import(payload(4))]
                )
                .is_err()
        );
        assert!(
            closed
                .show_images(
                    &host.home,
                    &target,
                    vec![Selection::Existing(captured.id.clone())]
                )
                .is_err()
        );
        assert_eq!(serde_json::to_value(&closed).unwrap(), before);
    };
    let mut reported = state.clone();
    reported
        .chat(&target)
        .unwrap()
        .execution
        .as_mut()
        .unwrap()
        .completion = Some(
        serde_json::from_value(
            serde_json::json!({"id":"done","text":"Completed","evidence":"record"}),
        )
        .unwrap(),
    );
    assert_closed(reported);
    let mut stopped = state.clone();
    stopped
        .chat(&target)
        .unwrap()
        .queue
        .apply(
            "stop",
            QueueCommand::Stop {
                turn_id: target.turn_id.clone(),
            },
        )
        .unwrap();
    assert_closed(stopped);
    let mut paused = state.clone();
    paused.chat(&target).unwrap().queue.hold_after_compaction();
    assert_closed(paused);
    for event in [
        TurnEvent::Blocked {
            reason: "Review".into(),
        },
        TurnEvent::Uncertain {
            reason: "Exit".into(),
        },
    ] {
        let mut closed = state.clone();
        let queue = &mut closed.chat(&target).unwrap().queue;
        let id = queue.active().unwrap().turn_id.clone();
        queue.observe(&id, event).unwrap();
        assert_closed(closed);
    }
    assert_eq!(
        fs::read_dir(host.home.join("artifacts/chat-images"))
            .unwrap()
            .count(),
        1
    );
    for seed in [3, 4, 3] {
        state
            .present_images(
                &host.home,
                &target,
                Some("reply"),
                vec![Selection::Import(payload(seed))],
            )
            .unwrap();
        let row = state
            .chat(&target)
            .unwrap()
            .agent
            .messages
            .last_mut()
            .unwrap();
        assert_eq!(row.role, "assistant");
        if row.images.len() == 1 {
            row.text = "These two views".into();
        }
        assert_eq!(row.text, "These two views");
    }
    let rows = &state.chats[MAIN].agent.messages;
    assert_eq!(rows.len(), 2);
    assert_eq!(rows[1].images.len(), 2);
    assert_eq!(rows[1].images[0], captured);
}
