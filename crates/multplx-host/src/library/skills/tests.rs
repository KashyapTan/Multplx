use super::*;
use std::fs::{self, Permissions};
use std::os::unix::fs::{PermissionsExt, symlink};
use std::path::PathBuf;

fn fixture(header: &str) -> (tempfile::TempDir, PathBuf) {
    let temp = tempfile::tempdir().unwrap();
    let dir = temp.path().canonicalize().unwrap().join("sample");
    fs::create_dir_all(dir.join("references")).unwrap();
    fs::write(
        dir.join(DOC),
        format!(
            "---\nname: sample\ndescription: A sample\n{header}---\nUse references/results.md."
        ),
    )
    .unwrap();
    fs::write(dir.join("references/results.md"), "Reviewed value.").unwrap();
    (temp, dir)
}

fn approved(item: Candidate) -> Approved {
    assert_eq!(item.blocked, None);
    Approved {
        id: "a".repeat(64),
        revision: item.fingerprint,
        name: item.name,
        summary: item.summary,
        manual: item.manual,
        payload: item.payload.unwrap(),
    }
}

#[test]
fn snapshot_read_never_follows_a_path_or_adopts_new_source_text() {
    let (_temp, dir) = fixture("metadata:\n  short-description: Hello\n");
    let item = approved(inspect(&dir));
    fs::write(dir.join("references/results.md"), "New text.").unwrap();
    assert_ne!(item.revision, inspect(&dir).fingerprint);
    let doc = read(&item, None).unwrap();
    assert_eq!(doc["text"], "Use references/results.md.");
    assert_eq!(doc["references"], json!(["references/results.md"]));
    assert_eq!(
        read(&item, Some("references/results.md")).unwrap()["text"],
        "Reviewed value."
    );
    for path in [
        "../sample/SKILL.md",
        "/etc/passwd",
        "references/../SKILL.md",
        "./SKILL.md",
        "references//results.md",
        "missing.md",
        "agents/openai.yaml",
    ] {
        assert!(read(&item, Some(path)).is_err());
    }
}

#[test]
fn explicit_only_grant_binds_every_file_and_never_unlocks_model_invocation() {
    for header in ["disable-model-invocation: true\n", ""] {
        let (_temp, dir) = fixture(header);
        fs::create_dir(dir.join("agents")).unwrap();
        fs::write(
            dir.join(POLICY),
            format!(
                "interface:\n  display_name: Test\npolicy:\n  allow_implicit_invocation: {}\n",
                !header.is_empty()
            ),
        )
        .unwrap();
        let item = approved(inspect(&dir));
        assert!(item.manual);
        assert!(read(&item, None).is_err());
        assert!(read(&item, Some("references/results.md")).is_err());
        let token = invocation(&item.id, &item.revision, &item.name);
        assert!(selected(&item, &format!("{token}x")).is_none());
        let file = selected(&item, &token).unwrap();
        let text = String::from_utf8(file.bytes).unwrap();
        assert!(text.contains("Reviewed value.") && text.contains("Use references/results.md."));
        assert!(!text.contains("allow_implicit_invocation"));
        fs::write(dir.join("references/results.md"), "Other value.").unwrap();
        assert!(selected(&approved(inspect(&dir)), &token).is_none());
    }
}

#[test]
fn nonportable_execution_and_access_controls_cannot_be_silently_dropped() {
    for directive in [
        "hooks: {}",
        "allowed-tools: Bash",
        "user-invocable: false",
        "context: fork",
        "paths: [private]",
        "disable-model-invocation: true\ndisable-model-invocation: false",
    ] {
        let (_temp, dir) = fixture(&format!("{directive}\n"));
        let item = inspect(&dir);
        assert!(
            item.blocked.is_some() && item.payload.is_none(),
            "{directive}"
        );
    }
    let (_temp, dir) = fixture("");
    fs::create_dir(dir.join("agents")).unwrap();
    fs::write(dir.join(POLICY), "dependencies:\n  tools: []").unwrap();
    assert!(inspect(&dir).blocked.is_some());
}

#[test]
fn only_regular_bounded_plain_text_is_copied() {
    for path in [
        ".env",
        "plugin.json",
        "run.sh",
        "hooks.json",
        "server.js",
        ".claude-plugin",
        "references/key.pem",
    ] {
        let (_temp, dir) = fixture("");
        fs::write(dir.join(path), "Never include this.").unwrap();
        assert!(inspect(&dir).payload.is_none(), "{path}");
    }
    let (_temp, dir) = fixture("");
    let file = dir.join("references/results.md");
    for input in [
        "bad\0text",
        "token=supersecret",
        "password: supersecret",
        r#"{"private_token": "supersecret"}"#,
        "#!/bin/sh",
        "!`echo command`",
        &"a".repeat(64 * 1024),
    ] {
        fs::write(&file, input).unwrap();
        let item = inspect(&dir);
        assert!(item.payload.is_none());
        assert!(
            !serde_json::to_string(&item)
                .unwrap()
                .contains("supersecret")
        );
    }
    fs::write(&file, "Ordinary").unwrap();
    fs::set_permissions(&file, Permissions::from_mode(0o700)).unwrap();
    assert!(inspect(&dir).payload.is_none());
    fs::remove_file(&file).unwrap();
    symlink(dir.join(DOC), &file).unwrap();
    assert!(inspect(&dir).payload.is_none());
    fs::remove_file(&file).unwrap();
    fs::hard_link(dir.join(DOC), &file).unwrap();
    assert!(inspect(&dir).payload.is_none());
}

