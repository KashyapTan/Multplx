use super::*;
use crate::protocol::{PersonalText, Reply};
use std::{cell::Cell, fs, os::unix::fs::symlink};

fn workspace() -> (tempfile::TempDir, PathBuf) {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path().canonicalize().unwrap().join(".codex");
    fs::create_dir(&root).unwrap();
    fs::set_permissions(&root, fs::Permissions::from_mode(0o700)).unwrap();
    (tmp, root)
}

fn document(path: &Path) -> Document {
    Document::read(path, b"binding").unwrap()
}
fn rejected(path: &Path) {
    assert!(matches!(
        Document::read(path, b"binding"),
        Err(Issue::Unsafe)
    ));
}

#[test]
fn ordinary_text_only_with_byte_limit_and_no_debug_disclosure() {
    let (_tmp, root) = workspace();
    let path = root.join(NAME);
    let value = "é".repeat(LIMIT / 2);
    assert!(valid("first\r\n\tsecond"));
    assert!(valid(&value));
    fs::write(&path, &value).unwrap();
    assert_eq!(document(&root).text(), Some(value.as_str()));
    for bad in [
        format!("{value}x"),
        "\u{1b}".into(),
        "\0".into(),
        "\u{85}".into(),
    ] {
        assert!(!valid(&bad));
        fs::write(&path, bad).unwrap();
        rejected(&root);
    }
    fs::write(&path, [0xff]).unwrap();
    rejected(&root);
    let text = PersonalText("only in editor".into());
    let reply = Reply::Settings {
        id: "test".into(),
        value: serde_json::json!({"text":text}),
    };
    assert!(!format!("{reply:?} {text:?}").contains("only in editor"));
}

#[test]
fn links_aliases_overrides_special_files_and_unsafe_modes_are_never_loaded() {
    let (_tmp, root) = workspace();
    let path = root.join(NAME);
    let other = root.join("other");
    fs::write(&other, "private").unwrap();
    symlink(&other, &path).unwrap();
    rejected(&root);
    fs::remove_file(&path).unwrap();
    fs::hard_link(&other, &path).unwrap();
    rejected(&root);
    fs::remove_file(&path).unwrap();
    fs::create_dir(&path).unwrap();
    rejected(&root);
    fs::remove_dir(&path).unwrap();
    symlink("missing", root.join(OVERRIDE)).unwrap();
    rejected(&root);
    fs::remove_file(root.join(OVERRIDE)).unwrap();
    fs::write(&path, "original").unwrap();
    for mode in [0o666, 0o620, 0o700, 0o200, 0o4600] {
        fs::set_permissions(&path, fs::Permissions::from_mode(mode)).unwrap();
        rejected(&root);
    }
    fs::set_permissions(&path, fs::Permissions::from_mode(0o400)).unwrap();
    let readonly = document(&root);
    assert!(!readonly.editable);
    assert_eq!(readonly.save("new", || true), Err(Issue::Unsafe));
    let alias = root.with_file_name("alias");
    symlink(&root, &alias).unwrap();
    rejected(&alias);
    rejected(Path::new("relative"));
    fs::set_permissions(&path, fs::Permissions::from_mode(0o600)).unwrap();
    fs::set_permissions(&root, fs::Permissions::from_mode(0o500)).unwrap();
    assert!(!document(&root).editable);
    fs::set_permissions(&root, fs::Permissions::from_mode(0o770)).unwrap();
    rejected(&root);
    assert_eq!(fs::read_to_string(&other).unwrap(), "private");
}

