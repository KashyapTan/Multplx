//! Controlled actor and tool observations against a disposable real owner.
//! No account, user image or provider process.
use super::*;
use crate::media::{ImagePayload, MAX_IMAGE_BYTES};
use base64::{Engine as _, engine::general_purpose::STANDARD};
use std::{fs, os::unix::fs::symlink};

const PNG: &str =
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=";
const GIF: &str = "R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw==";

fn capture(host: &mut Host, actor: &Target) -> Vec<ChatImage> {
    let mut state = host.store.state().clone();
    let images = state
        .capture_images(
            &host.home,
            actor,
            [PNG, PNG, GIF]
                .map(|payload| ImagePayload::from_base64(payload, None).unwrap())
                .into(),
        )
        .unwrap();
    state.chat(actor).unwrap().agent.messages.push(Message {
        id: format!("{}:tool:private-call", actor.execution_id),
        timestamp_ms: Some(now()),
        actual_model: None,
        role: "system".into(),
        status: "completed".into(),
        text: "Tool finished".into(),
        attachments: vec![],
        images: images.clone(),
    });
    host.store.commit(state).unwrap();
    images
}

fn pin(host: &mut Host, actor: &Target) -> PathBuf {
    let mut state = host.store.state().clone();
    let cwd = match state.projects.prepare(actor).unwrap() {
        Some(c) => c.path,
        None => host.scratch(actor).unwrap(),
    };
    let chat = state.chat(actor).unwrap();
    let output = OutputDirectory::pin(&cwd, chat).unwrap();
    chat.execution.as_mut().unwrap().image_output = Some(output);
    host.store.commit(state).unwrap();
    cwd
}

fn displayed(host: &Host, actor: &Target) -> Vec<ChatImage> {
    host.store.state().chats[&actor.conversation_id]
        .agent
        .messages
        .iter()
        .filter(|m| m.role == "assistant")
        .flat_map(|m| m.images.clone())
        .collect()
}

fn legacy(arguments: &Value) -> Value {
    json!({"request":json!({"action":"invoke","operation":"chat_images","arguments":arguments}).to_string()})
}

#[test]
fn image_list_is_private_and_only_selected_captures_are_displayed_once() {
    let (_tmp, mut host, actor) = fixture();
    let originals = capture(&mut host, &actor);
    let list = json!({"action":"list"});
    let items = replay(&mut host, &actor, "list", "mx_images", list.clone());
    assert_eq!(items["images"].as_array().unwrap().len(), 2);
    assert_eq!(items["images"][0]["mime"], "image/png");
    assert_eq!(items["images"][1]["mime"], "image/gif");
    // The second PNG was a duplicate, so the third source image is
    // second among the retained images, without a claimed source index.
    assert_eq!(items["images"][1]["retained_result"], 1);
    assert_eq!(items["images"][1]["retained_image"], 2);
    assert!(items["images"][1].get("image_in_result").is_none());
    assert!(
        items["order"]
            .as_str()
            .unwrap()
            .contains("Missing or duplicate")
    );
    assert_eq!(items["images"][1]["shown"], false);
    let id = &items["images"][1]["id"];
    assert_eq!(id.as_str().unwrap().len(), 64);
    for private in [
        "private-call",
        PNG,
        GIF,
        &originals[0].sha256,
        &originals[1].id,
    ] {
        assert!(!items.to_string().contains(private));
    }
    assert!(
        host.call(&actor, "legacy-list", "mx_application", legacy(&list))
            .is_err()
    );
    assert!(displayed(&host, &actor).is_empty());
    let show = json!({"action":"show","images":[{"id":id},{"id":id}]});
    let result = replay(&mut host, &actor, "show", "mx_images", show.clone());
    assert_eq!(result["status"], "shown");
    assert_eq!(result["images"][0]["id"], *id);
    assert!(
        host.call(&actor, "legacy-show", "mx_application", legacy(&show))
            .is_err()
    );
    call(&mut host, &actor, "repeat", "mx_images", show.clone());
    assert_eq!(displayed(&host, &actor), originals[1..]);
    let current = call(&mut host, &actor, "updated", "mx_images", list.clone());
    assert_eq!(current["images"][0]["shown"], false);
    assert_eq!(current["images"][1]["shown"], true);
    assert!(
        host.call(&actor, "show", "mx_images", list.clone())
            .is_err()
    );

    // Same session, new execution. Old receipts and references are inert.
    let idle = settle(&mut host, &actor);
    let mut state = host.store.state().clone();
    state
        .route(
            &idle,
            queue::Message {
                id: "next-message".into(),
                text: "Follow up".into(),
                attachments: vec![],
            },
        )
        .unwrap();
    host.store.commit(state).unwrap();
    let next = start(&mut host, idle);
    for (key, args) in [
        ("list", list.clone()),
        ("show", show.clone()),
        ("later", show),
    ] {
        assert!(host.call(&next, key, "mx_images", args).is_err(), "{key}");
    }
    assert_eq!(
        call(&mut host, &next, "new-list", "mx_images", list)["images"],
        json!([])
    );
    assert_eq!(displayed(&host, &next), originals[1..]);
}

