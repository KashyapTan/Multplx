use std::fs;
use std::os::unix::fs::{MetadataExt, PermissionsExt, symlink};
use std::path::PathBuf;
use std::process::Command;
use std::sync::{Arc, Barrier};

use super::*;
use serde_json::json;

#[derive(Clone, Serialize, Deserialize)]
struct State {
    homes: Vec<Home>,
    pending: Option<String>,
}

impl Domain for State {
    fn homes(&self) -> Vec<Home> {
        self.homes.clone()
    }
}

fn open(path: &Path) -> Result<Store<State>> {
    Store::open(path, |lease| State {
        homes: vec![Home {
            id: lease.root_id.clone(),
            parent: None,
            generation: 1,
        }],
        pending: None,
    })
}

fn child(id: &str, parent: &str) -> Home {
    Home {
        id: id.into(),
        parent: Some(parent.into()),
        generation: 1,
    }
}

fn fixture() -> (tempfile::TempDir, PathBuf) {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("private");
    (dir, path)
}

fn locks(path: &Path) -> Vec<PathBuf> {
    fs::read_dir(path)
        .unwrap()
        .map(|entry| entry.unwrap().path())
        .filter(|p| {
            p.file_name()
                .unwrap()
                .to_string_lossy()
                .starts_with(".writer-")
        })
        .collect()
}

#[test]
fn receipt_and_pending_intent_survive_reconnect_and_restart() {
    let (_dir, path) = fixture();
    let mut store = open(&path).unwrap();
    let lease = store.lease().clone();
    let first = store.home_lease(&lease.root_id).unwrap().clone();
    let request = json!({"target":{"id":"a","generation":1},"text":"hi"});
    let reordered = json!({"text":"hi","target":{"generation":1,"id":"a"}});
    let mut next = store.state().clone();
    next.pending = Some("reservation".into());
    assert!(store.lookup("r", &request).unwrap().is_none());
    let got = store
        .accept("r", &request, next, "saved", "pending")
        .unwrap();
    assert_eq!(got.cursor, 1);
    assert_eq!(store.commit(store.state().clone()).unwrap(), 2);
    assert_eq!(store.replay(&lease.owner_id, 0).unwrap(), Some(vec![1, 2]));
    assert_eq!(store.replay(&lease.owner_id, 2).unwrap(), Some(vec![]));
    assert!(store.replay(&lease.owner_id, 3).unwrap().is_none());
    assert_eq!(store.home_lease(&lease.root_id), Some(&first));
    drop(store);

    let mut store = open(&path).unwrap();
    assert_eq!(lease.root_id, store.lease().root_id);
    assert_ne!(lease.owner_id, store.lease().owner_id);
    assert_eq!(lease.epoch + 1, store.lease().epoch);
    assert_ne!(store.home_lease(&lease.root_id).unwrap().token, first.token);
    assert!(store.replay(&lease.owner_id, 2).unwrap().is_none());
    assert!(store.replay(&store.lease().owner_id, 1).unwrap().is_none());
    let mut unrelated = store.state().clone();
    unrelated.pending = None;
    assert_eq!(
        store
            .accept("r", &reordered, unrelated, "done", "")
            .unwrap(),
        got
    );
    assert_eq!(store.state().pending.as_deref(), Some("reservation"));
    assert_eq!(store.cursor(), 2);
    assert!(matches!(
        store.lookup("r", &json!({"target":"b"})),
        Err(StoreError::Conflict)
    ));
    assert!(matches!(
        store.lookup("", &request),
        Err(StoreError::Conflict)
    ));
}

