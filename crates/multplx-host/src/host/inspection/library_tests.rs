//! Exercise the real main-window request shape and delivery paths using
//! a disposable workspace. No provider or service is started.
use super::*;
use crate::library::auth;
use serde_json::{Value, json};
use std::fs;

fn fixture() -> (tempfile::TempDir, Host, Target) {
    let dir = tempfile::tempdir().unwrap();
    let mut host = Host::open(&dir.path().join("workspace")).unwrap();
    host.connected = true;
    let target = host.store.state().chats[MAIN].agent.target.clone();
    (dir, host, target)
}

fn decode(target: &Target, id: &str, action: &Value) -> Result<Request, String> {
    Request::decode(
        &serde_json::to_vec(&json!({
            "v":VERSION,"op":"settings","target":target,"id":id,"action":action
        }))
        .unwrap(),
    )
}

#[test]
fn library_requests_reject_bad_scope_and_identity_before_dispatch() {
    let (_temp, host, target) = fixture();
    let mut child = target.clone();
    child.task_id = "worker".into();
    let id = "a".repeat(64);
    let revision = "b".repeat(64);
    let choice = json!({"id":id,"revision":revision,"providers":["cursor"],"roles":["reviewer"],"enabled":true});
    for mut action in [
        json!({"kind":"library_list"}),
        json!({"kind":"library_scan"}),
        json!({"kind":"library_apply","choices":[choice]}),
        json!({"kind":"library_remove","id":id,"revision":revision}),
    ] {
        action["project_id"] = "checkout-1".into();
        assert!(decode(&target, "item", &action).is_ok());
        assert!(decode(&child, "item", &action).is_err());
        action["project_id"] = "invalid scope".into();
        assert!(decode(&target, "item", &action).is_err());
    }
    for field in ["id", "revision"] {
        for wrong in ["f".repeat(63), "x".repeat(64)] {
            let mut bad = choice.clone();
            bad[field] = wrong.clone().into();
            for mut action in [
                json!({"kind":"library_remove","id":id,"revision":revision}),
                json!({"kind":"library_forget_environment","id":id,"revision":revision}),
                json!({"kind":"library_environment","id":id,"revision":revision,
                    "values":{"TEST_TOKEN":"private-fixture-value"}}),
            ] {
                assert!(decode(&target, "service", &action).is_ok());
                action[field] = wrong.clone().into();
                let error = decode(&target, "service", &action).unwrap_err();
                assert!(!error.contains("private-fixture-value"));
            }
            assert!(
                decode(
                    &target,
                    "batch",
                    &json!({"kind":"library_apply","choices":[bad]})
                )
                .is_err()
            );
        }
    }
    for invalid in [json!([]), json!([choice, choice])] {
        assert!(
            decode(
                &target,
                "batch",
                &json!({"kind":"library_apply","choices":invalid})
            )
            .is_err()
        );
    }
    assert!(!host.home.join("artifacts/settings/tools-v1.json").exists());
}