fn solid_png(width: u32, height: u32) -> Vec<u8> {
    use flate2::{Compression, Crc, write::ZlibEncoder};
    use std::io::Write;

    let mut png = b"\x89PNG\r\n\x1a\n".to_vec();
    let mut chunk = |kind: &[u8; 4], data: &[u8]| {
        let mut crc = Crc::new();
        crc.update(kind);
        crc.update(data);
        png.extend((data.len() as u32).to_be_bytes());
        png.extend(kind);
        png.extend(data);
        png.extend(crc.sum().to_be_bytes());
    };
    let mut header = width.to_be_bytes().to_vec();
    header.extend(height.to_be_bytes());
    header.extend([8, 2, 0, 0, 0]);
    chunk(b"IHDR", &header);
    chunk(b"sRGB", &[0]);
    let mut encoder = ZlibEncoder::new(vec![], Compression::best());
    let row = vec![0; 1 + width as usize * 3];
    for _ in 0..height {
        encoder.write_all(&row).unwrap();
    }
    let data = encoder.finish().unwrap();
    chunk(b"IDAT", &data[..1]);
    chunk(b"IDAT", &data[1..]);
    chunk(b"IEND", &[]);
    png
}

#[test]
fn compressed_png_with_ancillary_and_split_data_chunks_is_shown_once() {
    let png = solid_png(1536, 960);
    let (_tmp, mut host, actor) = fixture();
    let cwd = pin(&mut host, &actor);
    fs::write(cwd.join("calibration.png"), &png).unwrap();
    let show = json!({"action":"show","images":[{"path":"calibration.png"}]});
    assert_eq!(
        replay(&mut host, &actor, "show", "mx_images", show)["status"],
        "shown"
    );
    let images = displayed(&host, &actor);
    assert_eq!(images.len(), 1);
    assert_eq!(images[0].size, png.len() as u64);
}

#[test]
fn local_jpeg_and_webp_keep_their_original_formats() {
    // One gray JPEG pixel and the red/green WebP from ChatImageTests.
    const JPEG: &str = "/9j/2wBDAAEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQH/wAALCAABAAEBAREA/8QAJgABAAAAAAAAAAAAAAAAAAAAABABAAAAAAAAAAAAAAAAAAAAAP/aAAgBAQAAPwA//9k=";
    const WEBP: &str = "UklGRh4AAABXRUJQVlA4TBEAAAAvAQAAAA+w//Mf8x8VMqL/AQA=";
    let (_tmp, mut host, actor) = fixture();
    let cwd = pin(&mut host, &actor);
    fs::write(cwd.join("sample.jpg"), STANDARD.decode(JPEG).unwrap()).unwrap();
    fs::write(cwd.join("sample.webp"), STANDARD.decode(WEBP).unwrap()).unwrap();
    let show = json!({"action":"show","images":[{"path":"sample.jpg"},{"path":"sample.webp"}]});
    let saved = replay(&mut host, &actor, "show", "mx_images", show);
    assert_eq!(saved["images"][0]["mime"], "image/jpeg");
    assert_eq!(saved["images"][1]["mime"], "image/webp");
    assert_eq!(displayed(&host, &actor).len(), 2);
}

