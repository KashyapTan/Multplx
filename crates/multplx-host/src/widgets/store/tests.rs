use super::*;
use std::{
    fs,
    os::unix::fs::{PermissionsExt, symlink},
    sync::{Arc, Barrier},
};
use tempfile::TempDir;

const ID: &str = "draw";
const OWNER: &str = "session-a";
const DB: &str = "artifacts/widgets/catalog.sqlite3";

fn home() -> TempDir {
    let dir = tempfile::tempdir().unwrap();
    fs::set_permissions(dir.path(), fs::Permissions::from_mode(0o700)).unwrap();
    dir
}

fn stage(rev: u64, permissions: &[&str]) -> Value {
    json!({
        "request_id":format!("edit-{rev}"),"expected_revision":rev,
        "manifest":{"id":ID,"name":"Draw","sdkVersion":1,"permissions":permissions,
            "surfaces":["widget","expanded","sidebar"]},
        "html":format!("<canvas>{rev}</canvas>"),"source":"export {}"
    })
}
fn op(op: &str, rev: u64, version: u64) -> Value {
    let mut action = json!({"id":ID,"op":op,"expected_revision":rev});
    if version != 0 {
        action["version"] = version.into()
    }
    action
}
fn signal(op: &str, version: u64, generation: u64) -> Value {
    json!({"id":ID,"op":op,"version":version,"expected_generation":generation})
}

fn ready(store: &mut WidgetStore, version: u64, generation: u64) {
    store
        .manage(signal("live_ready", version, generation))
        .unwrap();
}

fn install(store: &mut WidgetStore) {
    store.stage(OWNER, stage(0, &["storage"])).unwrap();
    store.manage(op("activate", 1, 1)).unwrap();
    ready(store, 1, 1);
}

#[test]
fn lazy_open_restart_and_atomic_preview_result() {
    let dir = home();
    assert!(WidgetStore::open_existing(dir.path()).unwrap().is_none());
    assert!(!dir.path().join("artifacts").exists());
    let mut store = WidgetStore::open(dir.path()).unwrap();
    assert_eq!(store.catalog().unwrap(), json!({"revision":0,"items":[]}));
    let proposal = store.stage(OWNER, stage(0, &["storage"])).unwrap();
    assert_eq!(proposal["state"], "staging");
    assert_eq!(proposal["placements"], json!(["widget"]));
    assert_eq!(proposal["generation"], 0);
    assert!(proposal.get("active").is_none());
    assert!(store.authorize(ID, 1, 0, "storage").is_err());
    assert!(store.preview_storage(ID, 1, 0).is_err());
    assert_eq!(
        store.preview_storage(ID, 1, 1).unwrap(),
        json!({"revision":0,"value":null})
    );
    drop(store);
    let mut store = WidgetStore::open_existing(dir.path()).unwrap().unwrap();
    assert_eq!(store.status_for(ID, OWNER).unwrap(), proposal);
    assert_eq!(proposal["provisional"], false);
    let live = store.manage(op("activate", 1, 1)).unwrap();
    assert_eq!(live["generation"], 1);
    assert_eq!(store.read(ID, 1).unwrap()["source"], "export {}");
    store.stage(OWNER, stage(2, &["storage"])).unwrap();
    assert!(store.authorize(ID, 1, 1, "storage").is_ok());
    assert!(store.authorize(ID, 2, 1, "storage").is_err());
    assert!(store.manage(op("activate", 3, 1)).is_err());
    let failure = store.manage(op("fail", 3, 2)).unwrap();
    assert_eq!(failure["state"], "failed");
    assert_eq!(failure["error"], "Preview failed.");
    assert_eq!(failure["active"], live["active"]);
    assert!(store.manage(op("activate", 3, 2)).is_err());
    assert!(store.manage(op("activate", 4, 2)).is_err());
    assert_eq!(store.revision().unwrap(), 4);
}

#[test]
fn automatic_grants_require_declared_capabilities_and_verified_live_code() {
    let dir = home();
    let mut store = WidgetStore::open(dir.path()).unwrap();
    let permissions = [
        "agent.draft",
        "window.open",
        "notifications.propose",
        "workspace.summary",
    ];
    let proposal = store.stage(OWNER, stage(0, &permissions)).unwrap();
    assert_eq!(proposal["state"], "staging");
    assert_eq!(proposal["grants"], json!([]));
    assert!(store.preview_storage(ID, 1, 1).is_ok());
    for retired in ["approve", "reject", "share"] {
        assert!(store.manage(op(retired, 1, 1)).is_err())
    }
    let active = store.manage(op("activate", 1, 1)).unwrap();
    assert_eq!(
        active["active"]["manifest"]["permissions"],
        active["grants"]
    );
    assert!(store.authorize(ID, 1, 1, "agent.draft").is_err());
    assert_eq!(store.status_for(ID, OWNER).unwrap()["provisional"], true);
    ready(&mut store, 1, 1);
    assert_eq!(store.status_for(ID, OWNER).unwrap()["provisional"], false);
    for permission in permissions {
        store.authorize(ID, 1, 1, permission).unwrap()
    }
    assert!(store.authorize(ID, 1, 1, "git.changes").is_err());

    let mut local = stage(2, &[]);
    local["manifest"]
        .as_object_mut()
        .unwrap()
        .remove("permissions");
    let update = store.stage("other", local).unwrap();
    assert_eq!(
        update["candidate"]["manifest"]["permissions"],
        json!(["storage"])
    );
    assert!(store.authorize(ID, 1, 1, "agent.draft").is_ok());
    let active = store.manage(op("activate", 3, 2)).unwrap();
    assert_eq!(active["grants"], json!(["storage"]));
    ready(&mut store, 2, 2);
    assert!(store.authorize(ID, 1, 1, "agent.draft").is_err());
    assert!(store.authorize(ID, 2, 2, "agent.draft").is_err());
    store
        .storage(
            ID,
            2,
            2,
            "storage.write",
            json!({"expected_revision":0,"value":"kept"}),
        )
        .unwrap();
}

#[test]
fn disabled_or_displaced_widget_cannot_retain_an_old_mount() {
    let dir = home();
    let mut store = WidgetStore::open(dir.path()).unwrap();
    install(&mut store);
    let mut place = op("place", 2, 0);
    place["placements"] = json!(["window"]);
    assert!(store.manage(place.clone()).is_err());
    place["placements"] = json!(["sidebar"]);
    store.manage(place).unwrap();
    assert!(store.authorize(ID, 1, 1, "storage").is_err());
    store.manage(op("disable", 3, 0)).unwrap();
    assert!(store.authorize(ID, 1, 3, "storage").is_err());
    let staged = store.stage(OWNER, stage(4, &["storage"])).unwrap();
    assert_eq!(staged["enabled"], false);
    assert!(store.preview_storage(ID, 2, 5).is_err());
    assert!(store.manage(op("activate", 5, 2)).is_err());
    assert!(store.manage(op("fail", 5, 2)).is_err());
    let resumed = store.manage(op("enable", 5, 0)).unwrap();
    assert_eq!(resumed["placements"], json!(["sidebar"]));
    assert!(store.preview_storage(ID, 2, 5).is_err());
    assert!(store.preview_storage(ID, 2, 6).is_ok());
    let item = store.manage(op("activate", 6, 2)).unwrap();
    ready(&mut store, 2, 5);
    assert_eq!(item["state"], "active");
    assert_eq!(item["generation"], 5);
    let error = json!({"op":"runtime_error","id":ID,"version":2,"expected_generation":5});
    assert!(store.manage(error.clone()).unwrap()["error"].is_string());
    assert_eq!(store.manage(error).unwrap()["revision"], 8);
    assert!(store.authorize(ID, 2, 5, "storage").is_ok());
    store.manage(op("disable", 8, 0)).unwrap();
    assert!(
        store
            .manage(json!({"op":"runtime_error","id":ID,"version":2,"expected_generation":5}))
            .is_err()
    );
}