#[test]
fn service_cancellation_remains_local_after_project_moves_and_readers_fill() {
    let (temp, mut host, target) = fixture();
    let checkout = temp.path().canonicalize().unwrap().join("checkout");
    fs::create_dir(&checkout).unwrap();
    let git = crate::projects::git_directory().unwrap().join("git");
    for args in [
        &["init", "-b", "main"][..],
        &[
            "-c",
            "user.name=Test",
            "-c",
            "user.email=test@example.invalid",
            "commit",
            "--allow-empty",
            "-m",
            "fixture",
        ],
    ] {
        assert!(
            std::process::Command::new(&git)
                .current_dir(&checkout)
                .env_clear()
                .env("GIT_CONFIG_GLOBAL", "/dev/null")
                .env("GIT_CONFIG_NOSYSTEM", "1")
                .args(args)
                .output()
                .unwrap()
                .status
                .success()
        );
    }
    let mut state = host.store.state().clone();
    let project = state.projects.add(&host.home, &checkout).unwrap().id;
    host.store.commit(state).unwrap();
    crate::store::private_directory(&host.home.join("artifacts/test-user")).unwrap();
    fs::write(
        checkout.join(".mcp.json"),
        json!({"mcpServers":{"files":{"url":"https://files.example/mcp"}}}).to_string(),
    )
    .unwrap();
    let settings = Settings::capture(&host);
    let execute = |action: Value| {
        let Command::Settings { action, .. } = decode(&target, "item", &action).unwrap().command
        else {
            unreachable!()
        };
        settings.execute(&action, "item")
    };
    assert!(execute(json!({"kind":"library_scan","project_id":"unknown"})).is_err());
    let row =
        execute(json!({"kind":"library_scan","project_id":project})).unwrap()["items"][0].clone();
    assert_eq!(row["project_id"], project);
    let choice = json!({
        "id":row["id"],"revision":row["revision"],
        "providers":["claude"],"roles":["reviewer"],"enabled":true
    });
    let apply = decode(
        &target,
        "approve",
        &json!({
            "kind":"library_apply","project_id":project,"choices":[choice]
        }),
    )
    .unwrap();
    assert!(matches!(host.handle(&apply),Ok(Reply::Receipt{status,..}) if status=="saved"));
    assert!(
        execute(json!({"kind":"library_list"})).unwrap()["items"]
            .as_array()
            .unwrap()
            .is_empty()
    );
    // Other project-aware settings still see their own inventories only.
    assert!(execute(json!({"kind":"skills"})).unwrap()["skills"].is_array());
    let row =
        execute(json!({"kind":"library_list","project_id":project})).unwrap()["items"][0].clone();
    let id = row["id"].as_str().unwrap();
    let revision = row["revision"].as_str().unwrap();
    let cursor = host.store.cursor();
    auth::pending_fixture(&host.home, id, revision, "current");
    let auth_action =
        |step: Value| json!({"kind":"library_auth","id":id,"revision":revision,"step":step});
    let poll = auth_action(json!({"action":"poll","attempt":"current"}));
    assert_eq!(execute(poll.clone()).unwrap()["status"], "browser");
    for n in 0..4 {
        host.readers.insert(format!("reader-{n}"), target.clone());
    }
    let cancel = |attempt: &str| {
        decode(
            &target,
            "cancel",
            &auth_action(json!({"action":"cancel","attempt":attempt})),
        )
        .unwrap()
    };
    assert!(matches!(
        host.handle(&decode(&target, "poll", &poll).unwrap()),
        Err(Fault("busy", _))
    ));
    assert!(host.handle(&cancel("older")).is_err());
    assert_eq!(execute(poll.clone()).unwrap()["status"], "browser");
    fs::rename(&checkout, checkout.with_extension("moved")).unwrap();
    assert!(execute(poll).is_err());
    let request = cancel("current");
    assert!(
        matches!(host.handle(&request),Ok(Reply::Settings{id,value}) if id=="cancel" && value["status"]=="required")
    );
    assert!(host.handle(&request).is_err());
    assert_eq!(host.readers.len(), 4);
    let disconnect = auth_action(json!({"action":"disconnect"}));
    assert_eq!(
        execute(disconnect).unwrap(),
        json!({"status":"disconnected","revoked":false})
    );
    assert!(host.store.lookup("app:cancel", &request).unwrap().is_none());
    assert_eq!(host.store.cursor(), cursor);
}

#[test]
fn opt_in_history_wire_requires_bounded_queries_absolute_paths_and_current_digests() {
    let (_temp, _host, target) = fixture();
    let accepted = |action: &Value| decode(&target, "history", action).is_ok();
    assert!(accepted(
        &json!({"kind":"history_list","query":"x".repeat(512)})
    ));
    assert!(!accepted(
        &json!({"kind":"history_list","query":"x".repeat(513)})
    ));
    let digest = "c".repeat(64);
    for mut action in [
        json!({"kind":"history_review","provider":"claude"}),
        json!({"kind":"history_import","provider":"claude","digest":digest}),
    ] {
        action["path"] = "/fixture/session.jsonl".into();
        assert!(accepted(&action));
        for invalid in ["relative.jsonl", "/fixture/\0session.jsonl"] {
            action["path"] = invalid.into();
            assert!(!accepted(&action));
        }
    }
    for mut action in [
        json!({"kind":"history_import","provider":"cursor","path":"/fixture/export.jsonl"}),
        json!({"kind":"history_read"}),
        json!({"kind":"history_remove"}),
    ] {
        action["digest"] = digest.clone().into();
        assert!(accepted(&action));
        action["digest"] = "not-a-reviewed-digest".into();
        assert!(!accepted(&action));
    }
    // A catalog scan cannot be used as an unreviewed history import.
    assert!(!accepted(
        &json!({"kind":"library_scan","path":"/fixture/session.jsonl"})
    ));
}

