use super::*;
use crate::providers::registry::{location, tests::linked_package};
use std::{collections::BTreeMap, os::unix::fs::PermissionsExt};

fn executable(path: &Path, data: &[u8]) {
    fs::write(path, data).unwrap();
    fs::set_permissions(path, fs::Permissions::from_mode(0o700)).unwrap();
}

#[test]
fn receipt_permissions_stale_discovery_and_repeated_adoption() {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path().canonicalize().unwrap();
    let source = linked_package(&root.join("installation"));
    let base = location(&root.join("workspace"), "codex");
    private_directory(&base).unwrap();
    let adopt = |expected, replace, downgrade| {
        Installed::register(&base, "codex", &source, expected, replace, downgrade)
    };
    let initial = adopt(None, false, false).unwrap();
    let current = base.join("current.json");
    let receipt = || fs::read(&current).unwrap();
    let first = receipt();
    let original = inode(&current.metadata().unwrap());
    let repeated = adopt(None, false, false).unwrap();
    assert!(initial == repeated);
    assert_eq!(inode(&current.metadata().unwrap()), original);
    // The source exists but is not on the disposable test discovery path.
    for version in ["0.177.4", "0.174.0"] {
        assert!(matches!(
            adopt(Some((source.as_path(), version)), true, false),
            Err(Error::Stale)
        ));
        assert_eq!(receipt(), first);
    }

    // A previously selected, newer generation that has since disappeared.
    let mut prior = Pointer::read(&base).unwrap();
    prior.current.version = "0.179.0".into();
    prior.current.sha256 = "f".repeat(64);
    prior.publish(&base).unwrap();
    let retained = receipt();
    assert!(matches!(adopt(None, true, false), Err(Error::Policy)));
    assert_eq!(receipt(), retained);
    assert!(matches!(adopt(None, false, true), Err(Error::Resume)));
    assert_eq!(receipt(), retained);
    let selected = adopt(None, true, true).unwrap();
    selected.check().unwrap();
    assert_eq!(selected.pointer.previous, Some(prior.current));
    assert_eq!(selected.executable(), source);
}

#[test]
fn standalone_receipts_bind_the_digest_and_never_authorize_unsigned_code() {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path().canonicalize().unwrap();
    let base = location(&root.join("workspace"), "codex");
    private_directory(&base).unwrap();
    let source = root.join("codex");
    // A passive discovery hint, not an executable image.
    executable(
        &source,
        &[
            0xcf, 0xfa, 0xed, 0xfe, 0x0c, 0, 0, 1, 0, 0, 0, 0, 2, 0, 0, 0,
        ],
    );
    let package = Package::standalone_codex(&source).unwrap();
    let link = Link {
        alias: source.clone(),
        source: source.clone(),
        standalone: true,
    };
    assert!(link.scan(&package, true).is_ok());
    assert!(Installed::register(&base, "codex", &source, None, true, true).is_err());
    assert!(!base.join("current.json").exists());

    let mut receipt = Pointer {
        current: Selection {
            link: Some(link),
            directory: "native".into(),
            version: "0.179.0".into(),
            tree: Some(package.tree.clone()),
            sha256: package.sha256.clone(),
            package: [0; 2],
            profile: [0; 2],
        },
        previous: None,
    };
    receipt.publish(&base).unwrap();
    assert!(Installed::load(&base, "codex").is_err());
    receipt.current.tree = Some("0".repeat(64));
    receipt.publish(&base).unwrap();
    assert!(Installed::load(&base, "codex").is_err());
}

#[test]
fn script_changes_and_unexpected_files_invalidate_a_linked_cursor_runtime() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().canonicalize().unwrap();
    let (link, package) = cursor_fixture(&dir);
    assert_eq!(link.executable(&package), dir.join("node"));
    let verified = link.scan(&package, true).unwrap();
    assert_eq!(link.scan(&package, false).unwrap(), verified);
    fs::write(dir.join("index.js"), b"unverified script").unwrap();
    assert_ne!(link.scan(&package, false).unwrap(), verified);
    assert_eq!(link.check(&package, verified), Err(Error::CursorPackage));
    assert_eq!(link.scan(&package, true), Err(Error::CursorPackage));
    fs::write(dir.join("index.js"), b"index.js").unwrap();
    fs::write(dir.join("unknown.js"), b"extra").unwrap();
    assert_eq!(link.scan(&package, false), Err(Error::CursorPackage));
}