#[test]
fn document_has_its_own_cas_and_rollback_needs_a_new_preview() {
    let dir = home();
    let mut store = WidgetStore::open(dir.path()).unwrap();
    install(&mut store);
    let write = json!({"expected_revision":0,"value":{"points":[1,2]}});
    let saved = store
        .storage(ID, 1, 1, "storage.write", write.clone())
        .unwrap();
    assert_eq!(saved["revision"], 1);
    assert!(store.storage(ID, 1, 1, "storage.write", write).is_err());
    assert!(
        store
            .storage(
                ID,
                1,
                1,
                "storage.write",
                json!({"expected_revision":1,"value":"a".repeat(96*1024)})
            )
            .is_err()
    );
    let nested = (0..33).fold(Value::Null, |v, _| json!([v]));
    assert!(
        store
            .storage(
                ID,
                1,
                1,
                "storage.write",
                json!({"expected_revision":1,"value":nested})
            )
            .is_err()
    );
    assert!(
        store
            .storage(ID, 1, 1, "storage.read", json!({"id":"other"}))
            .is_err()
    );
    assert_eq!(store.revision().unwrap(), 2);
    store.stage(OWNER, stage(2, &["storage"])).unwrap();
    assert_eq!(store.preview_storage(ID, 2, 3).unwrap(), saved);
    store.manage(op("activate", 3, 2)).unwrap();
    ready(&mut store, 2, 2);
    assert!(store.storage(ID, 1, 1, "storage.read", json!({})).is_err());
    for rev in 4..24 {
        store.stage(OWNER, stage(rev, &["storage"])).unwrap();
    }
    assert!(store.read(ID, 3).is_err());
    assert!(store.read(ID, 1).is_ok());
    assert!(store.manage(op("rollback", 24, 2)).is_err());
    let candidate = store.manage(op("rollback", 24, 1)).unwrap();
    assert_eq!(candidate["state"], "staging");
    assert_eq!(candidate["active"]["version"], 2);
    let rollback = store.manage(op("activate", 25, 1)).unwrap();
    assert_eq!(rollback["previous"], 2);
    drop(store);
    let mut store = WidgetStore::open(dir.path()).unwrap();
    assert_eq!(
        store.storage(ID, 1, 3, "storage.read", json!({})).unwrap(),
        saved
    );
    let count = |table: &str| {
        store
            .db
            .query_row(&format!("SELECT count(*) FROM {table}"), [], |r| {
                r.get::<_, u32>(0)
            })
            .unwrap()
    };
    assert_eq!(count("history"), 16);
    assert_eq!(count("releases"), 6);
    assert_eq!(store.manage(op("remove", 26, 0)).unwrap(), Value::Null);
    assert_eq!(store.catalog().unwrap()["items"], json!([]));
    assert!(store.read(ID, 1).is_err());
    assert!(store.stage(OWNER, stage(0, &["storage"])).is_err());
    assert!(store.manage(op("activate", 25, 1)).is_err());
    for table in ["history", "releases", "documents", "receipts"] {
        assert_eq!(
            store
                .db
                .query_row(&format!("SELECT count(*) FROM {table}"), [], |r| r
                    .get::<_, u32>(0))
                .unwrap(),
            0
        );
    }
}

#[test]
fn workspace_source_is_shared_but_receipts_and_documents_are_not() {
    let dir = home();
    let mut store = WidgetStore::open(dir.path()).unwrap();
    let mut initial = stage(0, &[]);
    let digest = "b".repeat(64);
    initial["request_digest"] = json!(digest);
    let accepted = store.stage(OWNER, initial.clone()).unwrap();
    assert!(store.read_for(ID, 1, "other").is_ok());
    let mut unshare = op("share", 1, 0);
    unshare["shared"] = json!(false);
    assert!(store.manage(unshare).is_err());
    store.manage(op("activate", 1, 1)).unwrap();
    ready(&mut store, 1, 1);
    store
        .storage(
            ID,
            1,
            1,
            "storage.write",
            json!({"expected_revision":0,"value":"private document"}),
        )
        .unwrap();
    drop(store);
    let mut store = WidgetStore::open(dir.path()).unwrap();
    for value in [
        store.catalog_for("other").unwrap(),
        store.status_for(ID, "other").unwrap(),
        store.read_for(ID, 1, "other").unwrap(),
    ] {
        assert!(value.to_string().contains(ID));
        assert!(!value.to_string().contains("private document"));
    }
    assert_eq!(
        store.catalog_for("other").unwrap()["items"]
            .as_array()
            .unwrap()
            .len(),
        1
    );
    assert_eq!(
        store.replay(OWNER, "edit-0", &digest).unwrap(),
        Some(accepted.clone())
    );
    assert!(store.replay("other", "edit-0", &digest).unwrap().is_none());
    let mut edit = stage(2, &[]);
    edit["request_id"] = json!("edit-0");
    store.stage("other", edit).unwrap();
    assert!(store.stage(OWNER, stage(2, &[])).is_err());
    assert_eq!(store.stage(OWNER, initial).unwrap(), accepted);
    assert!(store.replay(OWNER, "edit-0", "mismatch").is_err());
    assert_eq!(store.revision().unwrap(), 3);
    let other_home = home();
    let mut other = WidgetStore::open(other_home.path()).unwrap();
    assert!(other.status_for(ID, OWNER).is_err());
    assert_eq!(other.catalog_for("other").unwrap()["items"], json!([]));
}

#[test]
fn concurrent_connections_cannot_publish_two_new_versions_for_one_revision() {
    let dir = home();
    let mut first = WidgetStore::open(dir.path()).unwrap();
    let mut second = WidgetStore::open(dir.path()).unwrap();
    let barrier = Arc::new(Barrier::new(2));
    let gate = barrier.clone();
    let handle = std::thread::spawn(move || {
        let mut proposal = stage(0, &[]);
        proposal["request_id"] = json!("second");
        gate.wait();
        second.stage(OWNER, proposal)
    });
    barrier.wait();
    let a = first.stage(OWNER, stage(0, &[]));
    let b = handle.join().unwrap();
    assert_ne!(a.is_ok(), b.is_ok());
    assert_eq!(first.revision().unwrap(), 1);
    assert!(first.read(ID, 2).is_err());
}

