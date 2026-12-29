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

#[test]
fn on_demand_records_preserve_v1_bytes_and_never_inherit_startup() {
    // v1 revisions cover the serialized payload and the exact tuple below.
    // An extra null/default field would invalidate every pre-upgrade entry.
    for original in [
        r#"{"Skill":{"instructions":"guide","references":{"guide.md":"text"}}}"#,
        r#"{"Mcp":{"Stdio":{"command":"/bin/tool","args":[],"sha256":"test","env":{"A":"B"},"allow":null,"deny":[]}}}"#,
        r#"{"Mcp":{"Http":{"url":"https://example.org/mcp","bearer_env":"TOKEN","allow":null,"deny":[]}}}"#,
    ] {
        let payload: Payload = serde_json::from_str(original).unwrap();
        assert_eq!(serde_json::to_string(&payload).unwrap(), original);
        let copy = Candidate {
            payload: Some(payload),
            ..Default::default()
        };
        let mut record: Record = serde_json::from_value(json!({
            "project": null, "copy": copy, "providers": ["codex"], "roles":["implementer"],
            "enabled": true, "nonce":"old", "revision":""
        }))
        .unwrap();
        assert!(!record.autostart);
        let old = digest(&(
            "id",
            &record.project,
            &record.copy,
            &record.providers,
            &record.roles,
            true,
            "old",
        ))
        .unwrap();
        assert_eq!(record.digest("id").unwrap(), old);
        record.autostart = true;
        assert_ne!(record.digest("id").unwrap(), old);
    }
}

#[test]
fn runtime_values_require_consent_and_disappear_when_the_source_changes() {
    let f = Fixture::new();
    let dir = f.user.join(".codex");
    fs::create_dir(&dir).unwrap();
    let config = dir.join("config.toml");
    let secret = "synthetic-reviewed-value";
    let source = format!("[mcp_servers.local]\ncommand='true'\nenv={{API_KEY='{secret}'}}\n");
    fs::write(&config, &source).unwrap();
    let row = f.scan()["items"][0].clone();
    assert_eq!(row["source_values"], true);
    assert_eq!(row["local_stdio"], true);
    assert_eq!(row["autostart"], false);
    assert!(!row.to_string().contains(secret));
    assert!(f.save(&row, true).is_err());
    let mut request = choice(&row, true);
    request["approve_environment"] = true.into();
    request["autostart"] = true.into();
    f.run(json!({"kind":"library_apply","choices":[request]}))
        .unwrap();
    let current = f.list()["items"][0].clone();
    assert_eq!(current["autostart"], true);
    assert!(!current.to_string().contains(secret));
    assert!(!fs::read_to_string(f.file()).unwrap().contains(secret));
    let auth = || {
        auth_target(
            &f.root,
            current["id"].as_str().unwrap(),
            current["revision"].as_str().unwrap(),
        )
    };
    let Server::Stdio { literals, .. } = auth().unwrap() else {
        panic!()
    };
    assert!(literals.values().any(|v| v == secret));
    let agents = || approved(&f.root, None, "claude", "researcher").unwrap();
    let list = agents();
    assert!(list[0].autostart);
    let Payload::Mcp(Server::Stdio { literals, .. }) = &list[0].payload else {
        panic!()
    };
    assert!(literals.values().any(|v| v == secret));
    fs::write(config, source.replace(secret, "different")).unwrap();
    assert!(auth().is_err());
    assert!(agents().is_empty());
    assert_eq!(f.list()["items"][0]["autostart"], false);
    f.save(&current, false).unwrap();
    assert!(
        !disk::load(&f.root)
            .unwrap()
            .saved
            .values()
            .next()
            .unwrap()
            .autostart
    );
}