#[test]
fn root_and_children_are_fenced_together() {
    let (_dir, path) = fixture();
    let mut store = open(&path).unwrap();
    let mut state = store.state().clone();
    let root = &store.lease().root_id.clone();
    state
        .homes
        .extend([child("a", root), child("b", "a"), child("c", root)]);
    store.commit(state.clone()).unwrap();
    assert_eq!(locks(&path).len(), 4);
    let b = store.home_lease("b").unwrap().token.clone();
    assert_ne!(b, store.home_lease("a").unwrap().token);
    for (idx, parent) in [(1, "b"), (2, "missing"), (2, "c")] {
        let mut invalid = state.clone();
        invalid.homes[idx].parent = Some(parent.into());
        assert!(matches!(store.commit(invalid), Err(StoreError::Assignment)));
    }
    let mut deleted = state.clone();
    deleted.homes.pop();
    assert!(store.commit(deleted).is_err());
    let mut duplicate = state.clone();
    duplicate.homes.push(child("b", "a"));
    assert!(store.commit(duplicate).is_err());
    state.homes[2].generation = 2;
    state.homes[2].parent = Some("c".into());
    store.commit(state.clone()).unwrap();
    assert_ne!(b, store.home_lease("b").unwrap().token);
    state.homes[2].generation = 1;
    assert!(store.commit(state).is_err());
    assert_eq!(store.cursor(), 2);
    drop(store);
    let held = File::open(locks(&path).first().unwrap()).unwrap();
    held.try_lock().unwrap();
    assert!(matches!(open(&path), Err(StoreError::Busy)));
    held.unlock().unwrap();
    drop(held);
    assert_eq!(
        open(&path)
            .unwrap()
            .home_lease("b")
            .unwrap()
            .home
            .generation,
        2
    );
}

#[test]
fn racers_converge_and_child_exec_does_not_hold_lock() {
    let (_dir, path) = fixture();
    let barrier = Arc::new(Barrier::new(8));
    let results: Vec<_> = std::thread::scope(|scope| {
        let handles: Vec<_> = (0..8)
            .map(|_| {
                scope.spawn(|| {
                    barrier.wait();
                    open(&path)
                })
            })
            .collect();
        handles.into_iter().map(|h| h.join().unwrap()).collect()
    });
    assert_eq!(results.iter().filter(|s| s.is_ok()).count(), 1);
    assert_eq!(
        results
            .iter()
            .filter(|s| matches!(s, Err(StoreError::Busy)))
            .count(),
        7
    );
    let mut child = Command::new("/bin/cat")
        .stdin(std::process::Stdio::piped())
        .spawn()
        .unwrap();
    drop(results);
    let reopened = open(&path);
    assert!(child.try_wait().unwrap().is_none());
    drop(child.stdin.take());
    assert!(child.wait().unwrap().success());
    assert_eq!(reopened.unwrap().lease().epoch, 2);
}

#[test]
fn stopped_writer_does_not_retain_a_lock_or_invent_a_commit() {
    if let Ok(point) = std::env::var("MX_STORE_FIXTURE_BOUNDARY") {
        let path = std::env::current_dir().unwrap().join("private");
        assert!(path.parent().unwrap().join("store-fixture").is_file());
        if point == "compete" {
            assert!(matches!(open(&path), Err(StoreError::Busy)));
            std::process::exit(73);
        }
        let mut store = open(&path).unwrap();
        store.disk.boundary = |at| {
            if at == std::env::var("MX_STORE_FIXTURE_BOUNDARY").unwrap() {
                std::process::exit(74);
            }
            Ok(())
        };
        let mut state = store.state().clone();
        state.homes.push(child("enroll", &store.lease().root_id));
        state.pending = Some("send-1".into());
        store
            .accept("id", &"send", state, "saved", "queued")
            .unwrap();
        panic!("fault not reached {point}");
    }
    for point in ["compete", "header", "flush", "locks", "rename", "sync"] {
        let (dir, path) = fixture();
        fs::write(dir.path().join("store-fixture"), []).unwrap();
        let owner = (point == "compete").then(|| open(&path).unwrap());
        let status = Command::new(std::env::current_exe().unwrap())
            .args([
                "--exact",
                "store::tests::stopped_writer_does_not_retain_a_lock_or_invent_a_commit",
            ])
            .current_dir(dir.path())
            .env("MX_STORE_FIXTURE_BOUNDARY", point)
            .status()
            .unwrap();
        if let Some(owner) = owner {
            assert_eq!(status.code(), Some(73));
            owner.verify().unwrap();
            continue;
        }
        assert_eq!(status.code(), Some(74));
        let store = open(&path).unwrap();
        let published = matches!(point, "rename" | "sync");
        assert_eq!(store.cursor(), u64::from(published));
        assert_eq!(store.lookup("id", &"send").unwrap().is_some(), published);
        assert_eq!(store.state().pending.is_some(), published);
        assert_eq!(store.home_lease("enroll").is_some(), published);
        assert_eq!(locks(&path).len(), 1 + usize::from(published));
        assert!(!path.join(".host.next").exists());
    }
}