#[test]
fn invalid_manifests_and_oversize_inputs_leave_no_rows() {
    let dir = home();
    let mut store = WidgetStore::open(dir.path()).unwrap();
    for (key, value) in [
        ("id", json!("../test")),
        ("id", json!("1foo")),
        ("id", json!("a".repeat(49))),
        ("name", json!("\n")),
        ("name", json!("x".repeat(97))),
        ("sdkVersion", json!(2)),
        ("version", json!(1)),
        ("surfaces", json!([])),
        ("surfaces", json!(["widget", "widget"])),
        ("permissions", json!(["network"])),
        ("permissions", json!(["storage", "storage"])),
        ("permissions", json!(["public.feed"])),
        (
            "sources",
            json!([{"name":"public.feed","url":"https://api.example.org/feed"}]),
        ),
    ] {
        let mut proposal = stage(0, &[]);
        proposal["manifest"][key] = value;
        assert!(store.stage(OWNER, proposal).is_err(), "{key}");
    }
    for (key, value) in [
        ("grants", json!([])),
        ("enabled", json!(true)),
        ("path", json!("/tmp")),
        ("source", json!("a".repeat(192 * 1024 + 1))),
        ("html", json!("\u{1}".repeat(80 * 1024))),
        ("html", json!("")),
        ("html", json!("a\0b")),
    ] {
        let mut proposal = stage(0, &[]);
        proposal[key] = value;
        assert!(store.stage(OWNER, proposal).is_err(), "{key}");
    }
    assert_eq!(store.revision().unwrap(), 0);
    let mut proposal = stage(0, &["public.weather"]);
    proposal["manifest"]["sources"] =
        json!([{"name":"public.weather","url":"https://api.example.org/weather?city=denver"}]);
    proposal.as_object_mut().unwrap().remove("source");
    let mut bad = proposal.clone();
    bad["manifest"]["sources"][0]["url"] = json!("file:///etc/hosts");
    assert!(store.stage(OWNER, bad).is_err());
    assert_eq!(store.stage(OWNER, proposal).unwrap()["state"], "staging");
    store.manage(op("activate", 1, 1)).unwrap();
    ready(&mut store, 1, 1);
    store.authorize(ID, 1, 1, "public.weather").unwrap();
    assert!(store.authorize(ID, 1, 1, "public.other").is_err());
    assert!(store.read(ID, 1).unwrap().get("source").is_none());
    for invalid in [
        json!({"id":ID,"expected_revision":1,"op":"disable","grants":[]}),
        json!({"id":ID,"expected_revision":1,"op":"remove","force":true}),
        op("launch", 1, 0),
    ] {
        assert!(store.manage(invalid).is_err());
    }
}

#[test]
fn storage_rejects_unsafe_directories_database_and_sidecars() {
    let dir = home();
    let outside = home();
    symlink(outside.path(), dir.path().join("artifacts")).unwrap();
    assert!(WidgetStore::open(dir.path()).is_err());
    fs::remove_file(dir.path().join("artifacts")).unwrap();
    let mut store = WidgetStore::open(dir.path()).unwrap();
    let file = dir.path().join(DB);
    for suffix in ["-journal", "-wal", "-shm"] {
        let name = dir.path().join(format!("{DB}{suffix}"));
        symlink(outside.path().join("missing"), &name).unwrap();
        assert!(store.revision().is_err());
        assert!(WidgetStore::open(dir.path()).is_err());
        fs::remove_file(name).unwrap();
    }
    fs::set_permissions(&file, fs::Permissions::from_mode(0o644)).unwrap();
    assert!(store.revision().is_err());
    fs::set_permissions(&file, fs::Permissions::from_mode(0o600)).unwrap();
    fs::hard_link(&file, outside.path().join("link")).unwrap();
    assert!(WidgetStore::open(dir.path()).is_err());
    fs::remove_file(outside.path().join("link")).unwrap();
    let moved = outside.path().join("catalog");
    fs::rename(&file, &moved).unwrap();
    symlink(&moved, &file).unwrap();
    assert!(store.revision().is_err());
    assert!(WidgetStore::open(dir.path()).is_err());
    fs::remove_file(&file).unwrap();
    fs::copy(&moved, &file).unwrap();
    assert!(store.revision().is_err());
}

#[test]
fn damaged_payload_foreign_home_and_unknown_schema_fail_closed() {
    let dir = home();
    let foreign = home();
    let mut store = WidgetStore::open(dir.path()).unwrap();
    install(&mut store);
    store
        .db
        .execute("UPDATE releases SET payload='other'", [])
        .unwrap();
    assert_eq!(store.read(ID, 1).unwrap_err(), UNAVAILABLE);
    store
        .db
        .execute("UPDATE entries SET payload='other'", [])
        .unwrap();
    assert!(store.authorize(ID, 1, 1, "storage").is_err());
    drop(WidgetStore::open(foreign.path()).unwrap());
    fs::copy(dir.path().join(DB), foreign.path().join(DB)).unwrap();
    assert!(WidgetStore::open(foreign.path()).is_err());
    store.db.pragma_update(None, "user_version", 3).unwrap();
    drop(store);
    assert!(WidgetStore::open(dir.path()).is_err());
    fs::write(dir.path().join(DB), b"damaged").unwrap();
    assert!(WidgetStore::open(dir.path()).is_err());
}

#[test]
fn superseded_edits_and_rollback_cannot_skip_preview() {
    let dir = home();
    let mut store = WidgetStore::open(dir.path()).unwrap();
    store.stage(OWNER, stage(0, &["agent.draft"])).unwrap();
    store.stage(OWNER, stage(1, &["agent.draft"])).unwrap();
    assert!(store.manage(op("activate", 1, 1)).is_err());
    assert!(store.manage(op("activate", 2, 1)).is_err());
    store.manage(op("activate", 2, 2)).unwrap();
    ready(&mut store, 2, 1);
    store.stage(OWNER, stage(3, &[])).unwrap();
    store.manage(op("activate", 4, 3)).unwrap();
    let rollback = store.manage(op("rollback", 5, 2)).unwrap();
    assert_eq!(rollback["state"], "staging");
    assert_eq!(rollback["active"]["version"], 3);
    assert!(store.authorize(ID, 3, 2, "agent.draft").is_err());
    store.manage(op("activate", 6, 2)).unwrap();
    ready(&mut store, 2, 3);
    store.authorize(ID, 2, 3, "agent.draft").unwrap();
}

#[test]
fn receipt_failure_rolls_back_the_entire_staged_write() {
    let dir = home();
    let mut store = WidgetStore::open(dir.path()).unwrap();
    install(&mut store);
    // Simulate a constraint failure at the very last insert.
    store
        .db
        .execute_batch("CREATE UNIQUE INDEX blocked_receipt ON receipts (id);")
        .unwrap();
    assert_eq!(store.stage(OWNER, stage(2, &[])).unwrap_err(), UNAVAILABLE);
    drop(store);
    let mut store = WidgetStore::open(dir.path()).unwrap();
    assert_eq!(store.status(ID).unwrap()["state"], "active");
    assert_eq!(store.revision().unwrap(), 2);
    assert!(store.read(ID, 2).is_err());
}

#[test]
fn failed_live_start_restores_verified_code_and_saved_document_across_restart() {
    let dir = home();
    let mut store = WidgetStore::open(dir.path()).unwrap();
    install(&mut store);
    let doc = json!({"expected_revision":0,"value":"\"".repeat(44*1024)});
    let saved = store.storage(ID, 1, 1, "storage.write", doc).unwrap();
    store.stage(OWNER, stage(2, &["storage"])).unwrap();
    store.manage(op("activate", 3, 2)).unwrap();
    assert_eq!(
        store.storage(ID, 2, 2, "storage.read", json!({})).unwrap(),
        saved
    );
    assert!(
        store
            .storage(
                ID,
                2,
                2,
                "storage.write",
                json!({"expected_revision":1,"value":null})
            )
            .is_err()
    );
    // Neither release has signalled live readiness. The previous verified
    // version must survive even when the newer release supersedes the first.
    store
        .stage(OWNER, stage(4, &["storage", "agent.draft"]))
        .unwrap();
    let next = store.manage(op("activate", 5, 3)).unwrap();
    assert_eq!(next["previous"], 1);
    assert!(store.authorize(ID, 3, 3, "agent.draft").is_err());
    drop(store);
    let mut store = WidgetStore::open(dir.path()).unwrap();
    assert!(store.manage(signal("runtime_error", 2, 2)).is_err());
    assert!(store.manage(signal("live_ready", 2, 2)).is_err());
    let restored = store.manage(signal("runtime_error", 3, 3)).unwrap();
    assert_eq!(restored["state"], "failed");
    assert_eq!(restored["active"]["version"], 1);
    assert_eq!(restored["candidate"]["version"], 3);
    assert_eq!(restored["grants"], json!(["storage"]));
    assert_eq!(
        store.storage(ID, 1, 4, "storage.read", json!({})).unwrap(),
        saved
    );
    assert!(store.storage(ID, 1, 1, "storage.read", json!({})).is_err());
    assert!(store.manage(signal("live_ready", 3, 3)).is_err());
    assert!(store.manage(op("activate", 7, 3)).is_err());
}

