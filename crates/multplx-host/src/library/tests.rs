use super::*;
use std::fs;

struct Fixture {
    _dir: tempfile::TempDir,
    root: PathBuf,
    user: PathBuf,
}

impl Fixture {
    fn new() -> Self {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap().join("workspace");
        crate::store::private_directory(&root).unwrap();
        let user = user_home(&root).unwrap();
        fs::create_dir(&user).unwrap();
        Self {
            _dir: dir,
            root,
            user,
        }
    }

    fn run(&self, action: Value) -> LibraryResult<Value> {
        execute(&self.root, None, &serde_json::from_value(action).unwrap())
    }

    fn scan(&self) -> Value {
        self.run(json!({"kind":"library_scan"})).unwrap()
    }
    fn list(&self) -> Value {
        self.run(json!({"kind":"library_list"})).unwrap()
    }
    fn save(&self, row: &Value, enabled: bool) -> LibraryResult<Value> {
        self.run(json!({"kind":"library_apply","choices":[choice(row,enabled)]}))
    }
    fn file(&self) -> PathBuf {
        self.root.join("artifacts/settings/tools-v1.json")
    }
}

fn skill(home: &Path, source: &str, name: &str, body: &str) -> PathBuf {
    let dir = home.join(format!(".{source}/skills/{name}"));
    fs::create_dir_all(&dir).unwrap();
    fs::write(
        dir.join("SKILL.md"),
        format!("---\nname: {name}\ndescription: Read the reference\n---\n{body}"),
    )
    .unwrap();
    fs::write(dir.join("guide.md"), "First edition").unwrap();
    dir
}

fn choice(row: &Value, enabled: bool) -> Value {
    json!({"id":row["id"],"revision":row["revision"],"providers":PROVIDERS,"roles":["researcher"],"enabled":enabled})
}

#[test]
fn reviewed_copy_revocation_and_replacement_survive_reopen() {
    let f = Fixture::new();
    let path = skill(&f.user, "claude", "sample", "Read guide.md");
    let row = f.scan()["items"][0].clone();
    assert!(!f.file().exists());
    assert_eq!(row["source"], "claude");
    assert!(!row.to_string().contains("First edition"));
    f.save(&row, true).unwrap();
    let pinned = f.list()["items"][0].clone();
    assert_eq!(pinned["enabled"], true);
    assert_ne!(pinned["revision"], row["revision"]);
    assert!(f.save(&row, true).is_err());
    for provider in PROVIDERS {
        let list = approved(&f.root, None, provider, "researcher").unwrap();
        assert_eq!(list.len(), 1);
        assert_eq!(pinned["revision"], list[0].revision);
        let Payload::Skill(skill) = &list[0].payload else {
            panic!()
        };
        assert_eq!(skill.references["guide.md"], "First edition");
        assert!(
            approved(&f.root, None, provider, "orchestrator")
                .unwrap()
                .is_empty()
        );
    }
    let original = fs::read(f.file()).unwrap();
    fs::write(path.join("guide.md"), "Second edition").unwrap();
    let changed = f.scan()["items"][0].clone();
    assert_eq!(changed["changed"], true);
    assert_eq!(changed["saved_enabled"], true);
    assert_eq!(changed["enabled"], false);
    assert_eq!(fs::read(f.file()).unwrap(), original);
    assert!(
        approved(&f.root, None, "cursor", "researcher")
            .unwrap()
            .is_empty()
    );
    assert!(f.save(&pinned, true).is_err());
    f.save(&changed, true).unwrap();
    let current = f.list()["items"][0].clone();
    assert_eq!(current["changed"], false);
    assert_eq!(current["enabled"], true);
    assert_eq!(
        skill_rows(&f.root, &[]).unwrap()[0].revision,
        current["revision"]
    );
    fs::remove_dir_all(&path).unwrap();
    let unavailable = f.list()["items"][0].clone();
    assert_eq!(unavailable["source"], "claude");
    assert!(unavailable["blocked"].is_string());
    f.save(&current, false).unwrap();
    assert_eq!(f.list()["items"][0]["saved_enabled"], false);
    assert!(
        fs::read_to_string(f.file())
            .unwrap()
            .contains("Second edition")
    );
    assert!(f.save(&current, true).is_err());
    let disabled = f.list()["items"][0].clone();
    f.run(json!({"kind":"library_remove","id":disabled["id"],"revision":disabled["revision"]}))
        .unwrap();
    assert_eq!(f.list()["items"], json!([]));
}

