//! Exercise the typed host against disposable, real filesystem profiles.
use multplx_host::{protocol::SettingsAction, settings, store::private_directory};
use serde_json::{Value, json};
use std::{
    fs,
    os::unix::fs::symlink,
    path::{Path, PathBuf},
};

#[path = "fixtures/reviewed_paths.rs"]
mod reviewed_paths;

struct Fixture {
    _tmp: tempfile::TempDir,
    root: PathBuf,
    profiles: PathBuf,
}

impl Fixture {
    fn new() -> Self {
        Self::with_temp(tempfile::tempdir().unwrap())
    }
    fn with_temp(tmp: tempfile::TempDir) -> Self {
        let root = tmp.path().canonicalize().unwrap().join("host");
        private_directory(&root).unwrap();
        let profiles = root.join("artifacts/providers");
        Self {
            _tmp: tmp,
            root,
            profiles,
        }
    }
    fn run(&self, body: Value) -> Result<Value, String> {
        let action: SettingsAction = serde_json::from_value(body).unwrap();
        settings::execute(&self.root, &self.profiles, &[], &action)
    }
    fn read(&self, kind: &str) -> Value {
        self.run(json!({"kind":kind})).unwrap()
    }
}

#[test]
fn defaults_use_role_fallback_preserve_explicit_provider_and_reject_stale_edits() {
    let f = Fixture::new();
    let initial = f.read("models");
    assert!(!f.root.join("artifacts").exists());
    let save = |d: Value| f.run(json!({"kind":"save_models","expected":initial,"defaults":d}));
    let next = json!({"worker":{"harness":"codex","model":"test-1","effort":"medium"}});
    save(next.clone()).unwrap();
    let saved = settings::selection(&f.root, "researcher", "").unwrap();
    assert_eq!(saved.provider, "codex");
    assert_eq!(saved.model.as_deref(), Some("test-1"));
    assert_eq!(saved.effort.as_deref(), Some("medium"));
    assert_eq!(
        settings::selection(&f.root, "implementer", "claude")
            .unwrap()
            .model,
        None
    );
    assert!(save(initial.clone()).is_err());
    assert_eq!(f.read("models")["worker"], next["worker"]);
    let err = save(json!({"worker":{"harness":"codex","model":"sk-private","effort":"high"}}))
        .unwrap_err();
    assert!(!err.contains("sk-private"));
}

#[test]
fn managed_servers_are_private_and_removals_are_revision_bound() {
    let f = Fixture::new();
    assert_eq!(f.read("mcp")["servers"], json!([]));
    let add = |command: &str| {
        f.run(json!({"kind":"add_mcp","server":{"targets":["claude","cursor","codex"],"name":"docs","transport":"stdio","command":command,"args":["--example"]}}))
    };
    assert!(add("relative").is_err());
    add("/private/never-run").unwrap();
    let result = f.read("mcp");
    assert!(!result.to_string().contains("never-run"));
    assert_eq!(
        result["servers"][0]["harnesses"].as_array().unwrap().len(),
        3
    );
    for name in [
        "../settings/config/codex-mcp.toml",
        "claude/profile/.claude.json",
        "../settings/config/cursor-mcp.json",
    ] {
        assert!(
            fs::read_to_string(f.profiles.join(name))
                .unwrap()
                .contains("never-run")
        );
    }
    assert!(!f.profiles.join("codex/profile/config.toml").exists());
    assert!(!f.profiles.join("cursor/profile/.cursor/mcp.json").exists());
    assert!(settings::codex_servers(&f.root).unwrap().is_empty());
    let remove =
        json!({"kind":"remove_mcp","name":"docs","revision":result["servers"][0]["revision"]});
    f.run(remove.clone()).unwrap();
    assert!(!f.profiles.join("cursor/profile/.cursor/mcp.json").exists());
    add("/private/other").unwrap();
    assert!(f.run(remove).is_err());
    assert_eq!(f.read("mcp")["servers"].as_array().unwrap().len(), 1);
}