#[test]
fn first_install_failure_is_inert_and_post_ready_error_is_diagnostic_only() {
    let dir = home();
    let mut store = WidgetStore::open(dir.path()).unwrap();
    store.stage(OWNER, stage(0, &["storage"])).unwrap();
    store.manage(op("activate", 1, 1)).unwrap();
    let failed = store.manage(signal("runtime_error", 1, 1)).unwrap();
    assert!(failed.get("active").is_none());
    assert_eq!(failed["candidate"]["version"], 1);
    assert!(store.manage(signal("live_ready", 1, 1)).is_err());
    store.stage(OWNER, stage(3, &["agent.draft"])).unwrap();
    store.manage(op("activate", 4, 2)).unwrap();
    assert!(store.authorize(ID, 2, 3, "agent.draft").is_err());
    ready(&mut store, 2, 3);
    ready(&mut store, 2, 3);
    assert!(store.authorize(ID, 2, 3, "agent.draft").is_ok());
    assert_eq!(store.revision().unwrap(), 5);
    let item = store.manage(signal("runtime_error", 2, 3)).unwrap();
    assert_eq!(item["active"]["version"], 2);
    assert_eq!(item["generation"], 3);
    assert!(item["error"].is_string());
}

#[test]
fn startup_failure_never_revives_withdrawn_rights_or_discards_new_candidate() {
    let dir = home();
    let mut store = WidgetStore::open(dir.path()).unwrap();
    let permissions = ["storage", "workspace.summary"];
    for (rev, version) in [(0, 1), (2, 2)] {
        store.stage(OWNER, stage(rev, &permissions)).unwrap();
        store.manage(op("activate", rev + 1, version)).unwrap();
        if version == 1 {
            ready(&mut store, 1, 1)
        }
    }
    store.manage(op("revoke", 4, 0)).unwrap();
    assert!(store.manage(signal("runtime_error", 2, 2)).is_err());
    store.manage(op("disable", 5, 0)).unwrap();
    assert!(store.manage(signal("runtime_error", 2, 4)).is_err());
    assert!(store.manage(signal("live_ready", 2, 4)).is_err());
    store.manage(op("enable", 6, 0)).unwrap();
    store.stage(OWNER, stage(7, &permissions)).unwrap();
    assert!(store.manage(signal("live_ready", 2, 3)).is_err());
    let restored = store.manage(signal("runtime_error", 2, 5)).unwrap();
    assert_eq!(restored["active"]["version"], 1);
    assert_eq!(restored["candidate"]["version"], 3);
    assert_eq!(restored["state"], "staging");
    assert_eq!(restored["grants"], json!(["storage"]));
    assert!(store.authorize(ID, 1, 6, "workspace.summary").is_err());
    assert!(store.authorize(ID, 1, 6, "storage").is_ok());
}

#[test]
fn cross_project_edits_cannot_silently_redirect_a_git_widget() {
    let dir = home();
    let mut store = WidgetStore::open(dir.path()).unwrap();
    let git = ["git.changes"];
    let mut forged = stage(0, &git);
    forged["project_id"] = json!("forged");
    assert!(store.stage(OWNER, forged).is_err());
    store
        .stage_from(OWNER, Some("first"), stage(0, &git))
        .unwrap();
    let first = store.manage(op("activate", 1, 1)).unwrap();
    assert_eq!(first["project_id"], "first");
    ready(&mut store, 1, 1);
    store.authorize(ID, 1, 1, "git.changes").unwrap();
    let edit = store
        .stage_from("another", Some("different"), stage(2, &git))
        .unwrap();
    assert!(edit.get("project_id").is_none());
    let next = store.manage(op("activate", 3, 2)).unwrap();
    assert_eq!(next["project_id"], "first");
    ready(&mut store, 2, 2);
    assert!(
        store
            .status_for(ID, "another")
            .unwrap()
            .get("project_id")
            .is_none()
    );
    let mut change = op("select_project", 4, 1);
    change["project_id"] = json!("chosen");
    assert!(store.manage(change.clone()).is_err());
    change["version"] = json!(2);
    store.manage(change.clone()).unwrap();
    assert!(store.manage(change).is_err());
    assert!(store.authorize(ID, 2, 2, "git.changes").is_err());
    store
        .stage_from(OWNER, Some("first"), stage(5, &git))
        .unwrap();
    assert_eq!(
        store.manage(op("activate", 6, 3)).unwrap()["project_id"],
        "chosen"
    );
}

impl WidgetStore {
    // Simulate an older release with an obsolete grant and immutable code.
    // Exercise the real database decoder, including checksums, after restart.
    pub(crate) fn retire_source_fixture(&mut self, id: &str, name: &str) {
        assert!(unsupported_source(name));
        self.transaction(true, |db| {
            let mut entry = entry(db, id)?;
            let release = entry.item.active.as_mut().unwrap();
            let mut code = code(db, id, release.version)?;
            let replace = |names: &mut Vec<String>| {
                *names
                    .iter_mut()
                    .find(|p| p.as_str() == "workspace.summary")
                    .unwrap() = name.to_owned();
            };
            replace(&mut release.manifest.permissions);
            replace(&mut entry.item.grants);
            code.release = release.clone();
            let (data, sum) = pack(&format!("{id}/{}", release.version), &code)?;
            db.execute(
                "UPDATE releases SET payload=?1,checksum=?2 WHERE id=?3 AND version=?4",
                params![data, sum, id, release.version],
            )
            .safe()?;
            persist(db, &entry)
        })
        .unwrap()
    }
}

#[test]
fn retired_source_stays_editable_and_removable_without_authorizing_the_old_name() {
    let dir = home();
    let mut store = WidgetStore::open(dir.path()).unwrap();
    store
        .stage(OWNER, stage(0, &["workspace.summary"]))
        .unwrap();
    store.manage(op("activate", 1, 1)).unwrap();
    ready(&mut store, 1, 1);
    let saved = store
        .storage(
            ID,
            1,
            1,
            "storage.write",
            json!({"expected_revision":0,"value":44}),
        )
        .unwrap();
    let retired = "old.snapshot";
    store.retire_source_fixture(ID, retired);
    drop(store);
    let mut store = WidgetStore::open(dir.path()).unwrap();
    let current = store.status(ID).unwrap();
    assert_eq!(current["grants"], json!(["storage"]));
    assert_eq!(
        store.read_for(ID, 1, "other").unwrap()["manifest"]["permissions"],
        json!([retired, "storage"])
    );
    for source in [retired, "workspace.summary", "git.changes"] {
        assert!(store.authorize(ID, 1, 1, source).is_err());
    }
    assert_eq!(
        store.stage("other", stage(2, &[retired])).unwrap_err(),
        INVALID
    );
    store.stage("other", stage(2, &["agent.draft"])).unwrap();
    assert_eq!(store.preview_storage(ID, 2, 3).unwrap(), saved);
    store.manage(op("activate", 3, 2)).unwrap();
    let recovered = store.manage(signal("runtime_error", 2, 2)).unwrap();
    assert_eq!(recovered["active"]["version"], 1);
    assert_eq!(recovered["grants"], json!(["storage"]));
    assert!(store.authorize(ID, 1, 3, retired).is_err());
    assert_eq!(
        store.storage(ID, 1, 3, "storage.read", json!({})).unwrap(),
        saved
    );
    store.manage(op("remove", 5, 0)).unwrap();
    assert!(store.read_for(ID, 1, "other").is_err());
}

