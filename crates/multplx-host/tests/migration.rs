//! No credentials, installer, legacy process or real home is accessed.
use multplx_domain::lifecycle::migration as prior;
use multplx_host::{
    migration::{control, inspect},
    protocol::SettingsAction::*,
    store::private_directory,
};
use serde_json::json;
use std::{
    fs,
    os::unix::fs::{PermissionsExt, symlink},
    path::{Path, PathBuf},
};

fn fixture() -> (tempfile::TempDir, PathBuf, PathBuf) {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let old = root.join("old");
    for folder in ["state", "data", "config"] {
        fs::create_dir_all(old.join(folder)).unwrap()
    }
    fs::write(old.join("state/task.meta"), "kind=scout\n").unwrap();
    fs::write(old.join("config/actor-harness"), "fixture\n").unwrap();
    // Generate the actual previous writer format, including its before records.
    let result = prior::apply(&old, "frozen", &Default::default()).unwrap();
    assert!(result.blockers.is_empty(), "{result:?}");
    let home = root.join("new");
    private_directory(&home).unwrap();
    (temp, home, old.join("state/.migration-backups/frozen"))
}

fn archive(home: &Path, backup: &Path) -> (String, PathBuf) {
    let report = inspect(backup).unwrap();
    assert!(report.can_import, "{report:?}");
    assert_eq!(report.tasks, 1);
    let digest = report.digest;
    let action = ImportLegacy {
        path: backup.display().to_string(),
        digest: digest.clone(),
    };
    for id in ["user-action", "user-action", "reconcile"] {
        assert_eq!(control(home, &action, id).unwrap()["status"], "archived");
    }
    let dest = home.join("artifacts/legacy").join(&digest);
    (digest, dest)
}

#[test]
fn prior_generation_is_preserved_and_withdrawal_never_reactivates_work() {
    let (_temp, home, backup) = fixture();
    let old = backup.ancestors().nth(3).unwrap();
    let original = fs::read(backup.join("manifest.json")).unwrap();
    let before = inspect(old).unwrap();
    assert!(!before.can_import);
    assert_eq!(before.tasks, 1);
    assert!(!home.join("artifacts").exists());
    let (digest, dest) = archive(&home, &backup);
    let copy = dest.join("manifest.json");
    assert_eq!(
        fs::metadata(&copy).unwrap().permissions().mode() & 0o777,
        0o600
    );
    assert_eq!(fs::read(&copy).unwrap(), original);
    assert_eq!(
        control(
            &home,
            &LegacyStatus {
                digest: digest.clone()
            },
            "read"
        )
        .unwrap()["status"],
        "archived"
    );
    for _ in 0..2 {
        assert_eq!(
            control(
                &home,
                &RollbackLegacy {
                    digest: digest.clone()
                },
                "undo"
            )
            .unwrap()["status"],
            "withdrawn"
        );
    }
    assert!(
        control(
            &home,
            &ImportLegacy {
                path: backup.display().to_string(),
                digest
            },
            "stale"
        )
        .is_err()
    );
    assert_eq!(before.digest, inspect(old).unwrap().digest);
    assert_eq!(fs::read(backup.join("manifest.json")).unwrap(), original);
    assert_eq!(fs::read(copy).unwrap(), original);
    assert!(!home.join("host.state").exists());
}

#[test]
fn changed_input_unsafe_links_and_contending_owner_cannot_publish() {
    let (temp, home, backup) = fixture();
    let manifest = backup.join("manifest.json");
    let report = inspect(&backup).unwrap();
    let op = ImportLegacy {
        path: report.path,
        digest: report.digest,
    };
    let guard = fs::File::open(&manifest).unwrap();
    guard.try_lock().unwrap();
    assert!(control(&home, &op, "locked").is_err());
    drop(guard);
    let bytes = fs::read(&manifest).unwrap();
    let alias = temp.path().join("alias");
    symlink(&backup, &alias).unwrap();
    assert!(!inspect(&alias).unwrap().can_import);
    let hardlink = home.join("hardlink");
    fs::hard_link(&manifest, &hardlink).unwrap();
    assert!(!inspect(&backup).unwrap().can_import);
    fs::remove_file(hardlink).unwrap();
    fs::rename(&manifest, home.join("saved")).unwrap();
    fs::write(&manifest, &bytes).unwrap();
    assert!(control(&home, &op, "replaced").is_err());
    fs::write(&manifest, b"{").unwrap();
    assert!(control(&home, &op, "malformed").is_err());
    assert!(!home.join("artifacts").exists());
    assert!(
        control(
            &home,
            &LegacyStatus {
                digest: "../".into()
            },
            "read"
        )
        .is_err()
    );
}

