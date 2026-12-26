use super::*;

fn assert_pending(host: &mut Host, snapshot: &Value, before: &Value) {
    let main = agent(snapshot, "main");
    assert!(matches!(
        main["state"].as_str(),
        Some("failed" | "interrupted")
    ));
    assert_eq!(main["paused"], true);
    assert_eq!(main["queue"].as_array().unwrap().len(), 1);
    assert_eq!(main["queue"][0]["text"], "held before submission");
    assert_eq!(main["messages"], agent(before, "main")["messages"]);
    assert_eq!(
        main_target(snapshot)["session_id"],
        main_target(before)["session_id"]
    );
    assert!(main_target(snapshot)["turn_id"].is_null());
    let slots = host.ask(json!({"op":"settings","target":main_target(snapshot),
        "action":{"kind":"concurrency"}}));
    assert_eq!(slots["value"]["active"], 0);
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn account_change_after_thread_open_keeps_one_unsent_input_across_restart() {
    for resume in [false, true] {
        let lab = Lab::new();
        let mut host = lab.adopt();
        connect(&mut host);
        host.select_model();
        if resume {
            host.queue("first");
            host.idle();
        }
        let before = host.read("snapshot");
        let offset = lab.events().len();
        lab.mark("observe-shutdown");
        lab.mark("recheck-account");
        let request = json!({"id":"held","op":"send","text":"held before submission",
            "mode":"queue","target":main_target(&before)});
        let receipt = host.accept(request.clone());
        let paused = host.until(|s| agent(s, "main")["paused"] == true);
        assert_pending(&mut host, &paused, &before);
        lab.no_children();
        host.quit();

        let mut next = lab.launch();
        let recovered = next.read("hello");
        assert_pending(&mut next, &recovered, &before);
        assert_eq!(
            agent(&paused, "main")["queue"],
            agent(&recovered, "main")["queue"]
        );
        assert_eq!(next.accept(request), receipt);
        assert_eq!(codex(&recovered)["state"], "verification_required");
        assert_eq!(codex(&recovered)["account"], codex(&before)["account"]);
        let log = lab.events();
        let events = &log[offset..];
        let method = if resume {
            "thread/resume"
        } else {
            "thread/start"
        };
        let methods = events
            .iter()
            .map(|e| e["event"].as_str().unwrap())
            .collect::<Vec<_>>();
        let opened = methods.iter().position(|&e| e == method).unwrap();
        assert!(methods[opened + 1..].ends_with(&[
            "account/read",
            "accountSession/list",
            "stdin-closed"
        ]));
        assert_eq!(
            events.last().unwrap()["session"],
            events[opened + 1]["session"]
        );
        assert!(!methods.iter().any(|e| matches!(*e, "turn/start" | "input")));

        fs::remove_file(lab.controls.join("recheck-account")).unwrap();
        let account = &codex(&before)["account"];
        next.main(json!({"op":"verify_account","provider":"codex","account":account}));
        assert_eq!(lab.inputs().len(), usize::from(resume));
        let retry = json!({"op":"resume","id":"rechecked","target":main_target(&recovered),"account":account});
        let saved = next.accept(retry.clone());
        let completed = next.idle();
        assert_eq!(next.accept(retry), saved);
        if resume {
            assert_eq!(
                main_target(&completed)["session_id"],
                main_target(&before)["session_id"]
            );
            assert_eq!(lab.inputs(), ["first", "held before submission"]);
        } else {
            assert_eq!(lab.inputs(), ["held before submission"]);
        }
        next.quit();
        lab.no_children();
        no_auth_changes(&lab);
    }
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn login_policy_rejects_disallowed_identity_without_starting_a_different_login() {
    for signed_out in [false, true] {
        let lab = Lab::new();
        let mut host = lab.adopt();
        lab.mark("deny-chatgpt");
        if signed_out {
            lab.mark("signed-out");
        }
        connect(&mut host);
        let denied = host.until(|s| codex(s)["state"] == "failed");
        assert!(codex(&denied)["account"].is_null());
        assert!(
            codex(&denied)["reason"]
                .as_str()
                .unwrap()
                .contains("administrator")
        );
        host.quit();
        let events = lab.events();
        assert!(
            events
                .iter()
                .any(|e| e["event"] == "configRequirements/read")
        );
        assert!(!events.iter().any(|e| matches!(
            e["event"].as_str(),
            Some("accountSession/list" | "model/list" | "thread/start" | "input")
        )));
        no_auth_changes(&lab);
        lab.no_children();
    }
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn preview_never_silently_accepts_the_account_that_replaced_a_reviewed_identity() {
    let lab = Lab::new();
    let mut host = lab.adopt();
    host.main(json!({"op":"connect","provider":"codex","auth_source":"cli","preview":true}));
    let reviewed = host.until(|s| codex(s)["preview"]["account"].is_string());
    let account = &codex(&reviewed)["preview"]["account"];
    assert!(codex(&reviewed)["account"].is_null());
    assert!(!reviewed.to_string().contains("user@example.invalid"));
    let count = lab.events().len();
    let mut connect = json!({"op":"connect","provider":"codex","auth_source":"cli","target":main_target(&reviewed)});
    assert_eq!(host.reject(connect.clone())["code"], "stale_target");
    assert_eq!(lab.events().len(), count);
    connect["expected_account"] = account.clone();
    lab.mark("preferences-account");
    host.accept(connect);
    let failed = host.until(|s| codex(s)["state"] == "failed");
    assert!(codex(&failed)["account"].is_null());
    assert!(codex(&failed)["models"].as_array().unwrap().is_empty());
    assert!(lab.inputs().is_empty());
    host.quit();
    no_auth_changes(&lab);
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn native_codex_login_verifies_both_update_orders_without_a_manual_refresh() {
    for (marker, reads) in [("login-update-before", 2), ("login-update-after", 3)] {
        let lab = Lab::new();
        let mut host = lab.adopt();
        lab.mark("signed-out");
        lab.mark(marker);
        host.main(json!({"op":"connect","provider":"codex","auth_source":"cli","preview":true}));
        host.until(|s| codex(s)["state"] == "signed_out");
        no_auth_changes(&lab);
        let offset = lab.events().len();
        host.main(json!({"op":"connect","id":"reviewed-login","provider":"codex","auth_source":"cli",
            "approve_codex_workspace":true,"approve_codex_hooks":true,"inherit_personal_instructions":true}));
        host.until(|s| {
            codex(s)["login_url"].is_string() && codex(s)["connect_id"] == "reviewed-login"
        });
        lab.mark("finish-login");
        let result = host.until(|s| codex(s)["state"] != "connecting");
        let provider = codex(&result);
        assert_eq!(provider["state"], "connected", "{provider}");
        assert_eq!(provider["auth_source"], "cli");
        assert!(provider["account"].as_str().unwrap().starts_with("cli:"));
        assert!(
            provider["account_display"]
                .as_str()
                .unwrap()
                .ends_with(" · plus")
        );
        assert!(provider["verified_at_ms"].is_number());
        assert_eq!(provider["models"], json!(["fixture"]));
        for field in ["login_url", "connect_id", "preview"] {
            assert!(provider[field].is_null());
        }
        host.quit();
        lab.no_children();
        let events = lab.events();
        let count = |method: &str| {
            events[offset..]
                .iter()
                .filter(|e| e["event"] == method)
                .count()
        };
        assert_eq!(count("account/login/start"), 1);
        assert_eq!(count("account/read"), reads);
        assert_eq!(count("accountSession/list"), reads - 1);
        assert_eq!(count("account/rateLimits/read"), 1);
        assert_eq!(
            count("turn/start") + count("thread/start") + count("thread/resume"),
            0
        );
        assert!(lab.inputs().is_empty());
    }
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn project_profile_overlap_pauses_only_the_unsent_assignment() {
    let lab = Lab::new();
    use std::os::unix::fs::PermissionsExt;
    fs::set_permissions(&lab.path, fs::Permissions::from_mode(0o700)).unwrap();
    let profile = lab.controls.join("cli-profile");
    let nested = profile.join("examples/Orchard");
    fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(nested.parent().unwrap())
        .unwrap();
    fs::rename(project(&lab), &nested).unwrap();
    let independent = project(&lab);

    let mut host = lab.connected();
    let before = host.read("snapshot");
    host.accept(accounts::select(&before, "codex"));
    host.main(json!({"op":"add_project","path":nested}));
    let id = host.read("snapshot")["projects"][0]["id"].clone();
    host.queue("main ready");
    let ready = host.idle();
    assert_eq!(
        agent(&ready, "main")["preferences"]["permission"],
        "read_only"
    );
    let account = &codex(&ready)["account"];
    assert!(account.is_string());
    let batch = |task: &str, project: &Value| {
        json!({"op":"batch","items":[{"id":task,"name":task,"role":"coordinator",
        "text":task,"project_id":project,"provider":"codex","model":"fixture"}]})
    };
    host.main(batch("overlap", &id));
    let failed = host.until(|s| find(s, "overlap").is_some_and(|a| a["state"] == "failed"));
    let worker = agent(&failed, "overlap");
    let unchanged = |s: &Value| {
        let current = agent(s, "overlap");
        assert_eq!(codex(s)["state"], "connected");
        assert_eq!(codex(s)["account"], *account);
        assert!(codex(s)["execution_block_reason"].is_null());
        assert_eq!(current["paused"], true);
        assert_eq!(current["project_profile_overlap"], true);
        assert!(
            current["reason"]
                .as_str()
                .unwrap()
                .contains("separate project folder")
        );
        assert!(
            !current["reason"]
                .as_str()
                .unwrap()
                .contains(nested.to_str().unwrap())
        );
        assert_eq!(current["queue"], worker["queue"]);
        assert_eq!(current["queue"].as_array().unwrap().len(), 1);
        assert_eq!(current["queue"][0]["text"], "overlap");
        assert!(current["target"]["session_id"].is_null());
        assert!(current["actual_model"].is_null());
        assert!(agent(s, "main")["project_profile_overlap"].is_null());
    };
    unchanged(&failed);
    let report = extensions::read(
        &mut host,
        json!({"kind":"provider_diagnostics","provider":"codex"}),
    );
    let failure = &report["last_failure"];
    assert_eq!(failure["category"], "project_profile_overlap");
    assert_eq!(failure["stage"], "profile");
    assert_eq!(failure["retryable"], false);
    assert!(!failure.to_string().contains(profile.to_str().unwrap()));
    host.quit();
    lab.no_children();

    let mut host = lab.launch();
    unchanged(&host.read("hello"));
    host.main(json!({"op":"add_project","path":independent}));
    let snapshot = host.read("snapshot");
    let other = &snapshot["projects"]
        .as_array()
        .unwrap()
        .iter()
        .find(|p| p["id"] != id)
        .unwrap()["id"];
    host.main(batch("independent", other));
    let done = host.until(|s| {
        find(s, "independent")
            .is_some_and(|a| a["state"] == "idle" && a["target"]["session_id"].is_string())
    });
    unchanged(&done);
    assert!(agent(&done, "independent")["project_profile_overlap"].is_null());

    // A genuine policy failure still fences the entire account. Restoring
    // verification must neither clear nor replay the original assignment.
    fs::write(profile.join("hooks"), "").unwrap();
    host.reject(json!({"op":"refresh_usage","target":main_target(&done),"provider":"codex","account":account}));
    let fenced = host.read("snapshot");
    assert_eq!(codex(&fenced)["state"], "verification_required");
    let held = agent(&fenced, "overlap");
    assert!(held["project_profile_overlap"].is_null());
    assert_eq!(held["queue"], worker["queue"]);
    assert_eq!(held["paused"], true);
    fs::remove_file(profile.join("hooks")).unwrap();
    host.main(json!({"op":"verify_account","provider":"codex","account":account}));
    unchanged(&host.read("snapshot"));
    host.quit();
    lab.no_children();
    assert!(lab.inputs().iter().all(|text| text != "overlap"));
    assert_eq!(
        lab.inputs()
            .iter()
            .filter(|text| *text == "independent")
            .count(),
        1
    );
    no_auth_changes(&lab);
}