#[test]
fn an_unbound_project_stays_unbound_until_selected_and_can_be_revoked() {
    let dir = home();
    let mut store = WidgetStore::open(dir.path()).unwrap();
    let permissions = ["agent.draft", "git.changes"];
    store.stage(OWNER, stage(0, &permissions)).unwrap();
    store.manage(op("activate", 1, 1)).unwrap();
    ready(&mut store, 1, 1);
    store.authorize(ID, 1, 1, "git.changes").unwrap();
    assert!(store.status(ID).unwrap().get("project_id").is_none());
    store
        .stage_from("other", Some("other-project"), stage(2, &permissions))
        .unwrap();
    assert!(
        store
            .manage(op("activate", 3, 2))
            .unwrap()
            .get("project_id")
            .is_none()
    );
    ready(&mut store, 2, 2);
    let mut project = op("select_project", 4, 2);
    project["project_id"] = json!("chosen");
    assert_eq!(store.manage(project).unwrap()["project_id"], "chosen");
    store.manage(op("revoke", 5, 0)).unwrap();
    let restored = store.manage(op("restore", 6, 2)).unwrap();
    assert_eq!(restored["grants"], json!(["storage", "agent.draft"]));
    assert!(store.authorize(ID, 2, 5, "git.changes").is_err());
}

#[test]
fn damage_to_a_single_row_never_hides_healthy_widgets_or_discloses_private_ids() {
    let dir = home();
    let mut store = WidgetStore::open(dir.path()).unwrap();
    install(&mut store);
    let mut other = stage(0, &[]);
    other["manifest"]["id"] = json!("secret-widget");
    store.stage("other", other).unwrap();
    store
        .db
        .execute(
            "UPDATE entries SET checksum='damaged' WHERE id='secret-widget'",
            [],
        )
        .unwrap();
    let catalog = store.catalog().unwrap();
    assert_eq!(catalog["items"].as_array().unwrap().len(), 1);
    assert!(catalog["warning"].is_string());
    assert!(!catalog.to_string().contains("secret-widget"));
    assert!(store.catalog_for(OWNER).unwrap().get("warning").is_none());
    assert_eq!(
        store.catalog_for("other").unwrap()["items"]
            .as_array()
            .unwrap()
            .len(),
        1
    );
    assert!(store.read("secret-widget", 1).is_err());
    assert!(store.status("secret-widget").is_err());
    store.manage(op("disable", 2, 0)).unwrap();
    assert_eq!(store.status(ID).unwrap()["enabled"], false);
    let count: u64 = store
        .db
        .query_row("SELECT count(*) FROM entries", [], |r| r.get(0))
        .unwrap();
    assert_eq!(count, 2);
}

// Change the project during a hidden rollback. No live
// instance has yet confirmed that this release can start again.
fn hidden_rollback(store: &mut WidgetStore) -> Value {
    let grants = ["storage", "git.changes"];
    store
        .stage_from(OWNER, Some("a"), stage(0, &grants))
        .unwrap();
    store.manage(op("activate", 1, 1)).unwrap();
    ready(store, 1, 1);
    let document = store
        .storage(
            ID,
            1,
            1,
            "storage.write",
            json!({"expected_revision":0,"value":"x".repeat(95*1024)}),
        )
        .unwrap();
    store.stage(OWNER, stage(2, &["storage"])).unwrap();
    store.manage(op("activate", 3, 2)).unwrap();
    store.manage(op("rollback", 4, 1)).unwrap();
    store.manage(op("activate", 5, 1)).unwrap();
    let mut project = op("select_project", 6, 1);
    project["project_id"] = json!("b");
    store.manage(project).unwrap();
    let mut hide = op("place", 7, 0);
    hide["placements"] = json!([]);
    let provisional = store.manage(hide).unwrap();
    assert_eq!(provisional["active"]["version"], 1);
    assert_eq!(provisional["project_id"], "b");
    assert!(provisional.get("previous").is_none());
    document
}

#[test]
fn hidden_rollback_survives_pruning_and_restart_without_reviving_replaced_grants() {
    let dir = home();
    let mut store = WidgetStore::open(dir.path()).unwrap();
    let saved = hidden_rollback(&mut store);
    store.stage(OWNER, stage(8, &["storage"])).unwrap();
    store.manage(op("activate", 9, 3)).unwrap();
    // Four newer releases would ordinarily remove v1.
    store.stage(OWNER, stage(10, &["storage"])).unwrap();
    store.stage(OWNER, stage(11, &["storage"])).unwrap();
    drop(store);
    let mut store = WidgetStore::open(dir.path()).unwrap();
    assert_eq!(store.read(ID, 1).unwrap()["html"], "<canvas>0</canvas>");
    for rev in 12..30 {
        store.stage(OWNER, stage(rev, &["storage"])).unwrap();
    }
    let count: u64 = store
        .db
        .query_row("SELECT count(*) FROM releases", [], |r| r.get(0))
        .unwrap();
    assert_eq!(count, 6);
    assert!(store.read(ID, 2).is_err());
    assert!(store.read(ID, 3).is_ok());
    assert!(store.manage(signal("runtime_error", 1, 5)).is_err());
    let recovered = store.manage(signal("runtime_error", 3, 6)).unwrap();
    assert_eq!(recovered["active"]["version"], 1);
    assert_eq!(recovered["candidate"]["version"], 23);
    assert_eq!(recovered["grants"], json!(["storage"]));
    assert!(recovered.get("project_id").is_none());
    assert!(store.authorize(ID, 1, 7, "git.changes").is_err());
    assert!(store.storage(ID, 1, 1, "storage.read", json!({})).is_err());
    drop(store);
    let mut store = WidgetStore::open(dir.path()).unwrap();
    assert_eq!(
        store.storage(ID, 1, 7, "storage.read", json!({})).unwrap(),
        saved
    );
    assert_eq!(store.read(ID, 1).unwrap()["source"], "export {}");
    assert!(
        store
            .storage(
                ID,
                1,
                7,
                "storage.write",
                json!({"expected_revision":1,"value":"x".repeat(96*1024)})
            )
            .is_err()
    );
    assert!(store.catalog().unwrap().to_string().len() <= 512 * 1024);
}

#[test]
fn failing_same_version_rollback_cannot_confirm_itself_with_older_grants() {
    let dir = home();
    let mut store = WidgetStore::open(dir.path()).unwrap();
    let saved = hidden_rollback(&mut store);
    let failed = store.manage(signal("runtime_error", 1, 5)).unwrap();
    assert!(failed.get("active").is_none());
    assert_eq!(failed["candidate"]["version"], 1);
    assert_eq!(failed["state"], "failed");
    assert_eq!(failed["grants"], json!([]));
    assert!(store.authorize(ID, 1, 6, "git.changes").is_err());
    assert!(store.manage(signal("live_ready", 1, 5)).is_err());
    store.stage(OWNER, stage(9, &["storage"])).unwrap();
    assert_eq!(store.preview_storage(ID, 3, 10).unwrap(), saved);
}

#[test]
fn unavailable_fallback_never_publishes_an_unreadable_active_release() {
    for damage in [
        "DELETE FROM releases WHERE version=1",
        "UPDATE releases SET checksum='damaged' WHERE version=1",
    ] {
        let dir = home();
        let mut store = WidgetStore::open(dir.path()).unwrap();
        install(&mut store);
        let saved = store
            .storage(
                ID,
                1,
                1,
                "storage.write",
                json!({"expected_revision":0,"value":42}),
            )
            .unwrap();
        store.stage(OWNER, stage(2, &["storage"])).unwrap();
        store.manage(op("activate", 3, 2)).unwrap();
        store.db.execute(damage, []).unwrap();
        drop(store);
        let mut store = WidgetStore::open(dir.path()).unwrap();
        let failed = store.manage(signal("runtime_error", 2, 2)).unwrap();
        assert!(failed.get("active").is_none());
        assert_eq!(failed["state"], "failed");
        assert_eq!(failed["grants"], json!([]));
        assert!(store.authorize(ID, 1, 3, "storage").is_err());
        store.stage(OWNER, stage(5, &["storage"])).unwrap();
        assert_eq!(store.preview_storage(ID, 3, 6).unwrap(), saved);
    }
}