#[test]
fn remote_and_skill_imports_cannot_request_a_startup_process() {
    let f = Fixture::new();
    skill(&f.user, "codex", "guide", "Read guide.md");
    fs::write(
        f.user.join(".codex/config.toml"),
        "[mcp_servers.remote]\nurl='https://example.org/mcp'",
    )
    .unwrap();
    let scan = f.scan();
    let rows = scan["items"].as_array().unwrap();
    assert_eq!(rows.len(), 2);
    for row in rows {
        assert!(row["blocked"].is_null());
        assert_eq!(row["local_stdio"], false);
        let mut request = choice(row, true);
        request["autostart"] = true.into();
        assert!(
            f.run(json!({"kind":"library_apply","choices":[request]}))
                .is_err()
        );
    }
    assert!(!f.file().exists());
}

#[test]
fn linked_skill_add_retargets_identical_bytes_and_revokes_after_removal() {
    use std::os::unix::fs::symlink;
    let f = Fixture::new();
    let alias = f.user.join(".cursor/skills/guide");
    fs::create_dir_all(alias.parent().unwrap()).unwrap();
    let shared = |name: &str| {
        let path = f.user.join(name).join("guide");
        fs::create_dir_all(&path).unwrap();
        fs::write(
            path.join("SKILL.md"),
            "---\nname: guide\ndescription: Read this\n---\nUse this skill.",
        )
        .unwrap();
        path
    };
    let first = shared("personal-library");
    let second = shared("other-library");
    symlink(&first, &alias).unwrap();
    let row = f.scan()["items"][0].clone();
    assert_eq!(row["source"], "cursor");
    assert!(!row.to_string().contains("personal-library"));
    fs::remove_file(&alias).unwrap();
    symlink(&second, &alias).unwrap();
    assert!(f.save(&row, true).is_err());
    let fresh = f.scan()["items"][0].clone();
    assert_eq!(row["id"], fresh["id"]);
    assert_ne!(row["revision"], fresh["revision"]);
    f.save(&fresh, true).unwrap();
    let pinned = f.list()["items"][0].clone();
    let usable = || {
        approved(&f.root, None, "claude", "researcher")
            .unwrap()
            .len()
    };
    assert_eq!(usable(), 1);
    fs::remove_file(&alias).unwrap();
    symlink(&first, &alias).unwrap();
    assert_eq!(usable(), 0);
    assert_eq!(f.list()["items"][0]["changed"], true);
    fs::remove_file(&alias).unwrap();
    f.save(&pinned, false).unwrap();
    assert_eq!(f.list()["items"][0]["saved_enabled"], false);
    assert!(first.join("SKILL.md").exists() && second.join("SKILL.md").exists());
}

#[test]
fn old_entries_keep_manual_bindings_until_explicit_reapproval() {
    let f = Fixture::new();
    let dir = f.user.join(".codex");
    fs::create_dir(&dir).unwrap();
    let config = dir.join("config.toml");
    fs::write(
        &config,
        "[mcp_servers.docs]\nurl='https://example.org/mcp'\nbearer_token_env_var='DOCS_TOKEN'\n",
    )
    .unwrap();
    let apply = |row: &Value| {
        let mut request = choice(row, true);
        request["approve_environment"] = true.into();
        f.run(json!({"kind":"library_apply","choices":[request]}))
            .unwrap();
    };
    apply(&f.scan()["items"][0]);
    let mut old = disk::load(&f.root).unwrap();
    let (id, record) = old.saved.iter_mut().next().unwrap();
    record.copy.set_automatic_bindings(false);
    record.copy.detail = "example.org".into();
    record.copy.warnings = vec!["Previous wording".into()];
    record.revision = record.digest(id).unwrap();
    let original = record.revision.clone();
    disk::save(&f.root, &old).unwrap();

    for view in [f.list(), f.scan()] {
        let row = &view["items"][0];
        assert_eq!(row["enabled"], true);
        assert_eq!(row["changed"], false);
        assert_eq!(row["source_values"], false);
        assert_eq!(row["revision"], original);
        assert!(row["authentication"].is_string());
        assert!(f.save(row, true).is_err());
        assert_eq!(
            approved(&f.root, None, "cursor", "researcher")
                .unwrap()
                .len(),
            1
        );
    }
    apply(&f.list()["items"][0]);
    let updated = f.list();
    assert_eq!(updated["items"][0]["source_values"], true);
    assert_ne!(updated["items"][0]["revision"], original);
    fs::write(
        config,
        "[mcp_servers.docs]\nurl='https://example.org/new'\nbearer_token_env_var='DOCS_TOKEN'\n",
    )
    .unwrap();
    assert_eq!(f.list()["items"][0]["enabled"], false);
}