#[test]
fn lost_commit_confirmation_fences_subsequent_effects() {
    let (_dir, path) = fixture();
    let mut store = open(&path).unwrap();
    store.disk.boundary = |at| {
        if at == "rename" {
            Err(io::Error::other("injected failure").into())
        } else {
            Ok(())
        }
    };
    assert!(store.commit(store.state().clone()).is_err());
    assert!(matches!(store.verify(), Err(StoreError::Fenced)));
    assert!(store.lookup("id", &"send").is_err());
    drop(store);
    assert_eq!(open(&path).unwrap().cursor(), 1);
}

#[test]
fn directories_are_private_and_legacy_and_symlink_aliases_rejected() {
    let (dir, path) = fixture();
    assert!(private_directory(Path::new("relative")).is_err());
    assert!(private_directory(&path.join("../different")).is_err());
    let store = open(&path).unwrap();
    assert_eq!(path.metadata().unwrap().mode() & 0o777, 0o700);
    for file in fs::read_dir(&path).unwrap() {
        assert_eq!(file.unwrap().metadata().unwrap().mode() & 0o777, 0o600);
    }
    private_directory(&path.join("artifacts/providers")).unwrap();
    store.verify().unwrap();
    drop(store);
    let alias = dir.path().join("alias");
    symlink(&path, &alias).unwrap();
    assert!(open(&alias).is_err());
    assert!(private_directory(&alias.join("nested")).is_err());
    assert!(!path.join("nested").exists());
    fs::set_permissions(&path, fs::Permissions::from_mode(0o755)).unwrap();
    assert!(matches!(open(&path), Err(StoreError::Unsafe)));
    let legacy = dir.path().join("legacy");
    private_directory(&legacy).unwrap();
    fs::create_dir(legacy.join("state")).unwrap();
    assert!(matches!(open(&legacy), Err(StoreError::Unsafe)));
    assert_eq!(fs::read_dir(legacy).unwrap().count(), 1);
}

#[test]
fn missing_or_replaced_owner_record_never_initializes_or_overwrites() {
    for mode in [
        "delete", "lock", "hardlink", "readonly", "replace", "symlink", "rename", "tamper",
    ] {
        let (dir, path) = fixture();
        let mut store = open(&path).unwrap();
        let state = path.join("host.state");
        let original = fs::read(&state).unwrap();
        let other = dir.path().join("retained");
        match mode {
            "delete" => fs::remove_file(&state).unwrap(),
            "lock" => fs::remove_file(&locks(&path)[0]).unwrap(),
            "hardlink" => fs::hard_link(&state, other).unwrap(),
            "readonly" => fs::set_permissions(&state, fs::Permissions::from_mode(0o400)).unwrap(),
            "replace" => {
                fs::rename(&state, &other).unwrap();
                fs::copy(&other, &state).unwrap();
                fs::write(&state, b"replacement").unwrap();
            }
            "symlink" => {
                fs::rename(&state, &other).unwrap();
                symlink(&other, &state).unwrap();
            }
            "rename" => {
                fs::rename(&path, &other).unwrap();
                assert!(open(&other).is_err());
            }
            "tamper" => {
                let mut changed = original.clone();
                changed[0] ^= 1;
                fs::write(&state, changed).unwrap();
            }
            _ => unreachable!(),
        }
        assert!(store.commit(store.state().clone()).is_err(), "{mode}");
        drop(store);
        if mode != "rename" {
            assert!(open(&path).is_err(), "{mode}");
        }
    }
}