#[test]
fn recovery_keeps_only_new_placements_supported_by_the_verified_release() {
    let dir = home();
    let mut store = WidgetStore::open(dir.path()).unwrap();
    let grants = ["workspace.summary"];
    for (revision, version) in [(0, 1), (2, 2)] {
        let mut draft = stage(revision, &grants);
        if version == 2 {
            draft["manifest"]["surfaces"] = json!(["widget", "sidebar", "workspace"]);
        }
        store.stage(OWNER, draft).unwrap();
        store.manage(op("activate", revision + 1, version)).unwrap();
        if version == 1 {
            ready(&mut store, 1, 1);
            store.authorize(ID, 1, 1, "workspace.summary").unwrap();
        }
    }

    // Move off Home and revoke access while the new version is still starting.
    let mut place = op("place", 4, 0);
    place["placements"] = json!(["workspace", "sidebar"]);
    store.manage(place).unwrap();
    store.manage(op("revoke", 5, 0)).unwrap();
    drop(store);

    let mut store = WidgetStore::open_existing(dir.path()).unwrap().unwrap();
    let current = store.status(ID).unwrap();
    assert_eq!(current["placements"], json!(["workspace", "sidebar"]));
    assert!(store.manage(signal("runtime_error", 2, 2)).is_err());
    assert!(store.manage(signal("live_ready", 2, 3)).is_err());
    let restored = store.manage(signal("runtime_error", 2, 4)).unwrap();
    assert_eq!(restored["active"]["version"], 1);
    assert_eq!(restored["placements"], json!(["sidebar"]));
    assert_eq!(restored["grants"], json!(["storage"]));
    assert!(store.authorize(ID, 1, 5, "workspace.summary").is_err());
    assert_eq!(store.catalog().unwrap()["items"], json!([restored]));
}

#[test]
fn interrupted_initialization_waits_for_unexpected_sidecars_to_be_resolved() {
    use std::os::unix::fs::DirBuilderExt;
    let dir = home();
    let folder = dir.path().join("artifacts/widgets");
    fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(&folder)
        .unwrap();
    let partial = folder.join(".catalog-new");
    fs::write(&partial, b"unfinished").unwrap();
    fs::set_permissions(&partial, fs::Permissions::from_mode(0o600)).unwrap();
    assert!(WidgetStore::open_existing(dir.path()).unwrap().is_none());

    for name in [
        ".catalog-new-journal",
        ".catalog-new-wal",
        ".catalog-new-shm",
        "catalog.sqlite3-journal",
    ] {
        let sidecar = folder.join(name);
        fs::write(&sidecar, b"unresolved").unwrap();
        assert!(WidgetStore::open(dir.path()).is_err());
        assert_eq!(fs::read(&sidecar).unwrap(), b"unresolved");
        assert_eq!(fs::read(&partial).unwrap(), b"unfinished");
        assert!(!dir.path().join(DB).exists());
        fs::remove_file(sidecar).unwrap();
    }

    let mut store = WidgetStore::open(dir.path()).unwrap();
    assert!(!partial.exists());
    assert_eq!(store.revision().unwrap(), 0);
    install(&mut store);
    drop(store);
    let mut reopened = WidgetStore::open_existing(dir.path()).unwrap().unwrap();
    assert_eq!(reopened.status(ID).unwrap()["active"]["version"], 1);
}

#[test]
fn removing_one_full_catalog_entry_frees_capacity_without_reusing_its_id() {
    let dir = home();
    let mut store = WidgetStore::open(dir.path()).unwrap();
    let proposal = |n| {
        let mut draft = stage(0, &[]);
        draft["manifest"]["id"] = json!(format!("board-{n}"));
        draft["request_id"] = json!(format!("create-{n}"));
        draft
    };
    store.stage(OWNER, stage(0, &[])).unwrap();
    for n in 1..128 {
        store.stage(OWNER, proposal(n)).unwrap();
    }
    assert_eq!(store.stage(OWNER, proposal(128)).unwrap_err(), FULL);
    assert_eq!(store.revision().unwrap(), 128);
    assert!(store.status("board-128").is_err());

    // The limit applies to new widgets. An existing one can still be edited.
    store.stage(OWNER, stage(1, &[])).unwrap();
    store.manage(op("remove", 2, 0)).unwrap();
    assert_eq!(store.stage(OWNER, stage(0, &[])).unwrap_err(), DENIED);
    store.stage(OWNER, proposal(128)).unwrap();
    drop(store);
    let mut reopened = WidgetStore::open_existing(dir.path()).unwrap().unwrap();
    let catalog = reopened.catalog().unwrap();
    assert_eq!(catalog["items"].as_array().unwrap().len(), 128);
    assert!(reopened.status(ID).is_err());
    assert_eq!(
        reopened.status("board-128").unwrap()["candidate"]["version"],
        1
    );
}

#[test]
fn hidden_home_is_a_persistent_placement_choice_independent_of_enabled_and_data() {
    let dir = home();
    let mut store = WidgetStore::open(dir.path()).unwrap();
    store.stage(OWNER, stage(0, &[])).unwrap();
    let live = store.manage(op("activate", 1, 1)).unwrap();
    assert_eq!(live["grants"], json!(["storage"]));
    ready(&mut store, 1, 1);
    let doc = store
        .storage(
            ID,
            1,
            1,
            "storage.write",
            json!({"expected_revision":0,"value":12}),
        )
        .unwrap();
    let mut hide = op("place", 2, 0);
    hide["placements"] = json!([]);
    store.manage(hide).unwrap();
    drop(store);
    let mut store = WidgetStore::open(dir.path()).unwrap();
    let current = store.status(ID).unwrap();
    assert_eq!(current["placements"], json!([]));
    assert_eq!(current["enabled"], true);
    let mut show = op("place", 3, 0);
    show["placements"] = json!(["widget"]);
    store.manage(show).unwrap();
    assert_eq!(
        store.storage(ID, 1, 3, "storage.read", json!({})).unwrap(),
        doc
    );
}

// Seed the old private, reviewed schema directly so its persisted JSON and
// absence of an explicit storage declaration exercise the upgrade boundary.
fn legacy(store: &WidgetStore, id: &str, state: &str, revoked: bool) {
    let db = &store.db;
    let active = matches!(state, "active" | "disabled");
    let permissions = ["agent.draft", "old.snapshot", "git.changes"];
    let release = json!({"version":1,"manifest":{"id":id,"name":"Legacy","sdkVersion":1,
    "surfaces":["widget"],"permissions":permissions}});
    let mut legacy = json!({"owner":OWNER,"contributor":OWNER,"approved_project":null,
        "retired_binding":"obsolete","startup":null,
        "item":{"id":id,"revision":1,"generation":u64::from(active),
            "enabled":state!="disabled","shared":false,"state":state,"grants":[],"placements":["widget"]}});
    legacy["item"][if active { "active" } else { "candidate" }] = release.clone();
    if active && !revoked {
        legacy["item"]["grants"] = json!(permissions);
        legacy["item"]["project_id"] = json!("original");
    }
    let (data, sum) = pack(id, &legacy).unwrap();
    db.execute(
        "INSERT INTO entries VALUES (?1,?2,?3)",
        params![id, data, sum],
    )
    .unwrap();
    if revoked {
        db.execute("INSERT INTO history(id,revision,operation,payload,checksum) VALUES (?1,1,'revoke',?2,?3)",params![id,data,sum]).unwrap();
    }
    let (data, sum) = pack(
        &format!("{id}/1"),
        &json!({"release":release,"html":"<p>Old</p>","source":"old code"}),
    )
    .unwrap();
    db.execute(
        "INSERT INTO releases VALUES (?1,1,?2,?3)",
        params![id, data, sum],
    )
    .unwrap();
    let (data, sum) = pack(id, &json!({"revision":4,"value":"old document"})).unwrap();
    db.execute(
        "INSERT INTO documents VALUES (?1,?2,?3)",
        params![id, data, sum],
    )
    .unwrap();
    db.execute_batch("UPDATE catalog SET revision=revision+1; PRAGMA user_version=1;")
        .unwrap();
}

