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
fn grants_follow_only_an_exact_approved_and_live_release() {
    let dir = home();
    let mut store = WidgetStore::open(dir.path()).unwrap();
    let permissions = ["storage", "git.changes", "nba.liveScores"];
    assert_eq!(
        store.stage(OWNER, stage(0, &permissions)).unwrap()["state"],
        "pending"
    );
    assert!(store.manage(op("activate", 1, 1)).is_err());
    assert!(store.preview_storage(ID, 1, 1).is_err());
    let mut approve = op("approve", 1, 1);
    approve["grants"] = json!(permissions);
    assert!(store.manage(approve.clone()).is_err());
    approve["project_id"] = json!("p-1");
    let mut wrong = approve.clone();
    wrong["grants"] = json!(["storage", "git.changes", "git.changes"]);
    assert!(store.manage(wrong).is_err());
    let staged = store.manage(approve.clone()).unwrap();
    assert_eq!(staged["grants"], json!([]));
    assert!(store.manage(approve).is_err());
    let active = store.manage(op("activate", 2, 1)).unwrap();
    assert_eq!(active["project_id"], "p-1");
    assert!(store.authorize(ID, 1, 1, "git.changes").is_err());
    assert_eq!(store.status_for(ID, OWNER).unwrap()["provisional"], true);
    ready(&mut store, 1, 1);
    assert_eq!(store.status_for(ID, OWNER).unwrap()["provisional"], false);
    assert!(
        store
            .status_for(ID, OWNER)
            .unwrap()
            .get("project_id")
            .is_none()
    );
    assert!(store.authorize(ID, 1, 1, "git.changes").is_ok());
    assert!(store.authorize(ID, 1, 1, "agent.draft").is_err());
    let next = store.stage(OWNER, stage(3, &permissions)).unwrap();
    assert_eq!(next["state"], "pending");
    assert!(next.get("project_id").is_none());
    let mut approve = op("approve", 4, 2);
    approve["project_id"] = json!("p-2");
    approve["grants"] = json!(permissions);
    assert_eq!(store.manage(approve).unwrap()["project_id"], "p-1");
    let revoked = store.manage(op("revoke", 5, 0)).unwrap();
    assert_eq!(revoked["state"], "pending");
    assert!(revoked.get("project_id").is_none());
    assert!(store.manage(op("activate", 5, 2)).is_err());
    assert!(store.manage(op("activate", 6, 2)).is_err());
    assert!(store.authorize(ID, 1, 1, "storage").is_err());
    assert!(store.authorize(ID, 1, 2, "storage").is_ok());
    assert!(store.authorize(ID, 1, 2, "git.changes").is_err());
    let rejected = store.manage(op("reject", 6, 2)).unwrap();
    assert_eq!(rejected["state"], "rejected");
    assert_eq!(rejected["generation"], 2);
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
fn private_source_and_durable_receipts_obey_scope_and_unshare() {
    let dir = home();
    let mut store = WidgetStore::open(dir.path()).unwrap();
    let mut initial = stage(0, &[]);
    let digest = "b".repeat(64);
    initial["request_digest"] = json!(digest);
    let accepted = store.stage(OWNER, initial.clone()).unwrap();
    assert!(store.read_for(ID, 1, "other").is_err());
    assert!(store.status_for(ID, "other").is_err());
    assert_eq!(store.catalog_for("other").unwrap()["items"], json!([]));
    assert!(store.stage("other", stage(1, &[])).is_err());
    let mut share = op("share", 1, 0);
    share["shared"] = json!(true);
    store.manage(share).unwrap();
    assert_eq!(
        store.catalog_for("other").unwrap()["items"]
            .as_array()
            .unwrap()
            .len(),
        1
    );
    assert!(store.read_for(ID, 1, "other").is_ok());
    let shared = stage(2, &[]);
    store.stage("other", shared.clone()).unwrap();
    let mut revoke = op("share", 3, 0);
    revoke["shared"] = json!(false);
    assert_eq!(store.manage(revoke).unwrap()["state"], "rejected");
    assert!(store.manage(op("activate", 4, 2)).is_err());
    assert!(store.stage("other", shared).is_err());
    drop(store);
    let mut store = WidgetStore::open(dir.path()).unwrap();
    assert_eq!(
        store.replay(OWNER, "edit-0", &digest).unwrap(),
        Some(accepted.clone())
    );
    assert_eq!(store.stage(OWNER, initial).unwrap(), accepted);
    assert!(store.replay("other", "edit-0", &digest).unwrap().is_none());
    assert!(store.replay(OWNER, "edit-0", "mismatch").is_err());
    assert_eq!(store.revision().unwrap(), 4);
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
    assert_eq!(store.stage(OWNER, proposal).unwrap()["state"], "pending");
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
    store.db.pragma_update(None, "user_version", 2).unwrap();
    drop(store);
    assert!(WidgetStore::open(dir.path()).is_err());
    fs::write(dir.path().join(DB), b"damaged").unwrap();
    assert!(WidgetStore::open(dir.path()).is_err());
}

#[test]
fn superseded_approval_and_protected_rollback_cannot_skip_review() {
    let dir = home();
    let mut store = WidgetStore::open(dir.path()).unwrap();
    store.stage(OWNER, stage(0, &["agent.draft"])).unwrap();
    let mut approve = op("approve", 1, 1);
    approve["grants"] = json!(["agent.draft"]);
    store.manage(approve).unwrap();
    store.stage(OWNER, stage(2, &["agent.draft"])).unwrap();
    assert!(store.manage(op("activate", 2, 1)).is_err());
    assert!(store.manage(op("activate", 3, 2)).is_err());
    let mut approve = op("approve", 3, 2);
    approve["grants"] = json!(["agent.draft"]);
    store.manage(approve).unwrap();
    store.manage(op("activate", 4, 2)).unwrap();
    ready(&mut store, 2, 1);
    store.stage(OWNER, stage(5, &[])).unwrap();
    store.manage(op("activate", 6, 3)).unwrap();
    let rollback = store.manage(op("rollback", 7, 2)).unwrap();
    assert_eq!(rollback["state"], "pending");
    assert!(store.manage(op("activate", 8, 2)).is_err());
    assert!(store.authorize(ID, 3, 2, "agent.draft").is_err());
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
    let mut approve = op("approve", 5, 3);
    approve["grants"] = json!(["agent.draft", "storage"]);
    store.manage(approve).unwrap();
    let next = store.manage(op("activate", 6, 3)).unwrap();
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
    assert!(store.manage(op("activate", 8, 3)).is_err());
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
    let mut approve = op("approve", 4, 2);
    approve["grants"] = json!(["agent.draft"]);
    store.manage(approve).unwrap();
    store.manage(op("activate", 5, 2)).unwrap();
    assert!(store.authorize(ID, 2, 3, "agent.draft").is_err());
    ready(&mut store, 2, 3);
    ready(&mut store, 2, 3);
    assert!(store.authorize(ID, 2, 3, "agent.draft").is_ok());
    assert_eq!(store.revision().unwrap(), 6);
    let item = store.manage(signal("runtime_error", 2, 3)).unwrap();
    assert_eq!(item["active"]["version"], 2);
    assert_eq!(item["generation"], 3);
    assert!(item["error"].is_string());
}

#[test]
fn startup_failure_never_revives_withdrawn_rights_or_discards_new_candidate() {
    let dir = home();
    let mut store = WidgetStore::open(dir.path()).unwrap();
    let permissions = ["storage", "nba.liveScores"];
    for (rev, version) in [(0, 1), (3, 2)] {
        store.stage(OWNER, stage(rev, &permissions)).unwrap();
        let mut approve = op("approve", rev + 1, version);
        approve["grants"] = json!(permissions);
        store.manage(approve).unwrap();
        store.manage(op("activate", rev + 2, version)).unwrap();
        if version == 1 {
            ready(&mut store, 1, 1)
        }
    }
    store.manage(op("revoke", 6, 0)).unwrap();
    assert!(store.manage(signal("runtime_error", 2, 2)).is_err());
    store.manage(op("disable", 7, 0)).unwrap();
    assert!(store.manage(signal("runtime_error", 2, 4)).is_err());
    assert!(store.manage(signal("live_ready", 2, 4)).is_err());
    store.manage(op("enable", 8, 0)).unwrap();
    store.stage(OWNER, stage(9, &permissions)).unwrap();
    assert!(store.manage(signal("live_ready", 2, 3)).is_err());
    let restored = store.manage(signal("runtime_error", 2, 5)).unwrap();
    assert_eq!(restored["active"]["version"], 1);
    assert_eq!(restored["candidate"]["version"], 3);
    assert_eq!(restored["state"], "pending");
    assert_eq!(restored["grants"], json!(["storage"]));
    assert!(store.authorize(ID, 1, 6, "nba.liveScores").is_err());
    assert!(store.authorize(ID, 1, 6, "storage").is_ok());
}

#[test]
fn regrant_reviews_exact_current_version_and_fresh_connector_binding() {
    let dir = home();
    let mut store = WidgetStore::open(dir.path()).unwrap();
    let permissions = ["jira.assigned", "git.changes", "storage"];
    store.stage(OWNER, stage(0, &permissions)).unwrap();
    let mut approve = op("approve", 1, 1);
    approve["grants"] = json!(permissions);
    approve["project_id"] = json!("project1");
    assert!(store.manage(approve.clone()).is_err());
    approve["_jira_binding"] = json!("not-a-pin");
    assert!(store.manage(approve.clone()).is_err());
    let pin = "c".repeat(64);
    approve["_jira_binding"] = json!(pin);
    store.manage(approve.clone()).unwrap();
    store.manage(op("activate", 2, 1)).unwrap();
    ready(&mut store, 1, 1);
    assert_eq!(store.jira_binding(ID, 1, 1).unwrap(), pin);
    assert!(!store.catalog().unwrap().to_string().contains(&pin));
    store.manage(op("revoke", 3, 0)).unwrap();
    assert!(store.jira_binding(ID, 1, 1).is_err());
    assert!(store.jira_binding(ID, 1, 2).is_err());
    assert!(store.manage(approve.clone()).is_err());
    store.manage(op("disable", 4, 0)).unwrap();
    approve["expected_revision"] = json!(5);
    approve["version"] = json!(2);
    assert!(store.manage(approve.clone()).is_err());
    approve["version"] = json!(1);
    approve["project_id"] = json!("project2");
    let replacement = "f".repeat(64);
    approve["_jira_binding"] = json!(replacement);
    let updated = store.manage(approve.clone()).unwrap();
    assert_eq!(updated["project_id"], "project2");
    assert_eq!(updated["enabled"], false);
    assert!(store.jira_binding(ID, 1, 4).is_err());
    store.manage(op("enable", 6, 0)).unwrap();
    assert_eq!(store.jira_binding(ID, 1, 5).unwrap(), replacement);
    assert!(store.jira_binding(ID, 1, 1).is_err());
    approve["expected_revision"] = json!(7);
    assert!(store.manage(approve.clone()).is_err());
    store.manage(op("revoke", 7, 0)).unwrap();
    store.stage(OWNER, stage(8, &["storage"])).unwrap();
    approve["expected_revision"] = json!(9);
    assert!(store.manage(approve.clone()).is_err());
    store.manage(op("activate", 9, 2)).unwrap();
    approve["expected_revision"] = json!(10);
    assert!(store.manage(approve).is_err());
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
    assert_eq!(store.catalog_for("other").unwrap()["items"], json!([]));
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

// Roll back to the verified code while hidden. Its new permissions are
// reviewed, but no live instance has yet confirmed them.
fn hidden_rollback(store: &mut WidgetStore) -> Value {
    let grants = ["storage", "git.changes", "jira.assigned"];
    let approve = |rev, scope: &str| {
        let mut request = op("approve", rev, 1);
        request["grants"] = json!(grants);
        request["project_id"] = json!(scope);
        request["_jira_binding"] = json!(scope.repeat(64));
        request
    };
    store.stage(OWNER, stage(0, &grants)).unwrap();
    store.manage(approve(1, "a")).unwrap();
    store.manage(op("activate", 2, 1)).unwrap();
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
    store.stage(OWNER, stage(3, &["storage"])).unwrap();
    store.manage(op("activate", 4, 2)).unwrap();
    store.manage(op("rollback", 5, 1)).unwrap();
    store.manage(approve(6, "b")).unwrap();
    let provisional = store.manage(op("activate", 7, 1)).unwrap();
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
    assert!(store.manage(signal("runtime_error", 1, 3)).is_err());
    let recovered = store.manage(signal("runtime_error", 3, 4)).unwrap();
    assert_eq!(recovered["active"]["version"], 1);
    assert_eq!(recovered["candidate"]["version"], 23);
    assert_eq!(recovered["grants"], json!(["storage"]));
    assert!(recovered.get("project_id").is_none());
    assert!(store.jira_binding(ID, 1, 5).is_err());
    assert!(store.authorize(ID, 1, 5, "git.changes").is_err());
    assert!(store.storage(ID, 1, 1, "storage.read", json!({})).is_err());
    drop(store);
    let mut store = WidgetStore::open(dir.path()).unwrap();
    assert_eq!(
        store.storage(ID, 1, 5, "storage.read", json!({})).unwrap(),
        saved
    );
    assert_eq!(store.read(ID, 1).unwrap()["source"], "export {}");
    assert!(
        store
            .storage(
                ID,
                1,
                5,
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
    let failed = store.manage(signal("runtime_error", 1, 3)).unwrap();
    assert!(failed.get("active").is_none());
    assert_eq!(failed["candidate"]["version"], 1);
    assert_eq!(failed["state"], "failed");
    assert_eq!(failed["grants"], json!([]));
    assert!(store.authorize(ID, 1, 4, "git.changes").is_err());
    assert!(store.manage(signal("live_ready", 1, 3)).is_err());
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
    let grants = ["nba.liveScores"];
    for (revision, version) in [(0, 1), (3, 2)] {
        let mut draft = stage(revision, &grants);
        if version == 2 {
            draft["manifest"]["surfaces"] = json!(["widget", "sidebar", "workspace"]);
        }
        store.stage(OWNER, draft).unwrap();
        let mut approve = op("approve", revision + 1, version);
        approve["grants"] = json!(grants);
        store.manage(approve).unwrap();
        store.manage(op("activate", revision + 2, version)).unwrap();
        if version == 1 {
            ready(&mut store, 1, 1);
            store.authorize(ID, 1, 1, "nba.liveScores").unwrap();
        }
    }

    // Move off Home and revoke access while the new version is still starting.
    let mut place = op("place", 6, 0);
    place["placements"] = json!(["workspace", "sidebar"]);
    store.manage(place).unwrap();
    store.manage(op("revoke", 7, 0)).unwrap();
    drop(store);

    let mut store = WidgetStore::open_existing(dir.path()).unwrap().unwrap();
    let current = store.status(ID).unwrap();
    assert_eq!(current["placements"], json!(["workspace", "sidebar"]));
    assert!(store.manage(signal("runtime_error", 2, 2)).is_err());
    assert!(store.manage(signal("live_ready", 2, 3)).is_err());
    let restored = store.manage(signal("runtime_error", 2, 4)).unwrap();
    assert_eq!(restored["active"]["version"], 1);
    assert_eq!(restored["placements"], json!(["sidebar"]));
    assert_eq!(restored["grants"], json!([]));
    assert!(store.authorize(ID, 1, 5, "nba.liveScores").is_err());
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