#[test]
fn conflicting_stale_and_forged_batches_never_partially_apply() {
    let f = Fixture::new();
    skill(&f.user, "codex", "guide", "Same copy.");
    skill(&f.user, "cursor", "guide", "Same copy.");
    let other = skill(&f.user, "claude", "guide", "Different variant.");
    let review = f.scan();
    assert_eq!(review["items"].as_array().unwrap().len(), 2);
    assert!(!review["warnings"].as_array().unwrap().is_empty());
    let a = choice(&review["items"][0], true);
    let b = choice(&review["items"][1], true);
    let save = |a: &Value, b: &Value| f.run(json!({"kind":"library_apply","choices":[a,b]}));
    assert!(save(&a, &a).is_err());
    assert!(save(&a, &b).is_err());
    let mut split = b.clone();
    split["providers"] = json!(["cursor"]);
    let mut first = a.clone();
    first["providers"] = json!(["claude"]);
    let mut forged = split.clone();
    forged["roles"] = json!(["admin"]);
    assert!(save(&first, &forged).is_err());
    fs::write(other.join("guide.md"), "Edited").unwrap();
    assert!(save(&first, &split).is_err());
    assert!(!f.file().exists());
    fs::write(other.join("guide.md"), "First edition").unwrap();
    save(&first, &split).unwrap();
    assert_eq!(f.list()["items"].as_array().unwrap().len(), 2);
}

#[test]
fn project_copies_require_the_registered_root() {
    let f = Fixture::new();
    let path = f.root.join("checkout");
    skill(&path, "agents", "local", "Project only.");
    let run = |v| {
        execute(
            &f.root,
            Some(Scope::new("project", &path, true)),
            &serde_json::from_value(v).unwrap(),
        )
    };
    let row =
        run(json!({"kind":"library_scan","project_id":"project"})).unwrap()["items"][0].clone();
    assert_eq!(row["project_id"], "project");
    assert!(f.save(&row, true).is_err());
    run(json!({"kind":"library_apply","project_id":"project","choices":[choice(&row,true)]}))
        .unwrap();
    assert_eq!(f.list()["items"], json!([]));
    assert!(
        approved(&f.root, None, "claude", "researcher")
            .unwrap()
            .is_empty()
    );
    assert!(
        approved(&f.root, Some(&f.user), "claude", "researcher")
            .unwrap()
            .is_empty()
    );
    assert_eq!(
        approved(&f.root, Some(&path), "claude", "researcher")
            .unwrap()
            .len(),
        1
    );
    let moved = f.root.join("other");
    fs::rename(&path, &moved).unwrap();
    let missing =
        run(json!({"kind":"library_list","project_id":"project"})).unwrap()["items"][0].clone();
    assert_eq!(missing["enabled"], false);
    assert!(missing["blocked"].is_string());
    run(json!({"kind":"library_apply","project_id":"project","choices":[choice(&missing,false)]}))
        .unwrap();
    let relocated = |v| {
        execute(
            &f.root,
            Some(Scope::new("project", &moved, true)),
            &serde_json::from_value(v).unwrap(),
        )
    };
    let previous =
        relocated(json!({"kind":"library_list","project_id":"project"})).unwrap()["items"][0]
            .clone();
    assert_eq!(previous["saved_enabled"], false);
    assert!(relocated(json!({"kind":"library_apply","project_id":"project","choices":[choice(&previous,true)]})).is_err());
    relocated(json!({"kind":"library_remove","project_id":"project","id":previous["id"],"revision":previous["revision"]})).unwrap();
    let fresh = relocated(json!({"kind":"library_scan","project_id":"project"})).unwrap()["items"]
        [0]
    .clone();
    assert_ne!(fresh["id"], row["id"]);
    relocated(
        json!({"kind":"library_apply","project_id":"project","choices":[choice(&fresh,true)]}),
    )
    .unwrap();
    assert_eq!(
        approved(&f.root, Some(&moved), "claude", "researcher")
            .unwrap()
            .len(),
        1
    );
    skill(&path, "agents", "local", "Project only.");
    assert!(
        approved(&f.root, Some(&path), "claude", "researcher")
            .unwrap()
            .is_empty()
    );
}