#[test]
fn old_all_role_grants_require_explicit_review_for_individual_threads() {
    let f = Fixture::new();
    skill(&f.user, "codex", "guide", "Read guide.md");
    fs::write(
        f.user.join(".codex/config.toml"),
        "[mcp_servers.remote]\nurl='https://example.invalid/mcp'",
    )
    .unwrap();
    // The previous All roles option saved these six explicit names.
    let legacy = [
        "orchestrator",
        "coordinator",
        "sub-orchestrator",
        "researcher",
        "implementer",
        "reviewer",
    ];
    let apply = |rows: &Value, roles: &[&str], enabled| {
        let choices = rows["items"]
            .as_array()
            .unwrap()
            .iter()
            .map(|row| {
                json!({"id":row["id"],"revision":row["revision"],"providers":["codex","cursor"],
                "roles":roles,"enabled":enabled})
            })
            .collect::<Vec<_>>();
        assert_eq!(choices.len(), 2);
        f.run(json!({"kind":"library_apply","choices":choices}))
            .unwrap();
    };
    let count = |provider, role| approved(&f.root, None, provider, role).unwrap().len();
    apply(&f.scan(), &legacy, true);
    let before = fs::read(f.file()).unwrap();
    for role in legacy {
        assert_eq!(count("cursor", role), 2);
    }
    assert_eq!(count("cursor", "worker"), 0);
    assert_eq!(fs::read(f.file()).unwrap(), before);

    // Switching off preserves the audience. Reapproval changes only what was reviewed.
    apply(&f.list(), &legacy, false);
    let disabled = f.list();
    assert!(
        disabled["items"]
            .as_array()
            .unwrap()
            .iter()
            .all(|r| r["roles"] == json!(legacy))
    );
    assert_eq!(count("cursor", "reviewer"), 0);
    let reviewed: Vec<_> = ROLES.into_iter().filter(|r| *r != "reviewer").collect();
    apply(&disabled, &reviewed, true);
    assert_eq!(count("cursor", "worker"), 2);
    assert_eq!(count("codex", "worker"), 2);
    assert_eq!(count("cursor", "reviewer"), 0);
    assert_eq!(count("claude", "worker"), 0);
}

#[test]
fn conversation_grant_never_becomes_a_role_wide_grant_on_reopen() {
    let f = Fixture::new();
    let dir = skill(&f.user, "agents", "personal", "read");
    let row = f.scan()["items"][0].clone();
    assert_eq!(row["source_path"], json!(dir.join("SKILL.md")));
    let mut selected = choice(&row, true);
    selected["conversation_id"] = json!("conversation-2");
    f.run(json!({"kind":"library_apply","choices":[selected]}))
        .unwrap();
    let saved = f.list()["items"][0].clone();
    assert_eq!(saved["conversation_id"], "conversation-2");
    assert!(
        !fs::read_to_string(f.file())
            .unwrap()
            .contains("source_path")
    );
    let for_chat = |chat| {
        approved_for_conversation(&f.root, None, None, "codex", "researcher", chat, None).unwrap()
    };
    assert!(for_chat(None).is_empty());
    assert!(for_chat(Some("conversation-1")).is_empty());
    assert_eq!(for_chat(Some("conversation-2")).len(), 1);
    assert!(
        approved_for_conversation(
            &f.root,
            None,
            None,
            "codex",
            "reviewer",
            Some("conversation-2"),
            None
        )
        .unwrap()
        .is_empty()
    );
    let mut wrong = choice(&saved, true);
    wrong["conversation_id"] = json!("../../elsewhere");
    assert!(
        f.run(json!({"kind":"library_apply","choices":[wrong]}))
            .is_err()
    );
    fs::write(dir.join("guide.md"), "new").unwrap();
    assert!(for_chat(Some("conversation-2")).is_empty());
    assert_eq!(f.list()["items"][0]["changed"], true);
}

