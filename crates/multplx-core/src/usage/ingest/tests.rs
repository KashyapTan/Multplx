use super::*;
use std::{fs, os::unix::fs::symlink};
use tempfile::tempdir;
use time::OffsetDateTime;

const ROW: &str = r#"{"type":"event_msg","timestamp":"2025-01-02T00:00:01Z","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":42,"output_tokens":1}}}}"#;

fn scan() -> Scan {
    Scan::new(
        "codex",
        2,
        OffsetDateTime::from_unix_timestamp(1735822000).unwrap(),
    )
}

fn pin(path: &Path) -> (PathBuf, u64, u64) {
    let m = fs::metadata(path).unwrap();
    (path.to_path_buf(), m.dev(), m.ino())
}

fn files() -> Files {
    Files {
        entries: 0,
        files: vec![],
        deadline: Instant::now() + Duration::from_secs(4),
        remaining: MAX_BYTES,
        raw: Cell::new(MAX_BYTES),
    }
}

#[test]
fn approved_homes_share_events_without_retaining_another_profiles_history() {
    let first = tempdir().unwrap();
    let second = tempdir().unwrap();
    fs::create_dir(first.path().join("sessions")).unwrap();
    fs::create_dir(second.path().join("archived_sessions")).unwrap();
    fs::write(first.path().join("sessions/a.jsonl"), ROW).unwrap();
    let archived = second.path().join("archived_sessions/b.jsonl.zst");
    let rows = format!("{ROW}\n{}", ROW.replace("42", "71"));
    fs::write(&archived, zstd::encode_all(rows.as_bytes(), 1).unwrap()).unwrap();

    let mut combined = scan();
    combined.read_homes(&[pin(first.path()), pin(second.path()), pin(first.path())]);
    assert!(!combined.partial);
    assert_eq!(combined.events.len(), 2);

    let mut single = scan();
    single.read_homes(&[pin(first.path())]);
    assert_eq!(single.events.len(), 1);
    fs::remove_file(archived).unwrap();
    let mut emptied = scan();
    emptied.read_homes(&[pin(second.path())]);
    assert!(emptied.events.is_empty());
    assert!(!emptied.partial);
}

#[test]
fn profile_replacement_parent_link_and_traversal_fail_closed() {
    let temp = tempdir().unwrap();
    let home = temp.path().join("profile");
    fs::create_dir(&home).unwrap();
    let stale = pin(&home);
    fs::rename(&home, temp.path().join("previous")).unwrap();
    fs::create_dir_all(home.join("sessions")).unwrap();
    fs::write(home.join("sessions/live.jsonl"), ROW).unwrap();
    let alias = temp.path().join("alias");
    symlink(temp.path(), &alias).unwrap();
    for root in [
        stale,
        pin(&alias.join("profile")),
        pin(&home.join("../profile")),
    ] {
        let mut denied = scan();
        denied.read_homes(&[root]);
        assert!(denied.partial);
        assert!(denied.events.is_empty());
    }
}

#[test]
fn only_regular_owned_history_below_known_directories_is_read() {
    let temp = tempdir().unwrap();
    let home = temp.path().join("profile");
    let sessions = home.join("sessions");
    fs::create_dir_all(&sessions).unwrap();
    let outside = temp.path().join("outside.jsonl");
    fs::write(&outside, ROW).unwrap();
    fs::write(home.join("other.jsonl"), ROW).unwrap();
    fs::write(sessions.join("notes.txt"), ROW).unwrap();
    fs::hard_link(&outside, sessions.join("hard.jsonl")).unwrap();
    symlink(&outside, sessions.join("linked.jsonl")).unwrap();
    symlink(temp.path(), sessions.join("subdir")).unwrap();
    assert!(
        std::process::Command::new("mkfifo")
            .arg(sessions.join("pipe.jsonl"))
            .status()
            .unwrap()
            .success()
    );
    let mut denied = scan();
    denied.read_homes(&[pin(&home)]);
    assert!(denied.partial);
    assert!(denied.events.is_empty());
}

#[test]
fn reopens_only_the_enumerated_log_even_after_rename() {
    let temp = tempdir().unwrap();
    let dir = temp.path().join("sessions");
    fs::create_dir(&dir).unwrap();
    let file = dir.join("live.jsonl");
    fs::write(&file, ROW).unwrap();
    let root = Rc::new(Home::open(temp.path(), None).unwrap());
    let mut budget = files();
    scan().collect(&root, Path::new("sessions"), 0, &mut budget);
    let log = budget.files.pop().unwrap();
    assert!(log.open().is_ok());
    fs::rename(&file, dir.join("other.jsonl")).unwrap();
    fs::write(&file, ROW).unwrap();
    assert!(log.open().is_err());
    fs::rename(&dir, temp.path().join("renamed")).unwrap();
    symlink(temp.path().join("renamed"), &dir).unwrap();
    assert!(log.open().is_err());
}

#[test]
fn compressed_input_cannot_exhaust_raw_or_decoded_budget_silently() {
    let temp = tempdir().unwrap();
    let dir = temp.path().join("sessions");
    fs::create_dir(&dir).unwrap();
    let path = dir.join("live.jsonl.zst");
    fs::write(&path, zstd::encode_all(ROW.as_bytes(), 1).unwrap()).unwrap();
    let root = Rc::new(Home::open(temp.path(), None).unwrap());
    let mut budget = files();
    let mut read = scan();
    read.collect(&root, Path::new("sessions"), 0, &mut budget);
    let log = budget.files.pop().unwrap();
    budget.raw.set(3);
    assert!(read.log(&log, &mut budget).is_err());
    assert_eq!(budget.raw.get(), 0);
    assert!(read.events.is_empty());
    let mut budget = files();
    budget.remaining = 8;
    read.log(&log, &mut budget).unwrap();
    assert!(read.partial);
    assert_eq!(budget.remaining, 0);
    assert!(read.events.is_empty());
}

#[test]
fn selected_export_rejects_parent_links_and_hard_links() {
    let temp = tempdir().unwrap();
    let csv = temp.path().join("data.csv");
    fs::write(&csv, "Date,Input (w/ Cache Write),Input (w/o Cache Write),Cache Read,Output\n2025-01-02T10:00:00Z,0,1,2,3\n").unwrap();
    let alias = temp.path().join("alias");
    symlink(temp.path(), &alias).unwrap();
    let mut read = Scan::new("cursor", 2, scan().now);
    assert!(read.selected_cursor(&alias.join("data.csv")).is_err());
    assert!(read.selected_cursor(&csv).is_ok());
    fs::hard_link(&csv, temp.path().join("link.csv")).unwrap();
    assert!(read.selected_cursor(&csv).is_err());
}