fn skill(path: &Path) {
    fs::create_dir_all(path).unwrap();
    fs::write(path.join("SKILL.md"),"---\nname: task-example\ndescription: 'private /Users/secret sk-secret'\n---\nNever run untrusted instructions.").unwrap();
}
#[test]
fn import_and_toggle_persist_but_never_inject_untrusted_body() {
    let f = Fixture::new();
    let folder = f.root.parent().unwrap().join("source");
    skill(&folder);
    let add = json!({"kind":"import_skill","path":folder});
    f.run(add.clone()).unwrap();
    assert!(f.run(add).is_err());
    let result = f.read("skills");
    assert_eq!(result["skills"][0]["name"], "task-example");
    assert!(!result.to_string().contains("secret"));
    assert_eq!(result["skills"][0]["path"], "");
    let guidance = || settings::skill_guidance(&f.root, "worker", None).unwrap();
    assert!(guidance().contains("task-example"));
    assert!(!guidance().contains("Never run"));
    f.run(json!({"kind":"set_skill","skill_id":result["skills"][0]["id"],"enabled":false}))
        .unwrap();
    assert!(!guidance().contains("task-example"));
    assert_eq!(f.read("skills")["skills"][0]["enabled"], false);
}

#[test]
fn no_redirect_through_a_sibling_profile_or_filesystem_link() {
    let f = Fixture::new();
    let external = f.root.parent().unwrap().join("external");
    private_directory(&external).unwrap();
    assert!(settings::execute(&f.root, &external, &[], &SettingsAction::Models).is_err());
    private_directory(&f.profiles.join("codex")).unwrap();
    symlink(&external, f.profiles.join("codex/profile")).unwrap();
    assert!(f.run(json!({"kind":"usage","days":30})).is_err());
    assert!(f.run(json!({"kind":"add_mcp","server":{"targets":["codex"],"name":"docs","transport":"http","url":"https://example.org/mcp"}})).is_err());
    assert_eq!(fs::read_dir(external).unwrap().count(), 0);
}

#[test]
fn usage_aggregates_private_history_or_one_selected_export() {
    use time::{OffsetDateTime, format_description::well_known::Rfc3339};
    let f = Fixture::new();
    let sessions = f.profiles.join("codex/profile/sessions");
    private_directory(&sessions).unwrap();
    let now = OffsetDateTime::now_utc().format(&Rfc3339).unwrap();
    let row = json!({"timestamp":now,"type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":30,"output_tokens":20}}}});
    fs::write(sessions.join("secret.jsonl"), row.to_string()).unwrap();
    let normal = f.run(json!({"kind":"usage","days":30})).unwrap();
    assert_eq!(normal["providers"].as_array().unwrap().len(), 3);
    assert_eq!(normal["providers"][0]["daily"][0]["total_tokens"], 50);
    assert!(!normal.to_string().contains("secret"));
    let csv = f.root.parent().unwrap().join("secret.csv");
    fs::write(&csv,format!("Date,Input (w/ Cache Write),Input (w/o Cache Write),Cache Read,Output,Cost\n{now},1,2,3,4,0.01")).unwrap();
    let report = f
        .run(json!({"kind":"usage","days":30,"cursor_csv":csv}))
        .unwrap();
    assert_eq!(report["providers"].as_array().unwrap().len(), 1);
    assert_eq!(report["providers"][0]["id"], "cursor");
    assert!(!report.to_string().contains("secret"));
    assert!(f.run(json!({"kind":"usage","days":366})).is_err());
}

#[test]
fn explicit_skill_selection_is_bound_to_approved_content_and_checkout() {
    let f = Fixture::new();
    let project = f.root.parent().unwrap().join("checkout");
    let dir = project.join(".agents/skills/example");
    skill(&dir);
    let list = || {
        settings::execute(
            &f.root,
            &f.profiles,
            std::slice::from_ref(&project),
            &SettingsAction::Skills,
        )
        .unwrap()
    };
    let catalog = list();
    let row = &catalog["skills"][0];
    let selected = row["invocation"].as_str().unwrap().to_string();
    assert!(selected.ends_with("_task-example"));
    let refs = vec!["att_x".into(), selected.clone()];
    assert!(settings::file_refs(&f.root, None, &refs).is_err());
    let (files, selected_files) = settings::resolve_skills(&f.root, Some(&project), &refs).unwrap();
    assert_eq!(files, ["att_x"]);
    assert_eq!(selected_files.len(), 1);
    let body = std::str::from_utf8(&selected_files[0].bytes).unwrap();
    assert!(body.contains("Never run untrusted instructions."));
    assert!(!body.contains("sk-secret"));
    assert!(settings::file_refs(&f.root, Some(&project), &[format!("{selected}other")]).is_err());
    assert!(settings::file_refs(&f.root, Some(&project), &[selected.clone(), selected]).is_err());
    fs::write(
        dir.join("SKILL.md"),
        "---\nname: task-example\ndescription: replacement\n---\nChanged body",
    )
    .unwrap();
    assert!(settings::resolve_skills(&f.root, Some(&project), &refs).is_err());
    let refreshed = list()["skills"][0]["invocation"]
        .as_str()
        .unwrap()
        .to_string();
    settings::execute(
        &f.root,
        &f.profiles,
        std::slice::from_ref(&project),
        &SettingsAction::SetSkill {
            skill_id: row["id"].as_str().unwrap().into(),
            enabled: false,
        },
    )
    .unwrap();
    assert!(list()["skills"][0]["invocation"].is_null());
    assert!(settings::resolve_skills(&f.root, Some(&project), &[refreshed]).is_err());
}