#[test]
fn interrupted_publication_rechecks_bytes_and_drift_blocks_rollback() {
    let (_temp, home, backup) = fixture();
    let (digest, dest) = archive(&home, &backup);
    let status = LegacyStatus {
        digest: digest.clone(),
    };
    let import = ImportLegacy {
        path: backup.display().to_string(),
        digest: digest.clone(),
    };
    fs::remove_file(dest.join("published")).unwrap();
    for name in [Some("manifest.json"), None] {
        if let Some(name) = name {
            fs::remove_file(dest.join(name)).unwrap()
        }
        assert_eq!(
            control(&home, &status, "check").unwrap()["status"],
            "incomplete"
        );
        assert_eq!(
            control(&home, &import, "retry").unwrap()["status"],
            "archived"
        );
        if name.is_some() {
            fs::remove_file(dest.join("published")).unwrap()
        }
    }
    fs::write(dest.join("manifest.json"), "altered").unwrap();
    assert!(control(&home, &status, "check").is_err());
    assert!(control(&home, &RollbackLegacy { digest }, "rollback").is_err());
    assert!(!dest.join("withdrawn").exists());
    assert_eq!(fs::read(dest.join("manifest.json")).unwrap(), b"altered");
}

#[test]
fn scans_last_child_and_never_drives_an_endpoint() {
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let root = base.join("root");
    fs::create_dir_all(root.join("data")).unwrap();
    fs::create_dir(root.join("state")).unwrap();
    let mut routes = String::new();
    for index in 0..70 {
        let id = format!("child-{index:03}");
        let child = base.join(&id);
        fs::create_dir_all(child.join("state")).unwrap();
        fs::write(child.join(".mx-agent-home"), &id).unwrap();
        fs::write(
            child.join("state/task.meta"),
            "kind=delivery\nwindow=do-not-drive\n",
        )
        .unwrap();
        routes.push_str(&format!(
            "- {id} - fixture (home: {}; role: implementer)\n",
            child.display()
        ));
    }
    fs::write(root.join("data/agents.md"), routes).unwrap();
    let first = inspect(&root).unwrap();
    assert_eq!(first.homes, 71);
    assert_eq!(first.tasks, 70);
    let last = base.join("child-069/state");
    fs::write(last.join("pending-send"), "held").unwrap();
    fs::write(last.join("approval.json"), "unanswered").unwrap();
    fs::write(last.join(".task-writer-version"), "99").unwrap();
    fs::write(last.join("bad.meta"), "broken").unwrap();
    symlink(&root, last.join("cycle")).unwrap();
    let second = inspect(&root).unwrap();
    assert_ne!(first.digest, second.digest);
    assert!(!second.can_import);
    for reason in [
        "pending-send",
        "approval.json",
        "Unsupported writer",
        "Malformed",
        "cycle",
    ] {
        assert!(
            second.blockers.iter().any(|s| s.contains(reason)),
            "{second:?}"
        );
    }
    assert_eq!(fs::read(last.join("pending-send")).unwrap(), b"held");
    assert_eq!(inspect(&root).unwrap().digest, second.digest);
}

#[test]
fn moved_home_and_borrowed_project_require_independent_reconciliation() {
    let (_temp, _, backup) = fixture();
    let old = backup.ancestors().nth(3).unwrap();
    let project = old.join("borrowed");
    fs::create_dir_all(project.join(".git")).unwrap();
    fs::write(project.join("dirty"), "unchanged").unwrap();
    let registry = json!({"schema_version":2,"projects":[{"project_id":"p","display_name":"same-name","aliases":[],"common_git_identity":"prior","publication":"local","checkouts":[{"checkout_id":"co","canonical_path":project,"checkout_identity":"old","common_git_dir":project.join(".git"),"ownership":"user-owned"}]}]});
    fs::write(
        old.join("data/projects.json"),
        serde_json::to_vec(&registry).unwrap(),
    )
    .unwrap();
    let manifest = backup.join("manifest.json");
    let mut saved: serde_json::Value =
        serde_json::from_slice(&fs::read(&manifest).unwrap()).unwrap();
    saved["home_identity"] = json!([123, 456]);
    fs::write(&manifest, serde_json::to_vec(&saved).unwrap()).unwrap();
    let result = inspect(old).unwrap();
    assert_eq!(result.projects, 1, "{result:?}");
    assert!(result.blockers.iter().any(|s| s.contains("Changed disk")));
    assert!(
        result
            .blockers
            .iter()
            .any(|s| s.contains("Checkout or disk changed"))
    );
    assert!(!inspect(&backup).unwrap().can_import);
    assert_eq!(fs::read(project.join("dirty")).unwrap(), b"unchanged");
}