fn cursor_fixture(dir: &Path) -> (Link, Package) {
    let source = dir.join("cursor-agent");
    let link = Link {
        alias: source.clone(),
        source,
        standalone: false,
    };
    let mut package = Package::from(vendor::CURSOR);
    let mut files = BTreeMap::new();
    for name in package.files().lines() {
        let path = dir.join(name);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        executable(&path, name.as_bytes());
        files.insert(name.to_owned(), format!("{:x}", Sha256::digest(name)));
    }
    package.sha256 = files["node"].clone();
    package.tree = native::tree_digest(files);
    (link, package)
}

#[test]
fn claude_named_version_files_are_checked_in_place_before_execution() {
    let tmp = tempfile::tempdir().unwrap();
    let source = tmp.path().canonicalize().unwrap().join("2.1.353");
    executable(&source, b"inert");
    let link = Link {
        alias: source.clone(),
        source: source.clone(),
        standalone: false,
    };
    let mut package = Package::from(vendor::CLAUDE);
    package.sha256 = format!("{:x}", Sha256::digest(b"inert"));
    package.tree = native::tree_digest(BTreeMap::from([(
        "claude".to_owned(),
        package.sha256.clone(),
    )]));
    assert_eq!(link.executable(&package), source);
    assert!(link.scan(&package, true).is_ok());
    assert!(link.authenticate(&package).is_err());
    fs::set_permissions(&source, fs::Permissions::from_mode(0o777)).unwrap();
    assert!(link.scan(&package, false).is_err());
}

#[test]
fn cursor_workers_recheck_the_same_package_during_marker_churn_and_repair() {
    use std::os::unix::fs::symlink;
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path().canonicalize().unwrap();
    let dir = root.join("version");
    let (mut link, package) = cursor_fixture(&dir);
    link.alias = root.join("agent");
    symlink(&link.source, &link.alias).unwrap();
    let stamp = link.scan(&package, true).unwrap();
    let running = dir.join(".running");
    private_directory(&running).unwrap();
    fs::write(running.join("41"), b"node|").unwrap();
    fs::write(running.join("87"), b"cursor-agent|Wed Apr  2 11:22:33 2025").unwrap();
    assert_eq!(link.scan(&package, true).unwrap(), stamp);
    std::thread::scope(|scope| {
        scope.spawn(|| {
            for pid in 100..400 {
                let path = running.join(pid.to_string());
                fs::write(&path, []).unwrap();
                fs::write(&path, b"node|").unwrap();
                fs::write(&path, b"node|Mon Jun 15 01:02:03 2026").unwrap();
                fs::remove_file(path).unwrap();
            }
        });
        for _ in 0..2 {
            scope.spawn(|| {
                for _ in 0..4 {
                    link.check(&package, stamp).unwrap();
                }
            });
        }
    });
    fs::write(running.join("41"), b"code").unwrap();
    assert_eq!(link.check(&package, stamp), Err(Error::CursorRuntime));
    fs::remove_file(running.join("41")).unwrap();
    link.check(&package, stamp).unwrap();

    let nested = dir.join("nested/.running");
    fs::create_dir_all(&nested).unwrap();
    fs::write(nested.join("42"), []).unwrap();
    assert_eq!(link.check(&package, stamp), Err(Error::CursorPackage));
    fs::remove_file(nested.join("42")).unwrap();
    fs::remove_dir(nested).unwrap();
    fs::remove_dir(dir.join("nested")).unwrap();
    link.check(&package, stamp).unwrap();

    let dispatcher = root.join("agent-host");
    executable(&dispatcher, b"unrelated");
    fs::remove_file(&link.alias).unwrap();
    symlink(dispatcher, &link.alias).unwrap();
    assert_eq!(link.check(&package, stamp), Err(Error::CursorAlias));
    fs::remove_file(&link.alias).unwrap();
    symlink(&link.source, &link.alias).unwrap();
    link.check(&package, stamp).unwrap();

    for name in [
        "node",
        "cursor-agent",
        "cursor-agent-worker-sea",
        "index.js",
    ] {
        let path = dir.join(name);
        let before = link.scan(&package, true).unwrap();
        fs::write(&path, b"tamper").unwrap();
        assert_eq!(link.check(&package, before), Err(Error::CursorPackage));
        assert_eq!(link.scan(&package, true), Err(Error::CursorPackage));
        fs::write(path, name).unwrap();
    }
    let repaired = link.scan(&package, true).unwrap();
    fs::remove_file(running.join("87")).unwrap();
    fs::remove_dir(running).unwrap();
    link.check(&package, repaired).unwrap();
}
