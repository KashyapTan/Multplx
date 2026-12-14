//! Exercise the typed host against disposable, real filesystem profiles.
use multplx_host::{protocol::SettingsAction, settings, store::private_directory};
use serde_json::{Value, json};
use std::{
    fs,
    os::unix::fs::symlink,
    path::{Path, PathBuf},
};

struct Fixture {
    _tmp: tempfile::TempDir,
    root: PathBuf,
    profiles: PathBuf,
}

impl Fixture {
    fn new() -> Self {
        let tmp = tempfile::tempdir().unwrap();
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
        "cursor/profile/.cursor/mcp.json",
    ] {
        assert!(
            fs::read_to_string(f.profiles.join(name))
                .unwrap()
                .contains("never-run")
        );
    }
    assert!(!f.profiles.join("codex/profile/config.toml").exists());
    assert!(settings::codex_servers(&f.root).unwrap().is_empty());
    let remove =
        json!({"kind":"remove_mcp","name":"docs","revision":result["servers"][0]["revision"]});
    f.run(remove.clone()).unwrap();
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
    let f = Fixture::new();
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