#[test]
fn explicit_codex_enablement_checks_executable_fingerprint_and_activation_revision() {
    use std::os::unix::fs::PermissionsExt;
    let f = Fixture::with_temp(reviewed_paths::tempdir());
    let exe = f.root.parent().unwrap().join("never-execute");
    fs::write(&exe, b"inert fixture").unwrap();
    fs::set_permissions(&exe, fs::Permissions::from_mode(0o700)).unwrap();
    f.run(json!({"kind":"add_mcp","server":{"name":"local","command":exe,"args":[],"transport":"stdio","targets":["codex"]}})).unwrap();
    let row = || f.read("mcp")["servers"][0].clone();
    let revision = row()["revision"].clone();
    let review = || {
        f.run(json!({"kind":"review_mcp","name":"local","revision":revision}))
            .unwrap()
    };
    let toggle = |id: &Value, enabled| {
        f.run(json!({"kind":"set_mcp_enabled","name":"local","revision":id,"enabled":enabled}))
    };
    assert_eq!(row()["codexEnabled"], false);
    assert!(toggle(&revision, true).is_err());
    let stale = review();
    assert_eq!(stale["command"], json!(exe));
    assert!(stale["executable_sha256"].is_string());
    fs::write(&exe, "replacement").unwrap();
    assert!(toggle(&stale["revision"], true).is_err());
    toggle(&review()["revision"], true).unwrap();
    let current = row();
    assert_eq!(current["codexEnabled"], true);
    assert_ne!(current["revision"], revision);
    assert!(toggle(&revision, false).is_err());
    assert_eq!(settings::codex_servers(&f.root).unwrap().len(), 1);
    fs::write(&exe, "unreviewed replacement").unwrap();
    assert!(settings::codex_servers(&f.root).unwrap().is_empty());
    assert_eq!(row()["harnesses"][0]["status"], "conflict");
    toggle(&current["revision"], false).unwrap();
    assert_eq!(row()["codexEnabled"], false);
}

#[test]
fn active_discovery_is_bound_to_the_approved_revision() {
    use multplx_host::providers::McpStatus;
    let f = Fixture::new();
    f.run(json!({"kind":"add_mcp","server":{"name":"docs","url":"https://example.invalid/mcp","transport":"http","targets":["codex"],"enable_codex":true}})).unwrap();
    let mut inventory = f.read("mcp");
    let approved = settings::codex_servers(&f.root).unwrap();
    let make = |revision: String| McpStatus {
        name: "docs".into(),
        revision,
        status: "active".into(),
        tools: vec!["lookup".into(), "sk-forbidden".into(), "/private".into()],
    };
    settings::apply_mcp_status(&mut inventory, &[make("old".into())]);
    assert_eq!(
        inventory["servers"][0]["harnesses"][0]["status"],
        "configured"
    );
    settings::apply_mcp_status(&mut inventory, &[make(approved[0].revision.clone())]);
    assert_eq!(
        inventory["servers"][0]["harnesses"][0]["status"],
        "connected"
    );
    assert_eq!(inventory["servers"][0]["tools"], json!(["lookup"]));
    assert!(!inventory.to_string().contains("example.invalid"));
    assert!(!f.profiles.join("codex/profile/config.toml").exists());
}

