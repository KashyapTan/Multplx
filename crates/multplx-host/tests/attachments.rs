use std::fs;
use std::os::unix::fs::{MetadataExt, PermissionsExt, symlink};
use std::path::{Path, PathBuf};

use multplx_host::attachments::{Attachments, base64};
use multplx_host::protocol::{Command, Request, Target, VERSION};
use multplx_host::queue::{Message, Mode, QueueCommand, QueueEffect, QueueState};
use multplx_host::store::{Domain, Home, Store, StoreError, private_directory};
use serde::{Deserialize, Serialize};

fn target() -> Target {
    Target {
        home_id: "home".into(),
        owner_id: "owner".into(),
        epoch: 1,
        conversation_id: "chat".into(),
        task_id: "task".into(),
        attempt_id: "attempt".into(),
        generation: 1,
        revision: 1,
        execution_id: "execution".into(),
        session_id: None,
        turn_id: None,
    }
}

fn fixture() -> (tempfile::TempDir, PathBuf) {
    // Bound Unix-domain socket test paths below the platform limit.
    let temp = tempfile::tempdir_in("/tmp").unwrap();
    let root = temp.path().canonicalize().unwrap().join("Workspace");
    private_directory(&root).unwrap();
    (temp, root)
}

fn stage(root: &Path, index: u32, data: &[u8]) -> PathBuf {
    let folder = root
        .parent()
        .unwrap()
        .join("Attachments")
        .join(format!("00000000-0000-4000-8000-{index:012X}"));
    private_directory(&folder).unwrap();
    let path = folder.join("Personal file.png");
    fs::write(&path, data).unwrap();
    fs::set_permissions(&path, fs::Permissions::from_mode(0o600)).unwrap();
    path
}

fn blob(root: &Path, id: &str) -> PathBuf {
    root.join("artifacts/attachments").join(id)
}

#[test]
fn image_and_file_bytes_survive_held_edits_restart_and_retry() {
    #[derive(Clone, Serialize, Deserialize)]
    struct State {
        root: String,
        files: Attachments,
        queue: QueueState,
    }
    impl Domain for State {
        fn homes(&self) -> Vec<Home> {
            vec![Home {
                id: self.root.clone(),
                parent: None,
                generation: 1,
            }]
        }
    }
    let (_temp, root) = fixture();
    let mut store = Store::open(&root, |lease| State {
        root: lease.root_id.clone(),
        files: Attachments::default(),
        queue: QueueState::new("chat"),
    })
    .unwrap();
    let mut recipient = target();
    recipient.home_id = store.lease().root_id.clone();
    recipient.owner_id = store.lease().owner_id.clone();
    let mut ids = vec![];
    let image = b"\x89PNG\r\n\x1a\nfixture";
    let text = b"private notes";
    let mut requests = vec![];
    for (i, bytes) in [image.as_slice(), text.as_slice()].into_iter().enumerate() {
        let path = stage(&root, i as u32, bytes);
        let req = Request {
            v: VERSION,
            id: format!("add{i}"),
            command: Command::AddAttachment {
                target: recipient.clone(),
                path: path.to_str().unwrap().into(),
            },
        };
        req.validate().unwrap();
        let mut next = store.state().clone();
        let id = next.files.add(&root, &recipient, &req.id, &path).unwrap();
        assert_eq!(id.len(), 36);
        assert!(id.starts_with("att_"));
        assert_eq!(
            fs::metadata(blob(&root, &id)).unwrap().mode() & 0o777,
            0o600
        );
        store
            .accept(&req.id, &req, next, "saved", "Attached")
            .unwrap();
        fs::remove_file(path).unwrap();
        ids.push(id);
        requests.push(req);
    }
    let mut next = store.state().clone();
    next.files.pin(&recipient, &ids[..1]).unwrap();
    next.queue
        .apply(
            "send",
            QueueCommand::Send {
                message: Message {
                    id: "send".into(),
                    text: String::new(),
                    attachments: ids[..1].to_vec(),
                },
                mode: Mode::Queue,
                expected_turn: None,
            },
        )
        .unwrap();
    next.queue
        .apply(
            "hold",
            QueueCommand::Hold {
                item_id: next.queue.items()[0].id.clone(),
            },
        )
        .unwrap();
    store.commit(next).unwrap();
    drop(store);

    let mut store = Store::<State>::open(&root, |_| panic!("must restore")).unwrap();
    store.state().files.collect(&root).unwrap();
    for (i, req) in requests.iter().enumerate() {
        assert!(store.lookup(&req.id, req).unwrap().is_some());
        assert_eq!(store.state().files.receipt(&req.id), Some(ids[i].clone()));
        assert!(matches!(
            store.lookup(&req.id, &requests[1 - i]),
            Err(StoreError::Conflict)
        ));
    }
    let mut next = store.state().clone();
    recipient.owner_id = store.lease().owner_id.clone();
    recipient.epoch = store.lease().epoch;
    recipient.execution_id = "fresh".into();
    recipient.session_id = Some("session".into());
    assert!(next.queue.release().unwrap().is_none());
    let held = next.queue.items().remove(0);
    assert!(held.held);
    assert_eq!(held.attachments, ids[..1]);
    assert!(next.files.remove(&recipient, &ids[0]).is_err());
    next.files.pin(&recipient, &ids).unwrap();
    next.queue
        .apply(
            "edit",
            QueueCommand::Edit {
                item_id: held.id,
                text: "read".into(),
                attachments: ids.clone(),
            },
        )
        .unwrap();
    let Some(QueueEffect::Start { message, .. }) = next.queue.release().unwrap() else {
        panic!("lost edit")
    };
    store.commit(next).unwrap();
    let files = store
        .state()
        .files
        .resolve(&root, &recipient, &message.attachments)
        .unwrap();
    assert_eq!(files[0].bytes, image);
    assert_eq!(files[0].mime, "image/png");
    assert_eq!(files[1].bytes, text);
    assert_eq!(files[1].mime, "text/plain");
    assert_eq!(files[1].name, "Personal file.png");
    let debug = format!("{files:?} {:?}", store.state().files);
    assert!(!debug.contains("Personal") && !debug.contains("private notes"));
    let state = serde_json::to_string(store.state()).unwrap();
    assert!(!state.contains(&root.parent().unwrap().display().to_string()));
    assert!(!state.contains("private notes"));
}