#[test]
fn png_viewer_dimensions_are_checked_before_any_shown_receipt() {
    let (_tmp, mut host, actor) = fixture();
    let cwd = pin(&mut host, &actor);
    let path = cwd.join("wide.png");
    let show = json!({"action":"show","images":[{"path":"wide.png"}]});
    fs::write(&path, solid_png(16_385, 1)).unwrap();
    let before = host.store.cursor();
    for call in ["wide", "again"] {
        let Err(Fault("invalid_state", reason)) =
            host.call(&actor, call, "mx_images", show.clone())
        else {
            panic!("expected a PNG dimension error")
        };
        assert!(reason.contains("16,384") && reason.contains("40 million"));
    }
    assert!(displayed(&host, &actor).is_empty());
    assert_eq!(host.store.cursor(), before + 1);
    let snapshot = host.snapshot();
    let rows = &snapshot.agents[0].messages;
    let note = rows
        .iter()
        .find(|row| row.id.ends_with(":image-dimensions"))
        .unwrap();
    assert_eq!(note.role, "system");
    assert_eq!(note.status, "failed");
    assert!(!note.text.contains("wide.png"));

    fs::write(&path, solid_png(16_384, 1)).unwrap();
    assert_eq!(
        replay(&mut host, &actor, "fixed", "mx_images", show)["status"],
        "shown"
    );
    assert_eq!(displayed(&host, &actor).len(), 1);
}

#[test]
fn malformed_local_png_never_reports_shown_or_leaks_the_path() {
    let (_tmp, mut host, actor) = fixture();
    let cwd = pin(&mut host, &actor);
    let png = STANDARD.decode(PNG).unwrap();
    fs::write(cwd.join("good.png"), &png).unwrap();
    let path = cwd.join("private-chart.png");
    let show = json!({"action":"show","images":[{"path":"good.png"},{"path":"private-chart.png"}]});
    let mut wrong_signature = png.clone();
    wrong_signature[0] = 0;
    let mut bad_crc = png.clone();
    bad_crc[32] ^= 1;
    let mut invalid_length = png.clone();
    invalid_length[33..37].copy_from_slice(&u32::MAX.to_be_bytes());
    for bytes in [
        &png[..8],
        &png[..png.len() - 1],
        &wrong_signature,
        &bad_crc,
        &invalid_length,
    ] {
        fs::write(&path, bytes).unwrap();
        let Err(Fault("invalid_state", reason)) =
            host.call(&actor, "bad", "mx_images", show.clone())
        else {
            panic!("expected a format error")
        };
        assert_eq!(reason, super::super::images::INVALID_FORMAT);
        assert!(displayed(&host, &actor).is_empty());
    }
    let snapshot = host.snapshot();
    let warnings: Vec<_> = snapshot.agents[0]
        .messages
        .iter()
        .filter(|m| m.role == "system" && m.status == "failed")
        .collect();
    assert_eq!(warnings.len(), 1);
    assert!(warnings[0].text.contains("Image not shown"));
    assert!(!warnings[0].text.contains("private-chart"));
    fs::write(&path, &png).unwrap();
    assert_eq!(
        replay(&mut host, &actor, "fixed", "mx_images", show)["status"],
        "shown"
    );
    assert_eq!(displayed(&host, &actor).len(), 1);
}