#[test]
fn reviewed_project_skill_supersedes_legacy_handles_and_launch_hints() {
    use crate::protocol::{LibraryChoice, SettingsAction};
    use crate::{library, settings};
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let workspace = root.join("workspace");
    let project = root.join("project");
    let worker = root.join("worker");
    crate::store::private_directory(&workspace).unwrap();
    fs::create_dir(workspace.join("test-user")).unwrap();
    for path in [&project, &worker] {
        let folder = path.join(".agents/skills/reviewed");
        fs::create_dir_all(&folder).unwrap();
        fs::write(
            folder.join(DOC),
            "---\nname: reviewed\ndescription: Example\n---\nReviewed body.",
        )
        .unwrap();
    }
    let registration = library::Scope::new("repo", &project, true);
    let list = || {
        settings::execute(
            &workspace,
            &workspace.join("artifacts/providers"),
            std::slice::from_ref(&project),
            &SettingsAction::Skills,
        )
        .unwrap()
    };
    let legacy = list()["skills"][0]["invocation"]
        .as_str()
        .unwrap()
        .to_owned();
    let config = project.join(".codex/config.toml");
    fs::create_dir(project.join(".codex")).unwrap();
    fs::write(
        &config,
        "[[skills.config]]\nname='reviewed'\nenabled=false\n",
    )
    .unwrap();
    assert_eq!(list()["skills"], json!([]));
    assert!(
        settings::resolve_skills(&workspace, Some(&project), std::slice::from_ref(&legacy))
            .is_err()
    );
    fs::remove_file(config).unwrap();
    let agent = project.join(".agents/skills/reviewed/agents");
    fs::create_dir(&agent).unwrap();
    fs::write(
        agent.join("openai.yaml"),
        "policy:\n  allow_implicit_invocation: false\n",
    )
    .unwrap();
    assert_eq!(list()["skills"][0]["explicitOnly"], true);
    assert!(
        !settings::skill_guidance(&workspace, "researcher", Some(&project))
            .unwrap()
            .contains("reviewed")
    );
    fs::remove_file(agent.join("openai.yaml")).unwrap();
    let scan = library::execute(
        &workspace,
        Some(registration.clone()),
        &SettingsAction::LibraryScan {
            project_id: Some("repo".into()),
        },
    )
    .unwrap();
    let item = &scan["items"][0];
    library::execute(
        &workspace,
        Some(registration),
        &SettingsAction::LibraryApply {
            project_id: Some("repo".into()),
            choices: vec![LibraryChoice {
                id: item["id"].as_str().unwrap().into(),
                revision: item["revision"].as_str().unwrap().into(),
                providers: vec!["codex".into()],
                roles: vec!["researcher".into()],
                enabled: true,
                approve_environment: false,
            }],
        },
    )
    .unwrap();
    let current = list();
    assert_eq!(current["skills"].as_array().unwrap().len(), 1);
    assert_eq!(current["skills"][0]["source"], "library");
    assert!(settings::resolve_skills(&workspace, Some(&project), &[legacy]).is_err());
    assert!(
        !settings::checkout_guidance(&workspace, "implementer", Some(&worker), Some(&project))
            .unwrap()
            .contains("reviewed")
    );
    assert_eq!(
        library::approved(&workspace, Some(&project), "codex", "researcher")
            .unwrap()
            .len(),
        1
    );
    let approved = |path: &Path| {
        library::approved_in_checkout(
            &workspace,
            Some(&project),
            Some(path),
            "codex",
            "researcher",
            item["id"].as_str(),
        )
    };
    let other = root.join("other-worker");
    fs::create_dir(&other).unwrap();
    assert_eq!(approved(&worker).unwrap().len(), 1);
    fs::create_dir(worker.join(".codex")).unwrap();
    fs::write(
        worker.join(".codex/config.toml"),
        "[[skills.config]]\npath='.agents/skills/reviewed/SKILL.md'\nenabled=false\n",
    )
    .unwrap();
    assert!(approved(&worker).unwrap().is_empty());
    assert_eq!(approved(&other).unwrap().len(), 1);
    assert!(
        library::approved(&workspace, None, "codex", "researcher")
            .unwrap()
            .is_empty()
    );
}

#[test]
fn legacy_personal_import_respects_worktree_deny_without_global_disable() {
    use crate::protocol::SettingsAction;
    use crate::settings;
    let (temp, source) = fixture("");
    let base = temp.path().canonicalize().unwrap();
    let root = base.join("workspace");
    crate::store::private_directory(&root).unwrap();
    let call =
        |action| settings::execute(&root, &root.join("artifacts/providers"), &[], &action).unwrap();
    call(SettingsAction::ImportSkill {
        path: source.to_str().unwrap().into(),
    });
    let token = call(SettingsAction::Skills)["skills"][0]["invocation"]
        .as_str()
        .unwrap()
        .to_owned();
    let registered = base.join("project");
    let first = base.join("first");
    let second = base.join("second");
    fs::create_dir(&registered).unwrap();
    fs::create_dir_all(first.join(".claude")).unwrap();
    fs::create_dir(&second).unwrap();
    let select = |checkout: &Path| {
        settings::resolve_in_checkout(
            &root,
            Some(checkout),
            Some(&registered),
            std::slice::from_ref(&token),
        )
    };
    assert!(select(&first).is_ok());
    fs::write(
        first.join(".claude/settings.local.json"),
        r#"{"disabledSkills":["sample"]}"#,
    )
    .unwrap();
    assert!(select(&first).is_err());
    assert!(select(&second).is_ok());
    assert_eq!(call(SettingsAction::Skills)["skills"][0]["enabled"], true);
}
