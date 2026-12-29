use super::*;
use serde_json::json;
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
        autostart: false,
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
    let doc = read(&Bundles::default(), &item, None).unwrap();
    assert_eq!(doc["text"], "Use references/results.md.");
    assert_eq!(doc["references"], json!(["references/results.md"]));
    assert_eq!(
        read(&Bundles::default(), &item, Some("references/results.md")).unwrap()["text"],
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
        assert!(read(&Bundles::default(), &item, Some(path)).is_err());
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
        assert!(read(&Bundles::default(), &item, None).is_err());
        assert!(read(&Bundles::default(), &item, Some("references/results.md")).is_err());
        let token = invocation(&item.id, &item.revision, &item.name);
        assert!(selected(Delivery::Submit(None), &item, &format!("{token}x")).is_none());
        let file = selected(Delivery::Submit(None), &item, &token).unwrap();
        let text = String::from_utf8(file.bytes).unwrap();
        assert!(text.contains("Reviewed value.") && text.contains("Use references/results.md."));
        assert!(!text.contains("allow_implicit_invocation"));
        fs::write(dir.join("references/results.md"), "Other value.").unwrap();
        assert!(selected(Delivery::Submit(None), &approved(inspect(&dir)), &token).is_none());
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
        "hooks.json",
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
        "!`echo command`",
        &"a".repeat(2 * 1024 * 1024),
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
    assert!(inspect(&dir).detail.contains("results.md (executable)"));
    fs::set_permissions(&file, Permissions::from_mode(0o4700)).unwrap();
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
                conversation_id: None,
                id: item["id"].as_str().unwrap().into(),
                revision: item["revision"].as_str().unwrap().into(),
                providers: vec!["codex".into()],
                roles: vec!["researcher".into()],
                enabled: true,
                approve_environment: false,
                approve_env_file: None,
                autostart: false,
            }],
        },
    )
    .unwrap();
    let current = list();
    assert_eq!(current["skills"].as_array().unwrap().len(), 1);
    assert_eq!(current["skills"][0]["source"], "library");
    assert!(settings::resolve_skills(&workspace, Some(&project), &[legacy]).is_err());
    assert!(
        !settings::checkout_guidance(
            &workspace,
            "implementer",
            Some(&worker),
            Some(&project),
            false
        )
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
            Delivery::Validate,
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

#[test]
fn reviewed_helpers_are_files_at_use_and_expire_with_access() {
    let (_temp, dir) = fixture("environments:\n  - local\ncustom-field:\n  platforms: [macOS]\n");
    let credential = dir.with_file_name("external-input");
    fs::write(&credential, "fixture-only\n").unwrap();
    let marker = dir.with_file_name("invoked");
    let helper = dir.join("scripts/query");
    fs::create_dir(dir.join("scripts")).unwrap();
    let script = format!(
        "#!/bin/sh\nset -eu\ncd \"$(dirname \"$0\")/..\"\nread -r answer < '{}'\ntest -n \"$answer\"\ncat 'references/01 - check.sql' > '{}'\n",
        credential.display(),
        marker.display()
    );
    fs::write(&helper, &script).unwrap();
    fs::set_permissions(&helper, Permissions::from_mode(0o755)).unwrap();
    fs::write(
        dir.join("scripts/query.py"),
        "from support import run\nrun()\n",
    )
    .unwrap();
    fs::write(dir.join("scripts/support.py"), "def run():\n    pass\n").unwrap();
    fs::write(dir.join("references/01 - check.sql"), "SELECT 1;").unwrap();
    fs::write(
        dir.join(".env.example"),
        "DB_TOKEN=YOUR_TOKEN_HERE\nDB_PASSWORD=\n",
    )
    .unwrap();
    let candidate = inspect(&dir);
    assert_eq!(candidate.blocked, None);
    assert!(candidate.detail.contains("scripts/query (executable)"));
    assert!(
        candidate
            .warnings
            .iter()
            .any(|s| s.contains("Provider permissions"))
    );
    assert!(
        !serde_json::to_string(&candidate)
            .unwrap()
            .contains("fixture-only")
    );
    let saved = serde_json::to_string(&candidate).unwrap();
    assert!(!saved.contains("external-input") && !saved.contains("from support import"));
    let item = approved(candidate);
    let token = invocation(&item.id, &item.revision, &item.name);
    assert!(selected(Delivery::Validate, &item, &token).is_some());
    assert!(selected(Delivery::Submit(None), &item, &token).is_none());
    assert!(!marker.exists());

    let access = Bundles::default();
    let doc = read(&access, &item, None).unwrap();
    let staged = PathBuf::from(doc["skill_directory"].as_str().unwrap());
    assert_ne!(staged, dir);
    assert_eq!(fs::metadata(&staged).unwrap().mode() & 0o777, 0o700);
    assert_eq!(
        fs::read(staged.join(DOC)).unwrap(),
        fs::read(dir.join(DOC)).unwrap()
    );
    assert_eq!(
        fs::read(staged.join("scripts/support.py")).unwrap(),
        fs::read(dir.join("scripts/support.py")).unwrap()
    );
    assert_eq!(
        fs::read_to_string(staged.join("scripts/query")).unwrap(),
        script
    );
    assert_eq!(
        fs::metadata(staged.join("scripts/query")).unwrap().mode() & 0o777,
        0o500
    );
    assert_eq!(doc["executables"], json!(["scripts/query"]));
    let helper_ref = read(&access, &item, Some("scripts/query")).unwrap();
    assert!(helper_ref["text"].is_null());
    assert_eq!(
        read(&access, &item, Some("references/01 - check.sql")).unwrap()["text"],
        "SELECT 1;"
    );
    let attachment = selected(Delivery::Submit(Some(&access)), &item, &token).unwrap();
    let message = String::from_utf8(attachment.bytes).unwrap();
    assert!(message.contains(staged.to_str().unwrap()));
    for text in [doc.to_string(), helper_ref.to_string(), message] {
        for private in [
            "external-input",
            "fixture-only",
            "read -r answer",
            "from support import",
        ] {
            assert!(!text.contains(private));
        }
    }
    assert!(!marker.exists());
    // Stand in for an authorized provider command. No host operation above ran it.
    assert!(
        std::process::Command::new(staged.join("scripts/query"))
            .status()
            .unwrap()
            .success()
    );
    assert_eq!(fs::read_to_string(marker).unwrap(), "SELECT 1;");
    fs::set_permissions(&helper, Permissions::from_mode(0o644)).unwrap();
    assert_ne!(item.revision, inspect(&dir).fingerprint);
    let other = Bundles::default();
    let second = read(&other, &item, None).unwrap();
    let independent = PathBuf::from(second["skill_directory"].as_str().unwrap());
    assert_ne!(independent, staged);
    drop(other);
    assert!(!independent.exists());
    fs::remove_file(staged.join("scripts/query")).unwrap();
    symlink(&credential, staged.join("scripts/query")).unwrap();
    assert!(read(&access, &item, None).is_err());
    access.revoke(&crate::protocol::SettingsAction::LibraryRemove {
        id: item.id.clone(),
        revision: item.revision.clone(),
        project_id: None,
    });
    assert!(!staged.exists());
    assert!(read(&access, &item, None).is_err());
    assert!(credential.exists());
}

#[test]
fn illustrative_values_are_not_permission_to_copy_credentials() {
    let (_temp, dir) = fixture("");
    let file = dir.join(DOC);
    let doc = fs::read_to_string(&file).unwrap();
    for example in [
        "TOKEN=<your-token>",
        "API_KEY=$KEY",
        "Authorization: Bearer $TOKEN",
        "password: '{{password}}'",
        "TOKEN=$(cat \"$INPUT_FILE\")",
        "secret = os.getenv('AUTH')",
        r#"/tools/api-key-helper --api-key "$MY_API_KEY" --token '<placeholder>'"#,
        "run --api_key ${env:API_KEY} --client-secret \"{{secret}}\"",
        "run --access-token $(security find-generic-password -s service -w)",
        "run --api-key-file /tools/api-key-helper",
        r#"["run", "--api-key", "$MY_API_KEY"]"#,
    ] {
        fs::write(&file, format!("{doc}\n{example}")).unwrap();
        assert_eq!(inspect(&dir).blocked, None, "{example}");
    }
    for example in [
        "TOKEN=<placeholder>\nTOKEN=forbidden",
        "api_key: forbidden",
        "API-KEY=\"forbidden\"",
        "Password: |\n  forbidden",
        r#"{"unrelated":1, "access_token":"forbidden"}"#,
        "example=ok&token=forbidden",
        "Authorization: Bearer forbidden",
        "ghp_forbidden",
        "https://user:forbidden@host",
        "run --api-key forbidden",
        "run --apiToken forbidden",
        "run --api-key $MY_API_KEY]forbidden",
        r#"["run", "--api-key", "forbidden"]"#,
        "run --api_key 'forbidden'",
        "run --API-KEY\t\"forbidden\"",
        "run --auth-token ${env:API_KEY:-forbidden}",
        "run --api-key $MY_API_KEY --client-secret forbidden",
        r#"run --api-key "$MY_API_KEY"forbidden"#,
        r#"run --api-key "$MY_API_KEY forbidden""#,
    ] {
        fs::write(&file, format!("{doc}\n{example}")).unwrap();
        let candidate = inspect(&dir);
        assert_eq!(candidate.blocked.as_deref(), Some(PRIVACY), "{example}");
        assert!(candidate.payload.is_none());
        assert!(
            !serde_json::to_string(&candidate)
                .unwrap()
                .contains("forbidden")
        );
    }
    fs::write(&file, doc).unwrap();
    let helper = dir.join("reader.py");
    for content in [
        "password = Path('/tmp/fixture/path').read_text().strip()",
        "password = config['password']",
        "password = credentials.get('password')",
        "password = open(path).read()",
        r#"assert Path(".env.example").read_text() == "API_TOKEN=\n""#,
    ] {
        fs::write(&helper, content).unwrap();
        let item = inspect(&dir);
        assert_eq!(item.blocked, None, "{content}");
        assert!(!serde_json::to_string(&item).unwrap().contains(content));
    }
    for content in [
        "password = 'forbidden'",
        "password = config.get('value', 'forbidden')",
        "password = config['value'] or 'forbidden'",
    ] {
        fs::write(&helper, content).unwrap();
        assert_eq!(inspect(&dir).blocked.as_deref(), Some(PRIVACY));
    }
    fs::remove_file(helper).unwrap();
    fs::write(dir.join(".env.example"), "PASSWORD=forbidden").unwrap();
    assert_eq!(inspect(&dir).blocked.as_deref(), Some(PRIVACY));
}

#[test]
fn binary_assets_are_hashed_in_review_and_recovered_only_for_an_approved_read() {
    use crate::{
        library,
        protocol::{LibraryChoice, SettingsAction},
    };
    use base64::{Engine as _, engine::general_purpose::STANDARD};
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path().canonicalize().unwrap().join("workspace");
    crate::store::private_directory(&home).unwrap();
    let dir = home.join("test-user/.codex/skills/report");
    fs::create_dir_all(dir.join("assets")).unwrap();
    fs::create_dir_all(dir.join("templates")).unwrap();
    fs::write(dir.join(DOC),"---\nname: report\ndescription: Report\n---\nRender templates/report.html with assets/pixel.png.").unwrap();
    fs::write(
        dir.join("templates/report.html"),
        "<img src='../assets/pixel.png'>",
    )
    .unwrap();
    let pixel = STANDARD.decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=").unwrap();
    let png = dir.join("assets/pixel.png");
    fs::write(&png, &pixel).unwrap();
    let scan = library::execute(
        &home,
        None,
        &SettingsAction::LibraryScan { project_id: None },
    )
    .unwrap();
    let row = &scan["items"][0];
    assert_eq!(row["blocked"], serde_json::Value::Null);
    assert!(row["detail"].as_str().unwrap().contains("pixel.png"));
    let id = row["id"].as_str().unwrap();
    library::execute(
        &home,
        None,
        &SettingsAction::LibraryApply {
            project_id: None,
            choices: vec![LibraryChoice {
                conversation_id: None,
                id: id.into(),
                revision: row["revision"].as_str().unwrap().into(),
                providers: vec!["codex".into(), "cursor".into(), "claude".into()],
                roles: vec!["implementer".into()],
                enabled: true,
                approve_environment: false,
                approve_env_file: None,
                autostart: false,
            }],
        },
    )
    .unwrap();
    let saved = fs::read_to_string(home.join("artifacts/settings/tools-v1.json")).unwrap();
    assert!(!saved.contains("asset_bytes"));
    assert!(saved.contains(&format!("{:x}", Sha256::digest(&pixel))));
    let approved = |provider| {
        library::approved_in_checkout(&home, None, None, provider, "implementer", Some(id)).unwrap()
    };
    for provider in ["claude", "codex", "cursor"] {
        let items = approved(provider);
        let bundles = Bundles::default();
        let response = read(&bundles, &items[0], Some("assets/pixel.png")).unwrap();
        assert!(response["text"].is_null());
        let root = PathBuf::from(response["skill_directory"].as_str().unwrap());
        assert_eq!(fs::read(root.join("assets/pixel.png")).unwrap(), pixel);
        assert_eq!(
            fs::read_to_string(root.join("templates/report.html")).unwrap(),
            "<img src='../assets/pixel.png'>"
        );
    }
    let mut changed = pixel.clone();
    changed.push(1);
    fs::write(&png, changed).unwrap();
    assert!(approved("claude").is_empty());
    fs::write(&png, &pixel).unwrap();
    fs::set_permissions(&png, Permissions::from_mode(0o700)).unwrap();
    assert_eq!(inspect(&dir).blocked.as_deref(), Some(BINARY));
    assert!(approved("codex").is_empty());
}

#[test]
fn folder_picker_refuses_credentials_before_open_and_pins_neighbors() {
    use crate::{protocol::SettingsAction, settings};
    let (temp, source) = fixture("");
    let home = temp.path().canonicalize().unwrap().join("workspace");
    crate::store::private_directory(&home).unwrap();
    let call = |action| settings::execute(&home, &home.join("artifacts/providers"), &[], &action);
    let import = || {
        call(SettingsAction::ImportSkill {
            path: source.to_str().unwrap().into(),
        })
    };
    let single = source.join(DOC);
    let original = fs::read_to_string(&single).unwrap();
    fs::write(
        &single,
        original.replace(
            "name: sample",
            "name: sample\nmetadata:\n  api_key: forbidden",
        ),
    )
    .unwrap();
    let rejected = call(SettingsAction::ImportSkill {
        path: single.to_str().unwrap().into(),
    });
    assert_eq!(rejected.unwrap_err(), PRIVACY);
    assert!(
        !home
            .join("artifacts/settings/config/skills/sample")
            .exists()
    );
    fs::write(&single, original).unwrap();
    let env = source.join(".env");
    fs::write(&env, "fixture-only").unwrap();
    fs::set_permissions(&env, Permissions::from_mode(0o000)).unwrap();
    assert_eq!(import().unwrap_err(), PRIVACY);
    assert!(
        !home
            .join("artifacts/settings/config/skills/sample")
            .exists()
    );
    fs::remove_file(&env).unwrap();
    fs::write(source.join(".env.example"), "API_KEY=<your_key>").unwrap();
    fs::write(source.join("helper.sh"), "#!/bin/sh\necho safe").unwrap();
    fs::set_permissions(source.join("helper.sh"), Permissions::from_mode(0o700)).unwrap();
    import().unwrap();
    let list = call(SettingsAction::Skills).unwrap();
    let refs = [list["skills"][0]["invocation"].as_str().unwrap().to_owned()];
    let copies = Bundles::default();
    let invoke =
        || settings::resolve_in_checkout(&home, None, None, &refs, Delivery::Submit(Some(&copies)));
    let message = String::from_utf8(invoke().unwrap().1.remove(0).bytes).unwrap();
    assert!(message.contains("Skill directory (JSON)") && !message.contains("echo safe"));
    let path: String = serde_json::from_str(
        message
            .split("Skill directory (JSON)\n")
            .nth(1)
            .unwrap()
            .lines()
            .next()
            .unwrap(),
    )
    .unwrap();
    assert!(Path::new(&path).join("helper.sh").is_file());
    fs::write(
        home.join("artifacts/settings/config/skills/sample/helper.sh"),
        "changed",
    )
    .unwrap();
    assert!(invoke().is_err());
    copies.revoke(&SettingsAction::SetSkill {
        skill_id: list["skills"][0]["id"].as_str().unwrap().into(),
        enabled: false,
    });
    assert!(!Path::new(&path).exists());
}

#[test]
fn executable_positions_disambiguate_literal_permission_suffixes() {
    use crate::{library, protocol::SettingsAction};
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path().canonicalize().unwrap().join("workspace");
    crate::store::private_directory(&home).unwrap();
    let dir = home.join("test-user/.codex/skills/report");
    fs::create_dir_all(dir.join("scripts")).unwrap();
    fs::write(
        dir.join(DOC),
        "---\nname: report\ndescription: Report\n---\nRead the files.",
    )
    .unwrap();
    let command = dir.join("scripts/read");
    fs::write(&command, "#!/bin/sh\nexit 0\n").unwrap();
    fs::write(dir.join("scripts/read (executable)"), "Just text.").unwrap();
    let scan = || {
        library::execute(
            &home,
            None,
            &SettingsAction::LibraryScan { project_id: None },
        )
        .unwrap()
    };
    let plain = scan();
    assert_eq!(plain["items"][0]["skill_executable_indices"], json!([]));
    fs::set_permissions(&command, Permissions::from_mode(0o755)).unwrap();
    let marked = scan();
    let row = &marked["items"][0];
    assert_eq!(
        row["detail"],
        "SKILL.md · References · scripts/read (executable), scripts/read (executable)"
    );
    assert_eq!(row["skill_executable_indices"], json!([0]));
    assert_ne!(row["revision"], plain["items"][0]["revision"]);
}

#[test]
fn internal_aliases_copy_only_reviewed_resources_and_keep_policy_metadata() {
    let (_tmp, dir) = fixture("metadata:\n  environment: local\n");
    fs::create_dir(dir.join("agents")).unwrap();
    let policy = "interface:\n  display_name: Example\n";
    fs::write(dir.join(POLICY), policy).unwrap();
    fs::create_dir(dir.join("scripts")).unwrap();
    fs::write(dir.join("scripts/query.py"), "print('ok')").unwrap();
    let alias = dir.join("scripts/read.py");
    symlink("query.py", &alias).unwrap();
    symlink("references/results.md", dir.join("guide.md")).unwrap();
    let item = approved(inspect(&dir));
    let bundles = Bundles::default();
    let response = read(&bundles, &item, None).unwrap();
    let staged = PathBuf::from(response["skill_directory"].as_str().unwrap());
    assert_eq!(
        fs::read_to_string(staged.join("guide.md")).unwrap(),
        "Reviewed value."
    );
    assert_eq!(fs::read_to_string(staged.join(POLICY)).unwrap(), policy);
    assert_eq!(
        fs::read_to_string(staged.join("scripts/read.py")).unwrap(),
        "print('ok')"
    );
    assert!(read(&bundles, &item, None).is_ok());
    fs::remove_file(&alias).unwrap();
    for invalid in [
        "read.py",
        "../../private",
        "../SKILL.md",
        "../agents/openai.yaml",
    ] {
        symlink(invalid, &alias).unwrap();
        assert!(inspect(&dir).payload.is_none(), "{invalid}");
        fs::remove_file(&alias).unwrap();
    }
}

#[test]
fn keychain_and_environment_lookups_are_references_not_secret_values() {
    for example in [
        "API_KEY=${env:API_KEY}",
        "password = keyring.get_password('service','name')",
        "TOKEN=$(security find-generic-password -s service -w)",
    ] {
        assert!(!sensitive(example), "{example}");
    }
    assert!(sensitive("TOKEN=${env:API_KEY:-private}"));
    assert!(sensitive(
        "password = keyring.get_password('service','name','private')"
    ));
}
