use super::*;
use crate::protocol::UpdateAction;
use crate::upgrade::{Phase, Upgrades};
use serde_json::json;
use std::fs;
use std::os::unix::fs::symlink;
use std::process::{Command, Stdio};

fn install(dir: &Path, build: u64) -> PathBuf {
    let contents = dir.canonicalize().unwrap().join("Multplx.app/Contents");
    let mac = contents.join("MacOS");
    fs::create_dir_all(&mac).unwrap();
    fs::create_dir_all(contents.join("Resources")).unwrap();
    let file = mac.join("multplx-host");
    fs::write(&file, format!("host-{build}")).unwrap();
    fs::write(mac.join("Multplx"), format!("app-{build}")).unwrap();
    fs::write(mac.join("MultplxService"), b"service").unwrap();
    let manifest = json!({
        "identifier":"com.kashyaptan.multplx.tests","version":"1.2.3","channel":"testing","build":build,
        "protocolMin":1,"protocolMax":1,"schemaMin":1,"schemaMax":1,
        "files":{"MacOS/multplx-host":hash(&file,&mut BTreeMap::new()).unwrap(),
          "MacOS/MultplxService":hash(&mac.join("MultplxService"),&mut BTreeMap::new()).unwrap()}
    });
    fs::write(
        contents.join("Resources/RuntimeManifest.json"),
        manifest.to_string(),
    )
    .unwrap();
    file
}

#[test]
fn rejects_damaged_or_incompatible_bundle_and_moving_symlinks() {
    let dir = tempfile::tempdir().unwrap();
    let file = install(dir.path(), 4);
    let valid = Runtime(Image::read(&file));
    assert!(valid.observe().is_some());
    let mac = file.parent().unwrap();
    let manifest = mac.parent().unwrap().join("Resources/RuntimeManifest.json");
    let original: serde_json::Value =
        serde_json::from_slice(&fs::read(&manifest).unwrap()).unwrap();
    for (key, value) in [
        ("identifier", json!("alien")),
        ("build", json!(0)),
        ("schemaMax", json!(0)),
        ("protocolMin", json!(2)),
        ("channel", json!("release")),
    ] {
        let mut bad = original.clone();
        bad[key] = value;
        fs::write(&manifest, bad.to_string()).unwrap();
        assert!(Image::read(&file).is_none());
        assert!(valid.observe().is_none());
    }
    for name in ["multplx-host", "MultplxService", "Multplx"] {
        install(dir.path(), 4);
        let current = Runtime(Image::read(&file));
        let path = mac.join(name);
        fs::rename(&path, mac.join("other")).unwrap();
        symlink(mac.join("other"), &path).unwrap();
        assert!(current.observe().is_none());
        assert!(Image::read(&file).is_none());
        fs::remove_file(&path).unwrap();
    }
    install(dir.path(), 5);
    fs::write(&file, b"substitution").unwrap();
    assert!(Image::read(&file).is_none());
}

#[test]
fn exact_prior_exit_required_before_switch_even_after_image_disappears() {
    let dir = tempfile::tempdir().unwrap();
    let initial = Runtime(Image::read(&install(dir.path(), 3)));
    let mut record = Upgrades::default();
    record.inspect(initial.observe(), |_| None, &[]);
    // Wait on a pipe instead of a scheduling deadline. This controlled process
    // has no ability to perform model work or read the workspace.
    let mut old = Command::new("/bin/cat")
        .env_clear()
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .spawn()
        .unwrap();
    record.owner_pid = Some(old.id());
    let newer = Runtime(Image::read(&install(dir.path(), 4)));
    assert!(initial.observe().is_none());
    record.inspect(initial.observe(), |_| None, &[]);
    assert!(record.bundle_block().is_some());
    record.inspect(newer.observe(), |_| None, &[]);
    assert_eq!(record.components["runtime"].phase, Phase::Blocked);
    let stale = UpdateAction::Recover {
        approve_codex_hooks: false,
        component: "app".into(),
        expected: record.expected("app"),
    };
    assert!(record.apply(&stale, &[]).is_err());
    assert!(old.try_wait().unwrap().is_none());
    drop(old.stdin.take());
    assert!(old.wait().unwrap().success());
    for bad in [2, 3] {
        let path = install(dir.path(), bad);
        fs::write(path.parent().unwrap().join("Multplx"), "different build").unwrap();
        record.inspect(Runtime(Image::read(&path)).observe(), |_| None, &[]);
        assert_eq!(record.components["app"].phase, Phase::Blocked);
    }
    let newer = Runtime(Image::read(&install(dir.path(), 4)));
    record.inspect(newer.observe(), |_| None, &[]);
    assert!(record.apply(&stale, &[]).is_err());
    let approve = UpdateAction::Recover {
        approve_codex_hooks: false,
        component: "runtime".into(),
        expected: record.expected("runtime"),
    };
    record.apply(&approve, &[]).unwrap();
    assert!(record.apply(&approve, &[]).is_err());
    assert!(record.bundle_block().is_none());
    assert!(!record.inspect(newer.observe(), |_| None, &[]));
    for id in ["app", "runtime"] {
        assert_eq!(
            record.components[id].previous.as_ref().unwrap().version,
            "1.2.3 (3)"
        );
        assert_eq!(
            record.components[id].active.as_ref().unwrap().version,
            "1.2.3 (4)"
        );
    }
}