#[test]
fn migration_admits_pending_once_and_retains_disabled_dismissed_and_pinned_widgets() {
    let dir = home();
    let store = WidgetStore::open(dir.path()).unwrap();
    legacy(&store, ID, "pending", false);
    for state in ["active", "rejected", "failed", "disabled"] {
        legacy(&store, state, state, false);
    }
    store
        .db
        .execute_batch(
            "INSERT INTO entries VALUES ('deleted',NULL,NULL);
    INSERT INTO entries VALUES ('damaged','bad','checksum');",
        )
        .unwrap();
    drop(store);
    let mut store = WidgetStore::open_existing(dir.path()).unwrap().unwrap();
    let catalog = store.catalog().unwrap();
    assert_eq!(catalog["revision"], 10);
    assert!(catalog["warning"].is_string());
    assert_eq!(store.status("deleted").unwrap_err(), DENIED);
    assert_eq!(store.status("damaged").unwrap_err(), UNAVAILABLE);
    for state in ["rejected", "failed", "disabled", "active"] {
        assert_eq!(store.status(state).unwrap()["state"], state);
        assert!(store.preview_storage(state, 1, 2).is_err());
    }
    assert!(store.authorize("disabled", 1, 2, "storage").is_err());
    assert_eq!(
        store.status("active").unwrap()["grants"],
        json!(["agent.draft", "git.changes", "storage"])
    );
    assert!(store.authorize("active", 1, 2, "old.snapshot").is_err());
    assert!(!catalog.to_string().contains("obsolete"));
    assert_eq!(store.status("active").unwrap()["project_id"], "original");
    assert!(store.authorize("active", 1, 1, "storage").is_err());
    store.authorize("active", 1, 2, "storage").unwrap();
    let item = store.status_for(ID, "other").unwrap();
    assert_eq!(item["state"], "staging");
    assert_eq!(item["shared"], true);
    assert_eq!(
        store.read_for(ID, 1, "other").unwrap()["source"],
        "old code"
    );
    assert!(store.manage(op("activate", 1, 1)).is_err());
    let doc = store.preview_storage(ID, 1, 2).unwrap();
    assert_eq!(doc, json!({"revision":4,"value":"old document"}));
    store.manage(op("activate", 2, 1)).unwrap();
    ready(&mut store, 1, 1);
    store.authorize(ID, 1, 1, "agent.draft").unwrap();
    drop(store);
    let mut store = WidgetStore::open(dir.path()).unwrap();
    assert_eq!(store.revision().unwrap(), 11);
    assert_eq!(
        store.storage(ID, 1, 1, "storage.read", json!({})).unwrap(),
        doc
    );
    store.stage("other", stage(3, &[])).unwrap();
}

#[test]
fn migration_is_atomic_and_revocation_persists_through_edits() {
    let dir = home();
    let store = WidgetStore::open(dir.path()).unwrap();
    legacy(&store, ID, "pending", true);
    legacy(&store, "revoked", "active", true);
    store
        .db
        .execute_batch(
            "DELETE FROM history WHERE id='revoked';
    CREATE UNIQUE INDEX blocked_upgrade ON history(id);",
        )
        .unwrap();
    drop(store);
    assert!(WidgetStore::open(dir.path()).is_err());
    let db = Connection::open(dir.path().join(DB)).unwrap();
    assert_eq!(
        db.pragma_query_value(None, "user_version", |r| r.get::<_, u32>(0))
            .unwrap(),
        1
    );
    assert_eq!(revision(&db).unwrap(), 2);
    db.execute_batch("DROP INDEX blocked_upgrade").unwrap();
    drop(db);
    let mut store = WidgetStore::open(dir.path()).unwrap();
    assert_eq!(store.status("revoked").unwrap()["revoked"], true);
    assert_eq!(
        store.manage(op("activate", 2, 1)).unwrap()["grants"],
        json!(["storage"])
    );
    ready(&mut store, 1, 1);
    let permissions = ["agent.draft", "git.changes"];
    store
        .stage_from("other", Some("new"), stage(3, &permissions))
        .unwrap();
    let active = store.manage(op("activate", 4, 2)).unwrap();
    assert_eq!(active["grants"], json!(["storage"]));
    assert_eq!(active["revoked"], true);
    ready(&mut store, 2, 2);
    assert!(store.manage(op("restore", 5, 1)).is_err());
    let restored = store.manage(op("restore", 5, 2)).unwrap();
    assert_eq!(restored["grants"], json!(["storage", "agent.draft"]));
    assert!(store.authorize(ID, 2, 3, "git.changes").is_err());
    // Restore below is scoped to this release. The last verified version
    // remains revoked if live startup fails before the new one is ready.
    store.manage(op("revoke", 6, 0)).unwrap();
    store.stage(OWNER, stage(7, &permissions)).unwrap();
    store.manage(op("activate", 8, 3)).unwrap();
    store.manage(op("restore", 9, 3)).unwrap();
    let recovered = store.manage(signal("runtime_error", 3, 6)).unwrap();
    assert_eq!(recovered["active"]["version"], 2);
    assert_eq!(recovered["grants"], json!(["storage"]));
    assert_eq!(recovered["revoked"], true);
    store.manage(op("restore", 11, 2)).unwrap();
}

// Older snapshots serialized optional connection metadata even when unset.
// Exercise both forms on the entry and its hidden, last verified release.
#[test]
fn obsolete_snapshot_fields_survive_upgrade_and_fallback_without_granting_access() {
    for obsolete in [Value::Null, json!("retired-marker")] {
        let dir = home();
        let store = WidgetStore::open(dir.path()).unwrap();
        legacy(&store, ID, "active", false);
        let row = store
            .db
            .query_row(
                "SELECT payload,checksum FROM entries WHERE id=?1",
                [ID],
                pair,
            )
            .unwrap();
        let mut entry: Value = unpack(ID, row).unwrap();
        let saved = entry["item"]["active"].clone();
        let next = json!({"version":2,"manifest":{"id":ID,"name":"New","sdkVersion":1,
            "surfaces":["widget"],"permissions":[]}});
        entry["retired_binding"] = obsolete.clone();
        entry["pending_binding"] = Value::Null;
        entry["startup"] = json!({"fallback":{"release":saved,"grants":entry["item"]["grants"],
            "project":"original","obsolete_binding":obsolete,"placements":["widget"]}});
        entry["item"]["active"] = next.clone();
        entry["item"]["previous"] = json!(1);
        entry["item"]["grants"] = json!([]);
        entry["item"]["project_id"] = Value::Null;
        let (data, sum) = pack(ID, &entry).unwrap();
        store
            .db
            .execute(
                "UPDATE entries SET payload=?1, checksum=?2 WHERE id=?3",
                params![data, sum, ID],
            )
            .unwrap();
        let (data, sum) = pack(
            &format!("{ID}/2"),
            &json!({"release":next,"html":"<p>New</p>"}),
        )
        .unwrap();
        store
            .db
            .execute(
                "INSERT INTO releases VALUES (?1,2,?2,?3)",
                params![ID, data, sum],
            )
            .unwrap();
        drop(store);

        let mut store = WidgetStore::open_existing(dir.path()).unwrap().unwrap();
        assert_eq!(store.read_for(ID, 2, "other").unwrap()["version"], 2);
        let recovery = store.manage(signal("runtime_error", 2, 2)).unwrap();
        assert_eq!(recovery["active"]["version"], 1);
        assert_eq!(recovery["project_id"], "original");
        assert!(!recovery.to_string().contains("retired-marker"));
        assert_eq!(
            recovery["grants"],
            json!(["agent.draft", "git.changes", "storage"])
        );
        assert!(store.authorize(ID, 1, 3, "old.snapshot").is_err());
        assert_eq!(
            store.read_for(ID, 1, "other").unwrap()["source"],
            "old code"
        );
        let doc = json!({"revision":4,"value":"old document"});
        assert_eq!(
            store.storage(ID, 1, 3, "storage.read", json!({})).unwrap(),
            doc
        );
        store.stage("other", stage(3, &[])).unwrap();
        assert_eq!(store.preview_storage(ID, 3, 4).unwrap(), doc);
        store.manage(op("activate", 4, 3)).unwrap();
        ready(&mut store, 3, 4);
        assert_eq!(
            store.storage(ID, 3, 4, "storage.read", json!({})).unwrap(),
            doc
        );
    }
}