#[test]
fn shared_skill_aliases_fold_only_equivalent_live_bundles_and_keep_reviewed_origins() {
    use std::os::unix::fs::symlink;
    let f = Fixture::new();
    let shared = skill(&f.user, "collection", "guide", "Read the guide.");
    let plugin = f.user.join(".codex/plugins/local/example");
    let plugin_link = plugin.join("skills/guide");
    let cursor_link = f.user.join(".cursor/skills/alias");
    let claude_link = f.user.join(".claude/skills");
    fs::create_dir_all(cursor_link.parent().unwrap()).unwrap();
    symlink(&shared, &cursor_link).unwrap();
    f.save(&f.scan()["items"][0], true).unwrap();
    let saved = f.list()["items"][0].clone();
    assert_eq!(saved["source"], "cursor");
    let agents = f.user.join(".agents/skills/guide");
    for (alias, target) in [
        (&plugin_link, shared.as_path()),
        (&agents, shared.as_path()),
        (&claude_link, shared.parent().unwrap()),
    ] {
        fs::create_dir_all(alias.parent().unwrap()).unwrap();
        symlink(target, alias).unwrap();
    }

    // The read-only discovery has four distinct policy and grant origins.
    // The settings view presents one reviewed choice and all search sources.
    assert_eq!(discovery::scan(&f.user, None).items.len(), 4);
    let first = f.scan();
    let rows = first["items"].as_array().unwrap();
    assert_eq!(rows.len(), 1, "{first}");
    let row = &rows[0];
    let mut sources = vec![row["source"].as_str().unwrap()];
    sources.extend(
        row["alternate_sources"]
            .as_array()
            .unwrap()
            .iter()
            .map(|v| v.as_str().unwrap()),
    );
    sources.sort_unstable();
    assert_eq!(sources, ["claude", "codex", "cursor", "shared"]);
    assert!(row["plugin"] == "example" || row["alternate_plugins"] == json!(["example"]));
    assert!(
        row["warnings"]
            .as_array()
            .unwrap()
            .iter()
            .any(|s| s.as_str().unwrap().contains("Identical copies"))
    );
    assert_eq!(row["id"], saved["id"]);
    for provider in PROVIDERS {
        let access = approved(&f.root, None, provider, "researcher").unwrap();
        assert_eq!(access.len(), 1);
        assert_eq!(access[0].id, saved["id"].as_str().unwrap());
    }
    let scan = f.scan();
    assert_eq!(scan["items"].as_array().unwrap().len(), 1);
    assert_eq!(scan["items"][0]["id"], saved["id"]);
    // A provider opt-out blocks the reviewed alias, never a substitution.
    let settings = f.user.join(".cursor/cli-config.json");
    fs::write(&settings, r#"{"skillOverrides":{"alias":"off"}}"#).unwrap();
    let scan = f.scan();
    assert_eq!(scan["items"].as_array().unwrap().len(), 2);
    assert_eq!(scan["items"][0]["id"], saved["id"]);
    assert_eq!(scan["items"][0]["disabled"], true);
    assert_eq!(scan["items"][1]["imported"], false);
    assert!(
        approved(&f.root, None, "claude", "researcher")
            .unwrap()
            .is_empty()
    );
    // Removing a link never redirects an existing grant to a lookalike.
    fs::remove_file(settings).unwrap();
    fs::remove_file(cursor_link).unwrap();
    let scan = f.scan();
    assert_eq!(scan["items"].as_array().unwrap().len(), 2);
    assert_eq!(scan["items"][0]["id"], saved["id"]);
    assert_eq!(scan["items"][0]["enabled"], false);
    assert_eq!(scan["items"][1]["imported"], false);
    assert!(
        approved(&f.root, None, "codex", "researcher")
            .unwrap()
            .is_empty()
    );
}

#[test]
fn distinct_metadata_and_saved_destinations_survive_deduplication_and_project_scan() {
    let f = Fixture::new();
    let first = skill(&f.user, "agents", "guide", "Read the guide.");
    let second = skill(&f.user, "codex", "guide", "Read the guide.");
    let alt = second.join("SKILL.md");
    let original = fs::read_to_string(first.join("SKILL.md")).unwrap();
    let updated = original.replace("name: guide", "name: guide\nmetadata:\n  version: 2");
    fs::write(&alt, &updated).unwrap();
    let scan = f.scan();
    assert_eq!(scan["items"].as_array().unwrap().len(), 2);
    let mut choices = Vec::new();
    for row in scan["items"].as_array().unwrap() {
        let mut dest = choice(row, true);
        dest["providers"] = if row["source"] == "shared" {
            json!(["claude"])
        } else {
            json!(["cursor"])
        };
        choices.push(dest);
    }
    f.run(json!({"kind":"library_apply","choices":choices}))
        .unwrap();
    fs::write(&alt, &original).unwrap();
    let scan = f.scan();
    let rows = scan["items"].as_array().unwrap();
    assert_eq!(rows.len(), 2);
    let changed = rows.iter().find(|r| r["changed"] == true).unwrap();
    assert_eq!(changed["providers"], json!(["cursor"]));
    assert!(
        approved(&f.root, None, "cursor", "researcher")
            .unwrap()
            .is_empty()
    );
    let mut renew = choice(changed, true);
    renew["providers"] = json!(["cursor"]);
    f.run(json!({"kind":"library_apply","choices":[renew]}))
        .unwrap();
    let project = f.root.join("project");
    skill(&project, "agents", "guide", "Read the guide.");
    let scoped = execute(
        &f.root,
        Some(Scope::new("project", &project, true)),
        &serde_json::from_value(json!({"kind":"library_scan","project_id":"project"})).unwrap(),
    )
    .unwrap();
    let rows = scoped["items"].as_array().unwrap();
    assert_eq!(rows.len(), 3);
    assert!(
        rows.iter()
            .any(|r| r["project_id"] == "project" && r["imported"] == false)
    );
    assert_eq!(
        rows.iter()
            .filter(|r| r["imported"] == true && r["enabled"] == true)
            .count(),
        2
    );
    let claude = approved(&f.root, None, "claude", "researcher").unwrap();
    let cursor = approved(&f.root, None, "cursor", "researcher").unwrap();
    assert_eq!((claude.len(), cursor.len()), (1, 1));
    assert_ne!(claude[0].id, cursor[0].id);
    assert!(
        approved(&f.root, None, "codex", "researcher")
            .unwrap()
            .is_empty()
    );
}

#[test]
fn embedded_secret_points_to_the_reviewed_helper_without_disclosing_its_contents() {
    let f = Fixture::new();
    let dir = skill(&f.user, "collection", "guide", "Use the helper.");
    let alias = f.user.join(".cursor/skills/guide");
    fs::create_dir_all(alias.parent().unwrap()).unwrap();
    std::os::unix::fs::symlink(&dir, &alias).unwrap();
    let helper = "scripts/query.py";
    fs::create_dir(dir.join("scripts")).unwrap();
    let input = "token = 'fixture-private-value'\n";
    fs::write(dir.join(helper), input).unwrap();
    let scan = f.scan();
    let row = &scan["items"][0];
    assert_eq!(row["source_path"], json!(alias.join(helper)));
    assert!(
        row["blocked"]
            .as_str()
            .unwrap()
            .contains("environment variable")
    );
    assert!(row["detail"].as_str().unwrap().contains(helper));
    assert!(!scan.to_string().contains("fixture-private-value"));
    assert!(!scan.to_string().contains(dir.to_str().unwrap()));
    assert!(f.save(row, true).is_err());
    assert!(!f.file().exists());
    assert_eq!(fs::read_to_string(dir.join(helper)).unwrap(), input);
    fs::write(dir.join(helper), "token = os.getenv('SERVICE_TOKEN')\n").unwrap();
    let refreshed = f.scan();
    let ready = &refreshed["items"][0];
    assert!(ready["blocked"].is_null());
    assert_eq!(ready["source_path"], json!(alias.join("SKILL.md")));
    assert_eq!(ready["enabled"], false);
    f.save(ready, true).unwrap();
}