#[test]
fn service_approval_is_bound_to_a_single_configuration() {
    let f = Fixture::new();
    let dir = f.user.join(".codex");
    fs::create_dir(&dir).unwrap();
    let file = dir.join("config.toml");
    let source = "[mcp_servers.docs]\nurl='https://example.org/mcp'\nbearer_token_env_var='CATALOG_TEST_TOKEN'\n";
    fs::write(&file, source).unwrap();
    let row = f.scan()["items"][0].clone();
    assert_eq!(row["environment"], json!(["CATALOG_TEST_TOKEN"]));
    assert!(f.save(&row, true).is_err());
    let mut request = choice(&row, true);
    request["approve_environment"] = true.into();
    f.run(json!({"kind":"library_apply","choices":[request]}))
        .unwrap();
    let current = f.list()["items"][0].clone();
    let auth = || {
        auth_target(
            &f.root,
            current["id"].as_str().unwrap(),
            current["revision"].as_str().unwrap(),
        )
    };
    assert!(auth().is_ok());
    assert!(conflicts_bridge_codex(&f.root, "docs", &json!({})).unwrap());
    assert!(
        conflicts_bridge_codex(&f.root, "alias", &json!({"url":"https://example.org/mcp"}))
            .unwrap()
    );
    fs::write(&file, format!("{source}enabled=false\n")).unwrap();
    assert!(auth().is_err());
    assert_eq!(f.list()["items"][0]["disabled"], true);
    f.save(&current, false).unwrap();
    assert!(!conflicts_bridge_codex(&f.root, "docs", &json!({})).unwrap());
    fs::write(file, source).unwrap();
    assert_eq!(f.list()["items"][0]["enabled"], false);
}

#[test]
fn corrupt_or_linked_copies_fail_closed() {
    let f = Fixture::new();
    skill(&f.user, "codex", "safe", "Approved");
    let row = f.scan()["items"][0].clone();
    f.save(&row, true).unwrap();
    let original = fs::read_to_string(f.file()).unwrap();
    assert_eq!(fs::metadata(f.file()).unwrap().mode() & 0o777, 0o600);
    fs::write(f.file(), original.replace("Approved", "Tampered")).unwrap();
    assert!(disk::load(&f.root).is_err());
    let other = f.root.join("other");
    fs::rename(f.file(), &other).unwrap();
    std::os::unix::fs::symlink(&other, f.file()).unwrap();
    assert!(disk::load(&f.root).is_err());
    assert!(f.save(&row, true).is_err());
    assert_eq!(
        fs::read_to_string(other).unwrap(),
        original.replace("Approved", "Tampered")
    );
}

#[test]
fn scan_limit_never_hides_current_approvals() {
    let f = Fixture::new();
    skill(&f.user, "cursor", "tail", "Known copy");
    let row = f.scan()["items"][0].clone();
    f.save(&row, true).unwrap();
    for i in 0..258 {
        skill(&f.user, "codex", &format!("guide-{i}"), "A new copy");
    }
    let scan = f.scan();
    assert!(!scan["warnings"].as_array().unwrap().is_empty());
    let saved = &scan["items"][0];
    assert_eq!(saved["id"], row["id"]);
    assert_eq!(saved["enabled"], true);
    f.save(saved, false).unwrap();
    assert!(
        approved(&f.root, None, "cursor", "researcher")
            .unwrap()
            .is_empty()
    );
}

#[test]
fn new_origin_can_replace_an_unavailable_disabled_copy() {
    let f = Fixture::new();
    let original = skill(&f.user, "codex", "guide", "Same content");
    f.save(&f.scan()["items"][0], true).unwrap();
    fs::remove_dir_all(original).unwrap();
    f.save(&f.list()["items"][0], false).unwrap();
    skill(&f.user, "claude", "guide", "Same content");
    let row = f.scan()["items"][1].clone();
    assert_eq!(row["source"], "claude");
    assert_eq!(row["incompatible"], json!({}));
    f.save(&row, true).unwrap();
    let active = approved(&f.root, None, "claude", "researcher").unwrap();
    assert_eq!(active.len(), 1);
    assert_eq!(active[0].id, row["id"]);
}

#[test]
fn assigned_checkout_can_only_narrow_a_reviewed_grant() {
    let f = Fixture::new();
    let project = f.root.join("project");
    let worker = f.root.join("worker");
    fs::create_dir(&project).unwrap();
    skill(&f.user, "claude", "guide", "Personal copy");
    skill(&worker, "claude", "guide", "Unapproved worker override");
    f.save(&f.scan()["items"][0], true).unwrap();
    let read = || {
        approved_in_checkout(
            &f.root,
            Some(&project),
            Some(&worker),
            "claude",
            "researcher",
            None,
        )
        .unwrap()
    };
    let approved = read();
    assert_eq!(approved.len(), 1);
    let Payload::Skill(s) = &approved[0].payload else {
        panic!()
    };
    assert_eq!(s.instructions, "Personal copy");
    fs::write(
        worker.join(".claude/settings.json"),
        r#"{"disabledSkills":["guide"]}"#,
    )
    .unwrap();
    assert!(read().is_empty());
    assert_eq!(f.list()["items"][0]["enabled"], true);
}