#[test]
fn approved_legacy_entries_move_inactive_and_unowned_files_stay_untouched() {
    use multplx_core::mcp::{self, Provider};
    let f = Fixture::new();
    let legacy = f.profiles.join("codex/profile/config.toml");
    let receipt = f.root.join("artifacts/settings/config/mcp.json");
    private_directory(legacy.parent().unwrap()).unwrap();
    fs::write(&legacy, "# user preference\nmodel = 'keep'\n").unwrap();
    let body = json!({"name":"docs","url":"https://example.invalid/mcp","transport":"http","targets":["codex"]});
    mcp::manage(
        mcp::Action::Add,
        body.to_string().as_bytes(),
        &receipt,
        &[(Provider::Codex, legacy.clone())].into(),
    )
    .unwrap();
    let before = f.read("mcp")["servers"][0]["revision"].clone();
    settings::prepare_codex_profile(&f.root).unwrap();
    let after = fs::read_to_string(&legacy).unwrap();
    assert!(after.contains("model = 'keep'"));
    assert!(!after.contains("mcp_servers"));
    let moved = f.read("mcp");
    assert_eq!(moved["servers"][0]["revision"], before);
    assert_eq!(moved["servers"][0]["codexEnabled"], false);
    assert_eq!(moved["servers"][0]["harnesses"][0]["status"], "configured");
    assert!(settings::codex_servers(&f.root).unwrap().is_empty());
    let unknown = "[mcp_servers.other]\ncommand='/no/run'\n";
    fs::write(&legacy, unknown).unwrap();
    assert!(settings::prepare_codex_profile(&f.root).is_err());
    assert_eq!(fs::read_to_string(legacy).unwrap(), unknown);
}

fn change_skill(kind: &str, row: &Value) -> Value {
    json!({"kind":kind,"skill_id":row["id"],"revision":row["revision"]})
}

fn edit_skill(row: &Value, body: &str) -> Value {
    let mut action = change_skill("edit_skill", row);
    action["instructions"] = json!(body);
    action
}

#[test]
fn imported_skill_revisions_pin_use_preserve_headers_and_archive_only_the_private_copy() {
    let f = Fixture::new();
    let source = f.root.parent().unwrap().join("source");
    fs::create_dir_all(source.join("scripts")).unwrap();
    fs::write(source.join("scripts/side"), "asset").unwrap();
    let header = "\u{feff}---\r\nname: imported\r\ndescription: One\r\ndisable-model-invocation: true\r\n---  \r\n";
    let original = format!("{header}original\r\n");
    fs::write(source.join("SKILL.md"), &original).unwrap();
    let add = json!({"kind":"import_skill","path":source});
    f.run(add.clone()).unwrap();
    let row = || f.read("skills")["skills"][0].clone();
    let v1 = row();
    let invoke = |v: &Value| {
        settings::resolve_skills(
            &f.root,
            None,
            &[v["invocation"].as_str().unwrap().to_owned()],
        )
    };
    let detail = |v: &Value| f.run(change_skill("review_skill", v));
    assert_eq!(
        detail(&v1).unwrap(),
        json!({"instructions":"original\r\n","max_instruction_bytes":65536-header.len()})
    );
    assert!(invoke(&v1).is_ok());
    let remove = change_skill("remove_skill", &v1);
    for text in ["", "  ", "no\0", &"x".repeat(65537 - header.len())] {
        assert!(f.run(edit_skill(&v1, text)).is_err());
        assert_eq!(row(), v1);
    }
    for text in [
        "run service --api-key private-fixture",
        "run --token 'private-fixture'",
    ] {
        let error = f.run(edit_skill(&v1, text)).unwrap_err();
        assert!(!error.contains("private-fixture"));
        assert_eq!(row(), v1);
    }
    let updated = r#"updated body
/tools/api-key-helper --api-key "$MY_API_KEY" --token <placeholder>"#;
    let edit = edit_skill(&v1, updated);
    f.run(edit.clone()).unwrap();
    let v2 = row();
    assert_eq!(v2["id"], v1["id"]);
    assert_ne!(v2["revision"], v1["revision"]);
    assert!(detail(&v1).is_err());
    assert!(invoke(&v1).is_err());
    assert!(f.run(edit).is_err());
    assert!(f.run(remove).is_err());
    assert!(!v2.to_string().contains("updated body"));
    assert!(
        !settings::skill_guidance(&f.root, "worker", None)
            .unwrap()
            .contains("updated body")
    );
    assert!(String::from_utf8_lossy(&invoke(&v2).unwrap().1[0].bytes).ends_with(updated));
    let config = f.root.join("artifacts/settings/config");
    let copy = config.join("skills/imported");
    assert_eq!(
        fs::read_to_string(copy.join("SKILL.md")).unwrap(),
        format!("{header}{updated}")
    );
    assert_eq!(
        fs::read_to_string(copy.join("scripts/side")).unwrap(),
        "asset"
    );
    let toggle =
        |enabled: bool| f.run(json!({"kind":"set_skill","skill_id":v1["id"],"enabled":enabled}));
    toggle(false).unwrap();
    assert!(invoke(&v2).is_err());
    assert!(f.run(change_skill("remove_skill", &v2)).is_err());
    f.run(edit_skill(&row(), "changed while disabled")).unwrap();
    let disabled = row();
    assert_eq!(disabled["enabled"], false);
    assert!(disabled["invocation"].is_null());
    assert_eq!(
        detail(&disabled).unwrap()["instructions"],
        "changed while disabled"
    );
    let remove = change_skill("remove_skill", &disabled);
    f.run(remove.clone()).unwrap();
    assert_eq!(f.read("skills")["skills"], json!([]));
    assert!(f.run(remove.clone()).is_err());
    assert!(!copy.exists());
    assert_eq!(
        fs::read_to_string(source.join("SKILL.md")).unwrap(),
        original
    );
    let archived = fs::read_dir(config.join("skill-copies"))
        .unwrap()
        .map(|e| e.unwrap().path())
        .find(|p| p.is_dir())
        .unwrap();
    assert_eq!(
        fs::read_to_string(archived.join("scripts/side")).unwrap(),
        "asset"
    );
    assert_eq!(
        fs::read_to_string(archived.join("SKILL.md")).unwrap(),
        format!("{header}changed while disabled")
    );
    f.run(add).unwrap();
    assert_eq!(row()["enabled"], false);
    toggle(true).unwrap();
    assert!(f.run(remove).is_err());
    assert!(invoke(&v1).is_err());
    assert!(invoke(&row()).is_ok());
}

