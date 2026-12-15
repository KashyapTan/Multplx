//! Integration checks against the normal library, outside unit-test pins.
use multplx_host::providers::Registry;
use std::fs;
use std::os::unix::fs::{PermissionsExt, symlink};
use tempfile::tempdir;

#[test]
fn no_mutable_manifest_or_ambient_program_can_authorize_a_provider() {
    let temp = tempdir().unwrap();
    let root = temp.path().join("root");
    fs::create_dir(&root).unwrap();
    fs::set_permissions(&root, fs::Permissions::from_mode(0o700)).unwrap();
    let executable = temp.path().join("codex");
    fs::write(&executable, b"inert test data").unwrap();
    fs::set_permissions(&executable, fs::Permissions::from_mode(0o700)).unwrap();
    let registry = Registry::load(&root);
    assert_eq!(registry.info().len(), 3);
    assert_eq!(fs::read_dir(&root).unwrap().count(), 0);
    for id in ["codex", "claude", "cursor", "..", "/tmp", "pi"] {
        assert!(registry.adopt(id, &executable).is_err());
        assert!(registry.installation(id).is_none());
    }
    let root = temp.path().join("second-root");
    fs::create_dir(&root).unwrap();
    fs::set_permissions(&root, fs::Permissions::from_mode(0o700)).unwrap();
    let outside = temp.path().join("outside");
    fs::create_dir(&outside).unwrap();
    symlink(&outside, root.join("artifacts")).unwrap();
    assert!(Registry::load(&root).installation("codex").is_none());
    assert_eq!(fs::read_dir(&outside).unwrap().count(), 0);
    assert!(
        Registry::default()
            .info()
            .iter()
            .all(|s| s.state == "unavailable")
    );
}

#[cfg(all(feature = "host-fixtures", debug_assertions))]
#[test]
#[ignore = "Requires all three MULTPLX_TEST_*_SHA256 compile-time pins for 'controlled peer bytes'"]
fn fixture_peers_use_their_own_versions_and_profiles() {
    let temp = tempdir().unwrap();
    let root = temp.path().join("root");
    fs::create_dir(&root).unwrap();
    fs::set_permissions(&root, fs::Permissions::from_mode(0o700)).unwrap();
    let executable = temp.path().join("peer");
    fs::write(&executable, b"controlled peer bytes").unwrap();
    let registry = Registry::load(&root);
    let releases = [
        ("codex", "0.174.0"),
        ("claude", "2.1.332"),
        ("cursor", "2.0.0"),
    ];
    for (id, _) in releases {
        registry.adopt(id, &executable).unwrap();
    }
    let loaded = Registry::load(&root);
    for (id, version) in releases {
        let release = loaded.installation(id).unwrap();
        assert_eq!(release.origin, "controlled-peer");
        assert_eq!(release.version, version);
        assert_eq!(release.sha256, registry.digest(id).unwrap());
        let base = root
            .canonicalize()
            .unwrap()
            .join("artifacts/providers")
            .join(id);
        assert!(release.path.starts_with(&base));
        assert!(base.join("profile").is_dir());
    }
}

#[test]
fn detection_is_main_only_and_selected_versions_are_explicit() {
    use multplx_host::protocol::{Command, Request};
    use serde_json::json;

    let target = json!({
        "home_id":"root","owner_id":"owner","epoch":1,"conversation_id":"main","task_id":"main",
        "attempt_id":"first","generation":1,"revision":1,"execution_id":"active","session_id":null,"turn_id":null
    });
    let mut inspect = json!({
        "v":1,"id":"inspect","op":"settings","target":target,
        "action":{"kind":"detect_provider","provider":"codex"}
    });
    let parsed = Request::decode(inspect.to_string().as_bytes()).unwrap();
    assert!(matches!(parsed.command,Command::Settings{action,..} if action.is_read()));
    inspect["target"]["task_id"] = json!("other");
    assert!(Request::decode(inspect.to_string().as_bytes()).is_err());

    let mut selected = json!({
        "v":1,"id":"select","op":"adopt_provider","target":target,
        "path":"/fixture/bin/codex","provider":"codex","expected_version":"0.174.0"
    });
    let parsed = Request::decode(selected.to_string().as_bytes()).unwrap();
    assert_eq!(serde_json::to_value(parsed).unwrap(), selected);
    selected["expected_version"] = json!("");
    assert!(Request::decode(selected.to_string().as_bytes()).is_err());
}