#[test]
fn image_paths_stay_inside_the_current_writable_starting_directory() {
    let (tmp, mut host, actor) = fixture();
    let cwd = pin(&mut host, &actor);
    let png = STANDARD.decode(PNG).unwrap();
    fs::create_dir(cwd.join("charts")).unwrap();
    fs::write(cwd.join("charts/output.PNG"), &png).unwrap();
    fs::write(cwd.join("current.gif"), STANDARD.decode(GIF).unwrap()).unwrap();
    let outside = tmp.path().join("outside.png");
    fs::write(&outside, &png).unwrap();
    symlink(&outside, cwd.join("link.png")).unwrap();
    symlink(tmp.path(), cwd.join("redirect")).unwrap();
    fs::hard_link(&outside, cwd.join("linked.png")).unwrap();
    for name in [".hidden.png", "credentials.png", "incorrect.jpg", "old.png"] {
        fs::write(cwd.join(name), &png).unwrap();
    }
    fs::File::open(cwd.join("old.png"))
        .unwrap()
        .set_modified(UNIX_EPOCH)
        .unwrap();
    fs::write(cwd.join("text.png"), b"not an image").unwrap();
    fs::File::create(cwd.join("large.png"))
        .unwrap()
        .set_len(MAX_IMAGE_BYTES as u64 + 1)
        .unwrap();
    let cursor = host.store.cursor();
    for bad in [
        "link.png",
        "redirect/outside.png",
        "linked.png",
        ".hidden.png",
        "credentials.png",
        "old.png",
        "large.png",
        "../outside.png",
        "absent.png",
        outside.to_str().unwrap(),
    ] {
        let args = json!({"action":"show","images":[{"path":"charts/output.PNG"},{"path":bad}]});
        assert!(
            host.call(&actor, "bad", "mx_images", args).is_err(),
            "{bad}"
        );
    }
    assert_eq!(host.store.cursor(), cursor);
    assert!(displayed(&host, &actor).is_empty());

    for bad in ["incorrect.jpg", "text.png"] {
        let args = json!({"action":"show","images":[{"path":"charts/output.PNG"},{"path":bad}]});
        assert!(host.call(&actor, "bad", "mx_images", args).is_err());
    }
    assert_eq!(host.store.cursor(), cursor + 1); // One format notice, no image receipt.
    assert!(displayed(&host, &actor).is_empty());

    let args =
        json!({"action":"show","images":[{"path":"current.gif"},{"path":"./charts/output.PNG"}]});
    let saved = call(&mut host, &actor, "return", "mx_images", args.clone());
    assert_eq!(saved["images"][0]["mime"], "image/gif");
    assert_eq!(saved["images"][1]["mime"], "image/png");
    assert!(!saved.to_string().contains("output.PNG"));
    fs::remove_file(cwd.join("current.gif")).unwrap();
    assert_eq!(call(&mut host, &actor, "return", "mx_images", args), saved);

    let mut state = host.store.state().clone();
    let rows = host
        .show_output_files(
            &mut state,
            &actor,
            &[
                outside,
                cwd.join("redirect/outside.png"),
                cwd.join("charts/output.PNG"),
            ],
        )
        .unwrap();
    assert_eq!(rows.len(), 1);
    assert_eq!(rows[0], displayed(&host, &actor)[1]);
    state.chat(&actor).unwrap().assigned_permission = Some(FileAccess::ReadOnly);
    assert!(
        host.show_output_files(&mut state, &actor, &["charts/output.PNG".into()])
            .is_err()
    );
    assert!(OutputDirectory::pin(&cwd, &state.chats[MAIN]).is_none());
    fs::rename(&cwd, cwd.with_extension("moved")).unwrap();
    host.scratch(&actor).unwrap();
    fs::write(cwd.join("new.png"), &png).unwrap();
    assert!(
        host.call(
            &actor,
            "replaced",
            "mx_images",
            json!({"action":"show","images":[{"path":"new.png"}]})
        )
        .is_err()
    );
}