#[test]
fn no_access_across_recipients_or_through_raw_paths() {
    let (_temp, root) = fixture();
    let mut files = Attachments::default();
    let path = stage(&root, 1, b"private");
    let a = target();
    let id = files.add(&root, &a, "one", &path).unwrap();
    let ids = std::slice::from_ref(&id);
    assert!(files.resolve(&root, &a, ids).is_err());
    assert!(files.pin(&a, &[path.display().to_string()]).is_err());
    assert!(files.pin(&a, &[id.clone(), id.clone()]).is_err());
    for b in [
        Target {
            home_id: "other".into(),
            ..a.clone()
        },
        Target {
            conversation_id: "other".into(),
            ..a.clone()
        },
        Target {
            task_id: "other".into(),
            ..a.clone()
        },
        Target {
            attempt_id: "other".into(),
            ..a.clone()
        },
        Target {
            generation: 2,
            ..a.clone()
        },
    ] {
        assert!(files.add(&root, &b, "duplicate", &path).is_err());
        assert!(files.remove(&b, &id).is_err());
        assert!(files.pin(&b, ids).is_err());
        let mut pinned = files.clone();
        pinned.pin(&a, ids).unwrap();
        assert!(pinned.resolve(&root, &b, ids).is_err());
    }
    assert!(files.pin(&a, &[id.clone(), "not-a-handle".into()]).is_err());
    files.remove(&a, &id).unwrap();
    assert_eq!(files.receipt("one"), Some(id.clone()));
    assert!(files.add(&root, &a, "one", &path).is_err());
    assert!(files.pin(&a, ids).is_err());
    files.collect(&root).unwrap();
    assert!(!blob(&root, &id).exists());
}

#[test]
fn interrupted_transactions_never_publish_or_destroy_references() {
    let (_temp, root) = fixture();
    let mut published = Attachments::default();
    let a = target();
    let path = stage(&root, 1, b"data");
    let id = published.add(&root, &a, "one", &path).unwrap();
    let mut pending = published.clone();
    pending.remove(&a, &id).unwrap();
    let orphan = pending.add(&root, &a, "two", &path).unwrap();
    drop(pending);
    let unrelated = blob(&root, "unrelated");
    fs::write(&unrelated, b"keep").unwrap();
    published.collect(&root).unwrap();
    assert!(unrelated.exists());
    assert!(!blob(&root, &orphan).exists());
    assert!(published.receipt("two").is_none());
    let ids = std::slice::from_ref(&id);
    published.pin(&a, ids).unwrap();
    assert_eq!(published.resolve(&root, &a, ids).unwrap()[0].bytes, b"data");
    fs::write(blob(&root, &id), b"evil").unwrap();
    assert!(published.resolve(&root, &a, ids).is_err());
    fs::remove_file(blob(&root, &id)).unwrap();
    symlink(&path, blob(&root, &id)).unwrap();
    assert!(published.resolve(&root, &a, ids).is_err());
}