#[test]
fn skill_mutations_reject_legacy_observations_links_and_unrelated_data() {
    let f = Fixture::new();
    let source = f.root.parent().unwrap().join("source");
    skill(&source);
    let config = f.root.join("artifacts/settings/config");
    let copy = config.join("skills/task-example");
    f.run(json!({"kind":"import_skill","path":source.join("SKILL.md")}))
        .unwrap();
    let row = || f.read("skills")["skills"][0].clone();
    let first = row();
    let edit = edit_skill(&first, "unwanted");
    let remove = change_skill("remove_skill", &first);
    let reject = || {
        assert!(f.run(edit.clone()).is_err());
        assert!(f.run(remove.clone()).is_err());
    };
    let doc = copy.join("SKILL.md");
    let bytes = fs::read(&doc).unwrap();
    fs::write(copy.join("additional"), "outside authority").unwrap();
    reject();
    assert!(copy.join("additional").exists());
    fs::remove_file(copy.join("additional")).unwrap();
    symlink(&source, copy.join("nested")).unwrap();
    reject();
    fs::remove_file(copy.join("nested")).unwrap();
    let saved = config.join("prior");
    fs::rename(&doc, &saved).unwrap();
    reject();
    symlink(source.join("SKILL.md"), &doc).unwrap();
    reject();
    fs::remove_file(&doc).unwrap();
    fs::hard_link(source.join("SKILL.md"), &doc).unwrap();
    reject();
    fs::remove_file(&doc).unwrap();
    fs::write(&doc, &bytes).unwrap();
    assert!(row()["revision"].is_null());
    reject();
    fs::rename(&copy, config.join("legacy")).unwrap();
    symlink(&source, &copy).unwrap();
    reject();
    assert_eq!(fs::read(source.join("SKILL.md")).unwrap(), bytes);
    assert_eq!(fs::read(config.join("legacy/SKILL.md")).unwrap(), bytes);
    assert_eq!(fs::read(saved).unwrap(), bytes);
}