#[test]
fn unrecognized_or_inconsistent_images_never_trigger_repair_or_init() {
    let (_dir, path) = fixture();
    drop(open(&path).unwrap());
    let file = path.join("host.state");
    let original = fs::read(&file).unwrap();
    let base: serde_json::Value = serde_json::from_slice(&original[64..]).unwrap();
    for (field, value) in [
        ("/schema", json!(SCHEMA + 1)),
        ("/wire", json!(VERSION + 1)),
        ("/pid", json!(0)),
        ("/lease/epoch", json!(0)),
        ("/state/homes/0/generation", json!(4)),
        ("/state/homes", json!([])),
        ("/homes", json!({})),
        (
            "/receipts",
            json!({"x":{"intent":"bad","receipt":{"cursor":9,"status":"saved","message":"queued"}}}),
        ),
    ] {
        let mut edited = base.clone();
        *edited.pointer_mut(field).unwrap() = value;
        let bytes = serde_json::to_vec(&edited).unwrap();
        let image = [digest(&bytes).into_bytes(), bytes].concat();
        fs::write(&file, &image).unwrap();
        let result = Store::<State>::open(&path, |_| panic!("unexpected initialization"));
        if matches!(field, "/wire" | "/schema") {
            assert!(matches!(result, Err(StoreError::Incompatible)));
        } else {
            assert!(result.is_err());
        }
        assert_eq!(fs::read(&file).unwrap(), image);
    }
}

// Model a child inheriting the open file descriptions before exec, including
// on the failure path where no completed Disk can be inspected.
thread_local! {
    static COPIES: std::cell::RefCell<Option<Vec<File>>> = const { std::cell::RefCell::new(None) };
}

pub(super) fn copy_lock(file: &File) {
    COPIES.with_borrow_mut(|copies| {
        if let Some(copies) = copies {
            copies.push(file.try_clone().unwrap());
        }
    });
}

fn open_with_copies(path: &Path) -> (Result<Store<State>>, Vec<File>) {
    COPIES.set(Some(Vec::new()));
    let result = open(path);
    (result, COPIES.take().unwrap())
}

#[test]
fn interrupted_enrollment_never_unlinks_unrelated_files() {
    let (_dir, path) = fixture();
    let mut store = open(&path).unwrap();
    store.disk.boundary = |at| {
        if at == "locks" {
            Err(io::Error::other("full disk").into())
        } else {
            Ok(())
        }
    };
    let mut state = store.state().clone();
    state.homes.push(child("new", &store.lease().root_id));
    assert!(store.commit(state).is_err());
    drop(store);
    let unrelated = path.join(".writer-unrelated");
    fs::write(&unrelated, "retained").unwrap();
    let (failed, copies) = open_with_copies(&path);
    assert!(matches!(failed, Err(StoreError::Corrupt)));
    assert_eq!(copies.len(), 2);
    assert_eq!(fs::read_to_string(&unrelated).unwrap(), "retained");
    assert!(path.join(".host.next").exists());
    fs::remove_file(unrelated).unwrap();
    assert_eq!(open(&path).unwrap().cursor(), 0);
    drop(copies);
    assert_eq!(locks(&path).len(), 1);
}

#[test]
fn pre_exec_descriptor_copies_cannot_extend_writer_lifetime() {
    let (_dir, path) = fixture();
    let (store, copies) = open_with_copies(&path);
    let store = store.unwrap();
    assert_eq!(copies.len(), 2);
    assert!(matches!(open(&path), Err(StoreError::Busy)));
    drop(store);
    let replacement = open(&path).unwrap();
    drop(copies);
    assert!(matches!(open(&path), Err(StoreError::Busy)));
    replacement.verify().unwrap();
}

#[test]
fn orphaned_provider_files_cannot_seed_a_new_workspace() {
    let (_dir, path) = fixture();
    private_directory(&path.join("artifacts/providers")).unwrap();
    assert!(matches!(open(&path), Err(StoreError::Corrupt)));
    assert!(!path.join("host.state").exists());
    assert!(locks(&path).is_empty());
}

#[test]
fn invalidation_replay_is_bounded_and_resets_on_a_gap() {
    let (_dir, path) = fixture();
    let mut store = open(&path).unwrap();
    let owner = store.lease().owner_id.clone();
    for _ in 0..=REPLAY_LIMIT {
        store.commit(store.state().clone()).unwrap();
    }
    assert!(store.replay(&owner, 0).unwrap().is_none());
    let events = store.replay(&owner, 1).unwrap().unwrap();
    assert_eq!(events.len() as u64, REPLAY_LIMIT);
    assert_eq!(events.last(), Some(&store.cursor()));
    assert!(store.replay("old owner", 1).unwrap().is_none());
}