#[test]
fn image_paths_use_the_allocated_worktree_without_reading_the_source() {
    let (tmp, mut host, main) = fixture();
    let project = reports::project(&tmp, &mut host, "source");
    call(
        &mut host,
        &main,
        "assign",
        "mx_delegate",
        json!({"items":[{
            "id":"charts","name":"Charts","role":"implementer","project_id":project,"text":"Produce a plot"
        }]}),
    );
    let child = host.store.state().tree.children(&main).unwrap().remove(0);
    let worker = start(&mut host, child);
    let mut state = host.store.state().clone();
    state.chat(&worker).unwrap().assigned_permission = Some(FileAccess::WorkspaceEdit);
    host.store.commit(state).unwrap();
    let cwd = pin(&mut host, &worker);
    let source = tmp.path().join("source");
    assert_ne!(source, cwd);
    fs::write(source.join("source.png"), STANDARD.decode(PNG).unwrap()).unwrap();
    fs::write(cwd.join("plot.png"), STANDARD.decode(PNG).unwrap()).unwrap();
    assert!(
        host.call(
            &worker,
            "source",
            "mx_images",
            json!({"action":"show","images":[{"path":"source.png"}]})
        )
        .is_err()
    );
    let show = json!({"action":"show","images":[{"path":"plot.png"}]});
    assert_eq!(
        call(&mut host, &worker, "plot", "mx_images", show)["status"],
        "shown"
    );
    assert_eq!(displayed(&host, &worker).len(), 1);
    assert!(displayed(&host, &main).is_empty());
}

#[test]
fn image_sharing_requires_current_parent_acceptance_and_a_second_deliberate_selection() {
    let (_tmp, mut host, main) = fixture();
    call(
        &mut host,
        &main,
        "delegate",
        "mx_delegate",
        json!({"items":[{
            "id":"results","name":"Results","role":"researcher","text":"Capture two views"
        }]}),
    );
    let child = host.store.state().tree.children(&main).unwrap().remove(0);
    let worker = start(&mut host, child);
    let originals = capture(&mut host, &worker);
    let list = json!({"action":"list"});
    let worker_id =
        &call(&mut host, &worker, "captures", "mx_images", list.clone())["images"][1]["id"];
    let show = json!({"action":"show","images":[{"id":worker_id}]});
    call(&mut host, &worker, "selected", "mx_images", show.clone());
    assert!(
        host.call(&main, "foreign", "mx_images", show.clone())
            .is_err()
    );
    assert_eq!(
        call(&mut host, &main, "before", "mx_images", list.clone())["images"],
        json!([])
    );

    // The child's result arrives after the parent has ended its launch turn.
    let idle = settle(&mut host, &main);
    let evidence = call(
        &mut host,
        &worker,
        "proof",
        "mx_record_evidence",
        json!({"summary":"One requested view","artifact":"Selected the final view."}),
    );
    call(
        &mut host,
        &worker,
        "done",
        "mx_report_status",
        json!({"status":"done","text":"Captured","evidence_id":evidence["evidence_id"]}),
    );
    let mut state = host.store.state().clone();
    // The synthetic exit helper appends the submission marker at exit.
    for row in &mut state.chat(&worker).unwrap().agent.messages {
        if row.role == "assistant" {
            row.status = "completed".into();
        }
    }
    state.fixture_exit(&worker, Outcome::Completed, true, true);
    host.store.commit(state).unwrap();
    let parent = start(&mut host, idle);
    assert_eq!(
        call(&mut host, &parent, "settled", "mx_images", list.clone())["images"],
        json!([])
    );
    let token = binding(&mut host, &parent, "inspect", "results");
    let receipt = call(
        &mut host,
        &parent,
        "accept",
        "mx_deliver",
        json!({"binding":token,"text":"Verified"}),
    );
    assert_eq!(receipt["image_count"], 1);
    let images = call(&mut host, &parent, "available", "mx_images", list.clone());
    assert_eq!(images["images"].as_array().unwrap().len(), 1);
    assert_eq!(images["images"][0]["from_task"], "results");
    let id = &images["images"][0]["id"];
    assert_ne!(id, worker_id);
    assert!(host.call(&parent, "worker-id", "mx_images", show).is_err());
    assert!(displayed(&host, &parent).is_empty());
    call(
        &mut host,
        &parent,
        "publish",
        "mx_images",
        json!({"action":"show","images":[{"id":id}]}),
    );
    let shown = displayed(&host, &parent);
    assert_eq!(shown.len(), 1);
    assert_eq!(shown[0].sha256, originals[1].sha256);
    assert_ne!(shown[0].sha256, originals[0].sha256);
}