#[test]
fn verified_path_requires_the_right_profile_and_consent() {
    let (_tmp, root) = workspace();
    let path = root.join(NAME);
    let mut c = Config {
        home: root.clone(),
        ..Config::default()
    };
    assert!(check_private(&c).is_ok());
    assert!(!reported(&c, &path));
    fs::write(&path, "personal").unwrap();
    assert!(check_private(&c).is_err());
    assert!(!reported(&c, &path));
    c.personal_instructions_approved = true;
    assert!(check_private(&c).is_ok());
    assert!(reported(&c, &path));
    assert!(!reported(&c, &root.join(OVERRIDE)));
    assert!(!reported(&c, &root.join(".").join(NAME)));
    let cli = root.with_file_name("selected");
    fs::create_dir(&cli).unwrap();
    fs::write(cli.join(NAME), "shared").unwrap();
    c.codex_home = Some(cli.clone());
    assert!(!reported(&c, &path));
    assert!(reported(&c, &cli.join(NAME)));
    fs::write(cli.join(OVERRIDE), "override").unwrap();
    assert!(!reported(&c, &cli.join(NAME)));
    assert!(reported(&c, &cli.join(OVERRIDE)));
}

#[test]
fn stale_binding_profile_and_file_never_win() {
    let (_tmp, root) = workspace();
    let path = root.join(NAME);
    let absent = document(&root);
    assert_ne!(
        absent.revision,
        Document::read(&root, b"new account").unwrap().revision
    );
    fs::write(&path, "arrived").unwrap();
    assert_eq!(absent.save("draft", || true), Err(Issue::Conflict));
    drop(absent);
    let earlier = document(&root);
    fs::write(&path, "different").unwrap();
    assert_eq!(earlier.save("mine", || true), Err(Issue::Conflict));
    drop(earlier);
    let moved = document(&root);
    let displaced = root.with_file_name("old");
    fs::rename(&root, &displaced).unwrap();
    fs::create_dir(&root).unwrap();
    fs::write(&path, "different").unwrap();
    assert_ne!(document(&root).revision, moved.revision);
    assert_eq!(moved.save("draft", || true), Err(Issue::Conflict));
    assert_eq!(fs::read_to_string(&path).unwrap(), "different");
    assert_eq!(
        fs::read_to_string(displaced.join(NAME)).unwrap(),
        "different"
    );
}

#[test]
fn preserves_permissions_checks_locks_and_cleans_up_failed_saves() {
    let (_tmp, root) = workspace();
    let path = root.join(NAME);
    document(&root).save("one", || true).unwrap();
    fs::set_permissions(&path, fs::Permissions::from_mode(0o640)).unwrap();
    let lock = directory(&root).unwrap();
    lock.try_lock().unwrap();
    assert_eq!(document(&root).save("two", || true), Err(Issue::Busy));
    lock.unlock().unwrap();
    drop(lock);
    // Hold a duplicate open just as a concurrently spawned child could.
    // A conflict must release the writer lock even before that child execs.
    let conflict = document(&root);
    let inherited = conflict.dir.try_clone().unwrap();
    let fresh = Cell::new(true);
    assert_eq!(
        conflict.save("two", || fresh.replace(false)),
        Err(Issue::Conflict)
    );
    assert_eq!(fs::read_to_string(&path).unwrap(), "one");
    assert_eq!(document(&root).save("two", || true), Err(Issue::Busy));
    drop(conflict);
    document(&root).save("two", || true).unwrap();
    drop(inherited);
    let current = document(&root);
    let revision = current.revision.clone();
    current.save("two", || true).unwrap();
    drop(current);
    assert_eq!(document(&root).revision, revision);
    assert_eq!(fs::metadata(&path).unwrap().mode() & 0o777, 0o640);
    assert_eq!(fs::read_dir(&root).unwrap().count(), 1);
}

#[test]
fn external_editor_winning_the_last_create_or_replace_race_keeps_its_file() {
    for existing in [true, false] {
        let (_tmp, root) = workspace();
        let path = root.join(NAME);
        if existing {
            fs::write(&path, "old").unwrap();
        }
        let first = Cell::new(true);
        let result = document(&root).save("ours", || {
            if !first.replace(false) {
                fs::write(&path, "external").unwrap();
            }
            true
        });
        assert_eq!(result, Err(Issue::Conflict));
        assert_eq!(fs::read_to_string(&path).unwrap(), "external");
        assert_eq!(fs::read_dir(&root).unwrap().count(), 1);
    }
}