// Old registries retained only a short history. Missing rights on an
// obsolete declaration can be the only surviving sign of revocation.
#[test]
fn retired_only_permissions_preserve_revocation_even_after_history_expires() {
    for hidden in [false, true] {
        for revoked in [false, true] {
            let dir = home();
            let store = WidgetStore::open(dir.path()).unwrap();
            let release = json!({"version":1,"manifest":{"id":ID,"name":"Old","sdkVersion":1,
                "surfaces":["widget"],"permissions":["old.snapshot"]}});
            let grants = if revoked {
                json!([])
            } else {
                json!(["old.snapshot"])
            };
            let mut entry = json!({"owner":OWNER,"contributor":OWNER,"approved_project":null,
                "item":{"id":ID,"revision":25,"generation":17,"enabled":true,
                "shared":false,"state":"active","grants":grants,"placements":["widget"],"active":release}});
            if hidden {
                entry["startup"] = json!({"fallback":{"release":release,"grants":grants,
                    "placements":["widget"],"project":null}});
                entry["item"]["active"]["manifest"]["permissions"] = json!([]);
                entry["item"]["active"]["version"] = json!(2);
                entry["item"]["grants"] = json!([]);
            }
            let (data, sum) = pack(ID, &entry).unwrap();
            store
                .db
                .execute(
                    "INSERT INTO entries VALUES (?1,?2,?3)",
                    params![ID, data, sum],
                )
                .unwrap();
            // Both immutable releases remain. The audit no longer records
            // whether access was withdrawn.
            let latest = entry["item"]["active"]["version"].as_u64().unwrap();
            for version in 1..=latest {
                let snapshot = if version == 1 {
                    &release
                } else {
                    &entry["item"]["active"]
                };
                let (data, sum) = pack(
                    &format!("{ID}/{version}"),
                    &json!({"release":snapshot,"html":"<p>Old</p>"}),
                )
                .unwrap();
                store
                    .db
                    .execute(
                        "INSERT INTO releases VALUES (?1,?2,?3,?4)",
                        params![ID, version, data, sum],
                    )
                    .unwrap();
            }
            store.db.execute_batch("PRAGMA user_version=1;").unwrap();
            drop(store);
            let mut store = WidgetStore::open(dir.path()).unwrap();
            assert_eq!(store.status(ID).unwrap()["grants"], json!(["storage"]));
            store
                .stage("other", stage(26, &["workspace.summary"]))
                .unwrap();
            let active = store.manage(op("activate", 27, latest + 1)).unwrap();
            assert_eq!(active.get("revoked").is_some(), revoked);
            ready(&mut store, latest + 1, 19);
            assert_eq!(
                store
                    .authorize(ID, latest + 1, 19, "workspace.summary")
                    .is_ok(),
                !revoked
            );
        }
    }
}

#[test]
fn a_legacy_candidate_project_is_scoped_to_that_candidate_until_ready() {
    for outcome in [
        "preview_failed",
        "superseded",
        "startup_failed",
        "ready",
        "revoke",
        "select",
    ] {
        let dir = home();
        let store = WidgetStore::open(dir.path()).unwrap();
        legacy(&store, ID, "active", false);
        let row = store
            .db
            .query_row(
                "SELECT payload,checksum FROM entries WHERE id=?1",
                [ID],
                pair,
            )
            .unwrap();
        let mut entry: Value = unpack(ID, row).unwrap();
        let candidate = json!({"version":2,"manifest":stage(0,&["git.changes"])["manifest"]});
        entry["item"]["state"] = json!("staging");
        entry["item"]["candidate"] = candidate.clone();
        entry["approved_project"] = json!("candidate");
        let (data, sum) = pack(ID, &entry).unwrap();
        store
            .db
            .execute(
                "UPDATE entries SET payload=?1,checksum=?2 WHERE id=?3",
                params![data, sum, ID],
            )
            .unwrap();
        let (data, sum) = pack(
            &format!("{ID}/2"),
            &json!({"release":candidate,"html":"<p>New</p>"}),
        )
        .unwrap();
        store
            .db
            .execute(
                "INSERT INTO releases VALUES (?1,2,?2,?3)",
                params![ID, data, sum],
            )
            .unwrap();
        drop(store);

        let mut store = WidgetStore::open(dir.path()).unwrap();
        assert_eq!(store.status(ID).unwrap()["project_id"], "original");
        store.authorize(ID, 1, 2, "git.changes").unwrap();
        let rev = match outcome {
            "preview_failed" => {
                assert_eq!(
                    store.manage(op("fail", 2, 2)).unwrap()["project_id"],
                    "original"
                );
                3
            }
            "superseded" => 2,
            "revoke" | "select" => {
                if outcome == "revoke" {
                    store.manage(op("revoke", 2, 0)).unwrap();
                } else {
                    let mut select = op("select_project", 2, 1);
                    select["project_id"] = json!("chosen");
                    store.manage(select).unwrap();
                }
                assert!(store.manage(op("activate", 2, 2)).is_err());
                let active = store.manage(op("activate", 3, 2)).unwrap();
                ready(&mut store, 2, 4);
                if outcome == "revoke" {
                    assert!(active.get("project_id").is_none());
                    assert!(store.authorize(ID, 2, 4, "git.changes").is_err());
                } else {
                    assert_eq!(active["project_id"], "chosen");
                }
                continue;
            }
            _ => {
                assert_eq!(
                    store.manage(op("activate", 2, 2)).unwrap()["project_id"],
                    "candidate"
                );
                assert!(store.authorize(ID, 2, 3, "git.changes").is_err());
                if outcome == "ready" {
                    ready(&mut store, 2, 3);
                    store.authorize(ID, 2, 3, "git.changes").unwrap();
                    3
                } else {
                    assert_eq!(
                        store.manage(signal("runtime_error", 2, 3)).unwrap()["project_id"],
                        "original"
                    );
                    4
                }
            }
        };
        drop(store);
        let mut store = WidgetStore::open(dir.path()).unwrap();
        store
            .stage_from("other", Some("different"), stage(rev, &["git.changes"]))
            .unwrap();
        let active = store.manage(op("activate", rev + 1, 3)).unwrap();
        assert_eq!(
            active["project_id"],
            if outcome == "ready" {
                "candidate"
            } else {
                "original"
            }
        );
    }
}