fn restore_old_thread(host: &mut Host, actor: &Target) {
    let mut state = host.store.state().clone();
    let chat = state.chat(actor).unwrap();
    assert_eq!(chat.tool_inventory(), tools::Inventory::Current);
    let mut saved = serde_json::to_value(&*chat).unwrap();
    assert_eq!(
        saved
            .as_object_mut()
            .unwrap()
            .remove("image_tool_advertised"),
        Some(json!(true))
    );
    *chat = serde_json::from_value(saved).unwrap();
    assert_eq!(chat.tool_inventory(), tools::Inventory::BeforeImages);
    chat.bind_ready_session(actor.session_id.clone().unwrap());
    assert_eq!(chat.tool_inventory(), tools::Inventory::BeforeImages);
    host.store.commit(state).unwrap();
}

#[test]
fn image_tool_for_saved_codex_threads_has_one_authorized_route() {
    let (_tmp, mut host, main) = fixture();
    call(
        &mut host,
        &main,
        "delegate",
        "mx_delegate",
        json!({"items":[{
            "id":"old","name":"Old","role":"researcher","text":"Show a view"
        }]}),
    );
    let child = host.store.state().tree.children(&main).unwrap().remove(0);
    let worker = start(&mut host, child);
    for actor in [&main, &worker] {
        restore_old_thread(&mut host, actor);
        let originals = capture(&mut host, actor);
        let inventory = host.store.state().chats[&actor.conversation_id].tool_inventory();
        let startup = tools::launch_for_inventory(
            &host.snapshot_for(&actor.conversation_id),
            actor,
            "Show a view",
            None,
            inventory,
        )
        .unwrap();
        assert!(startup.contains(r#""operation":"chat_images""#));
        assert!(!startup.contains("mx_images"));
        let inspect = call(&mut host, actor, "inspect", "mx_inspect", json!({}));
        assert!(
            inspect["actions"]
                .as_array()
                .unwrap()
                .contains(&json!("mx_application"))
        );
        assert!(
            !inspect["actions"]
                .as_array()
                .unwrap()
                .contains(&json!("mx_images"))
        );

        let list = json!({"action":"list"});
        assert!(
            host.call(actor, "direct", "mx_images", list.clone())
                .is_err()
        );
        let items = replay(&mut host, actor, "legacy", "mx_application", legacy(&list));
        assert_eq!(items["images"].as_array().unwrap().len(), 2);
        let show = json!({"action":"show","images":[{"id":items["images"][0]["id"]}]});
        assert!(
            host.call(actor, "direct-show", "mx_images", show.clone())
                .is_err()
        );
        assert!(
            host.call(
                actor,
                "bad",
                "mx_application",
                legacy(&json!({
                    "action":"show","images":[{"path":"../foreign.png"}]
                }))
            )
            .is_err()
        );
        assert!(displayed(&host, actor).is_empty());
        let shown = replay(&mut host, actor, "show", "mx_application", legacy(&show));
        assert_eq!(shown["status"], "shown");
        assert_eq!(displayed(&host, actor), originals[..1]);
    }
    // Revocation fences fresh actions and cached receipts. It cannot
    // make another operation available on the same provider thread.
    let mut state = host.store.state().clone();
    state.application = Default::default();
    host.store.commit(state).unwrap();
    let list = json!({"action":"list"});
    for key in ["legacy", "disabled"] {
        assert!(
            host.call(&worker, key, "mx_application", legacy(&list))
                .is_err()
        );
    }
    assert!(host.call(&worker, "other", "mx_images", list).is_err());
}

#[test]
fn image_tool_on_new_adapters_never_retains_the_old_codex_operation() {
    let (_tmp, mut host, actor) = fixture();
    restore_old_thread(&mut host, &actor);
    for adapter in ["claude", "cursor"] {
        let mut chat = host.store.state().chats[MAIN].clone();
        chat.agent.provider = adapter.into();
        assert_eq!(chat.tool_inventory(), tools::Inventory::Current);
        chat.bind_ready_session("sdk-session".into());
        assert_eq!(chat.tool_inventory(), tools::Inventory::Current);
    }
}