#[test]
fn only_one_writer_can_replace_a_reviewed_skill() {
    let f = Fixture::new();
    let source = f.root.parent().unwrap().join("source");
    skill(&source);
    f.run(json!({"kind":"import_skill","path":source})).unwrap();
    let first = &f.read("skills")["skills"][0];
    let barrier = std::sync::Barrier::new(2);
    let edit = |text| {
        barrier.wait();
        f.run(edit_skill(first, text))
    };
    let winner = std::thread::scope(|s| {
        let a = s.spawn(|| edit("one"));
        let b = edit("two");
        let a = a.join().unwrap();
        assert_ne!(a.is_ok(), b.is_ok());
        if a.is_ok() { "one" } else { "two" }
    });
    let row = &f.read("skills")["skills"][0];
    let result = f.run(change_skill("review_skill", row)).unwrap();
    assert_eq!(result["instructions"], winner);
}

#[test]
fn provider_entries_and_disabled_preferences_survive_archiving_an_import() {
    let f = Fixture::new();
    let source = f.root.parent().unwrap().join("source");
    skill(&source);
    let native = f.profiles.join("codex/profile/skills/.system/observed");
    private_directory(&native).unwrap();
    skill(&native);
    let original = fs::read(native.join("SKILL.md")).unwrap();
    let provider = f.read("skills")["skills"][0].clone();
    assert!(provider["revision"].is_null());
    f.run(json!({"kind":"set_skill","skill_id":provider["id"],"enabled":false}))
        .unwrap();
    f.run(json!({"kind":"import_skill","path":source})).unwrap();
    let owned = f.read("skills")["skills"][0].clone();
    let mut forged = change_skill("remove_skill", &owned);
    forged["skill_id"] = provider["id"].clone();
    assert!(f.run(forged).is_err());
    f.run(change_skill("remove_skill", &owned)).unwrap();
    let remaining = f.read("skills");
    assert_eq!(remaining["skills"].as_array().unwrap().len(), 1);
    assert_eq!(remaining["skills"][0]["id"], provider["id"]);
    assert_eq!(remaining["skills"][0]["enabled"], false);
    assert_eq!(fs::read(native.join("SKILL.md")).unwrap(), original);
}

#[test]
fn new_imports_must_fit_a_chat_selection_and_can_be_saved_at_the_limit() {
    let f = Fixture::new();
    let file = f.root.parent().unwrap().join("SKILL.md");
    let header = "---\nname: bounded\ndescription: Example\n---\n";
    let limit = 65536 - header.len();
    let add = || f.run(json!({"kind":"import_skill","path":file}));
    for body in ["a\0b", &"x".repeat(limit + 1)] {
        fs::write(&file, format!("{header}{body}")).unwrap();
        assert!(add().unwrap_err().contains("64 KiB"));
        assert_eq!(f.read("skills")["skills"], json!([]));
    }
    let body = "x".repeat(limit);
    fs::write(&file, format!("{header}{body}")).unwrap();
    add().unwrap();
    let row = &f.read("skills")["skills"][0];
    assert!(row["invocation"].is_string());
    let same = edit_skill(row, &body);
    f.run(same).unwrap();
    assert_eq!(&f.read("skills")["skills"][0], row);
    f.run(edit_skill(row, &"y".repeat(limit))).unwrap();
    assert_ne!(&f.read("skills")["skills"][0], row);
}

#[test]
fn managed_catalog_counts_omitted_names_without_overflowing_the_reply() {
    let mut inventory = json!({"servers":[], "warnings":[]});
    let mut observations = vec![];
    for index in 0..4 {
        let name = format!("server_{index}");
        inventory["servers"].as_array_mut().unwrap().push(json!({
            "name":name, "revision":"approved", "managed":true, "codexEnabled":true,
            "harnesses":[{"harness":"codex","status":"configured"}]
        }));
        observations.push(multplx_host::providers::McpStatus {
            name,
            revision: "approved".into(),
            status: "active".into(),
            tools: (0..6000).map(|i| format!("query_{i:055}")).collect(),
        });
    }
    settings::apply_mcp_status(&mut inventory, &observations);
    assert!(inventory.to_string().len() < multplx_host::protocol::MAX_FRAME_BYTES - 4096);
    let rows = inventory["servers"].as_array().unwrap();
    assert_eq!(rows[0]["tools"].as_array().unwrap().len(), 6000);
    assert!(
        rows.iter()
            .any(|r| r["tools"].as_array().unwrap().len() < 6000)
    );
    for row in rows {
        assert_eq!(row["tool_count"], 6000);
        assert_eq!(row["harnesses"][0]["status"], "connected");
    }
}