#[test]
fn managed_mcp_edit_routes_to_private_profiles_and_invalidates_the_live_inventory() {
    let (_temp, mut host, target) = fixture();
    let request = |id, action: Value| decode(&target, id, &action).unwrap();
    let inspect = |host: &Host, action: Value| {
        let req = request("inspect-definition", action);
        assert!(background(&req.command, true));
        assert!(matches!(ReadClass::of(&req.command), ReadClass::Mcp));
        let Command::Settings { action, .. } = req.command else {
            unreachable!()
        };
        Settings::for_read(host, &action).execute(&action, "inspect-definition")
    };
    let inventory = |host: &Host| inspect(host, json!({"kind":"mcp"})).unwrap();
    let apply = |host: &mut Host, id, action| {
        let result = host.handle(&request(id, action));
        assert!(matches!(result, Ok(Reply::Receipt { status, .. }) if status=="saved"));
    };
    let original = json!({"name":"catalog","transport":"http","url":"https://example.invalid/store",
        "targets":["codex","claude"], "enable_codex":true});
    apply(
        &mut host,
        "add-server",
        json!({"kind":"add_mcp","server":original}),
    );
    let before = inventory(&host);
    let row = &before["servers"][0];
    let revision = &row["revision"];
    assert_eq!(row["codexEnabled"], true);
    let read = json!({"kind":"read_mcp","name":"catalog","revision":revision});
    assert_eq!(
        inspect(&host, read.clone()).unwrap()["url"],
        original["url"]
    );
    let token = inspect(
        &host,
        json!({"kind":"review_mcp","name":"catalog","revision":revision}),
    )
    .unwrap();
    let changed = json!({"name":"catalog","transport":"stdio","command":"/private/missing/program",
        "args":["--mode","fixture"],"targets":["codex","cursor"]});
    let edit = json!({"kind":"edit_mcp","name":"catalog","revision":revision,"server":changed});
    for unsafe_args in [
        json!(["--password", "private"]),
        json!(["--client-secret", "private"]),
    ] {
        let mut invalid = edit.clone();
        invalid["server"]["args"] = unsafe_args;
        let action: SettingsAction = serde_json::from_value(invalid).unwrap();
        let error = Settings::capture(&host)
            .execute(&action, "invalid")
            .unwrap_err();
        assert!(!error.contains("private"));
    }
    assert_eq!(inventory(&host)["servers"], before["servers"]);
    apply(&mut host, "edit-server", edit);
    let after = inventory(&host);
    let saved = &after["servers"][0];
    assert_ne!(after["native_revision"], before["native_revision"]);
    assert_ne!(saved["revision"], *revision);
    assert_eq!(saved["codexEnabled"], false);
    assert_eq!(saved["providers"], json!(["codex", "cursor"]));
    assert!(!after.to_string().contains("/private/missing"));
    assert!(inspect(&host, read).is_err());
    let current = inspect(
        &host,
        json!({"kind":"read_mcp","name":"catalog","revision":saved["revision"]}),
    )
    .unwrap();
    assert_eq!(current["args"], changed["args"]);
    assert_eq!(current["command"], changed["command"]);
    assert!(
        Settings::capture(&host)
            .execute(
                &SettingsAction::SetMcpEnabled {
                    name: "catalog".into(),
                    revision: token["revision"].as_str().unwrap().into(),
                    enabled: true
                },
                "stale-activation"
            )
            .is_err()
    );
    assert!(settings::codex_servers(&host.home).unwrap().is_empty());
    apply(
        &mut host,
        "remove-server",
        json!({"kind":"remove_mcp","name":"catalog","revision":saved["revision"]}),
    );
    assert_eq!(inventory(&host)["servers"], json!([]));
}