#[test]
fn only_private_regular_files_in_app_staging_can_be_imported() {
    let (_temp, root) = fixture();
    let mut files = Attachments::default();
    let selected = stage(&root, 1, b"private notes");
    let alias = selected.with_file_name("alias");
    let mut reject = |path: &Path| {
        let error = files.add(&root, &target(), "test", path).unwrap_err();
        assert!(!error.contains("Personal"));
        assert!(!error.contains("private notes"));
        assert!(!error.contains(&root.parent().unwrap().display().to_string()));
    };
    reject(&root);
    reject(Path::new("relative"));
    reject(
        &selected
            .parent()
            .unwrap()
            .join("../00000000-0000-4000-8000-000000000001/Personal file.png"),
    );
    reject(&selected.join("."));
    fs::create_dir(&alias).unwrap();
    reject(&alias);
    fs::remove_dir(&alias).unwrap();
    symlink(&selected, &alias).unwrap();
    reject(&alias);
    fs::remove_file(&alias).unwrap();
    fs::hard_link(&selected, &alias).unwrap();
    reject(&selected);
    fs::remove_file(&alias).unwrap();
    let _socket = std::os::unix::net::UnixListener::bind(&alias).unwrap();
    reject(&alias);
    let parent = selected.parent().unwrap();
    let second = parent.with_file_name("00000000-0000-4000-8000-000000000002");
    symlink(parent, &second).unwrap();
    reject(&second.join("Personal file.png"));
    fs::set_permissions(&selected, fs::Permissions::from_mode(0o644)).unwrap();
    reject(&selected);
    fs::set_permissions(&selected, fs::Permissions::from_mode(0o600)).unwrap();
    fs::set_permissions(parent, fs::Permissions::from_mode(0o755)).unwrap();
    reject(&selected);
    fs::set_permissions(parent, fs::Permissions::from_mode(0o700)).unwrap();
    let attachments = parent.parent().unwrap();
    let elsewhere = attachments.with_file_name("elsewhere");
    fs::rename(attachments, &elsewhere).unwrap();
    symlink(&elsewhere, attachments).unwrap();
    reject(&selected);
}

#[test]
fn file_count_individual_and_aggregate_limits_are_atomic() {
    let (_temp, root) = fixture();
    let mut files = Attachments::default();
    let a = target();
    let big = stage(&root, 1, &vec![1; 512 * 1024 + 1]);
    assert!(files.add(&root, &a, "big", &big).is_err());
    let exact = stage(&root, 1, &vec![1; 512 * 1024]);
    let first = files.add(&root, &a, "big", &exact).unwrap();
    let small = stage(&root, 2, b"x");
    let second = files.add(&root, &a, "small", &small).unwrap();
    assert!(files.pin(&a, &[first.clone(), second.clone()]).is_err());
    let mut ids = vec![second.clone()];
    for i in 3..=10 {
        ids.push(
            files
                .add(&root, &a, &format!("item{i}"), &stage(&root, i, b"x"))
                .unwrap(),
        );
    }
    assert!(files.pin(&a, &ids).is_err());
    files.remove(&a, &second).unwrap();
    files.pin(&a, &[first]).unwrap();
    files.pin(&a, &ids[1..]).unwrap();
}

#[test]
fn image_and_file_formats_use_content_and_standard_base64() {
    let (_temp, root) = fixture();
    let mut files = Attachments::default();
    let a = target();
    for (i, (data, mime)) in [
        (b"\xff\xd8\xff".as_slice(), "image/jpeg"),
        (b"GIF87a", "image/gif"),
        (b"GIF89a", "image/gif"),
        (b"RIFFabcdWEBP", "image/webp"),
        (b"%PDF-1.7", "application/pdf"),
        (b"\x00", "application/octet-stream"),
    ]
    .into_iter()
    .enumerate()
    {
        let ids = [files
            .add(&root, &a, &format!("add{i}"), &stage(&root, i as u32, data))
            .unwrap()];
        files.pin(&a, &ids).unwrap();
        assert_eq!(files.resolve(&root, &a, &ids).unwrap()[0].mime, mime);
    }
    for (input, encoded) in [
        (b"".as_slice(), ""),
        (b"f", "Zg=="),
        (b"fo", "Zm8="),
        (b"foo", "Zm9v"),
        (b"foobar", "Zm9vYmFy"),
        (b"\xff\xfe\xfd\xfc", "//79/A=="),
    ] {
        assert_eq!(base64(input), encoded);
    }
}

#[test]
fn destination_links_never_redirect_import_or_cleanup() {
    let (_temp, root) = fixture();
    let path = stage(&root, 1, b"selected");
    let outside = root.parent().unwrap().join("unrelated");
    private_directory(&outside).unwrap();
    let victim = outside.join("att_00000000000000000000000000000000");
    fs::write(&victim, b"untouched").unwrap();
    fs::set_permissions(&victim, fs::Permissions::from_mode(0o600)).unwrap();
    let mut files = Attachments::default();
    let artifacts = root.join("artifacts");
    symlink(&outside, &artifacts).unwrap();
    assert!(files.add(&root, &target(), "id", &path).is_err());
    fs::remove_file(&artifacts).unwrap();
    private_directory(&artifacts).unwrap();
    symlink(&outside, artifacts.join("attachments")).unwrap();
    assert!(files.add(&root, &target(), "id", &path).is_err());
    assert!(files.collect(&root).is_err());
    assert_eq!(fs::read(&victim).unwrap(), b"untouched");
    assert_eq!(fs::read_dir(outside).unwrap().count(), 1);
}
