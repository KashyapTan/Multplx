use super::*;

fn status(host: &mut Host) -> Value {
    let target = main_target(&host.read("snapshot")).clone();
    let reply = host.ask(json!({"op":"update","target":target,"action":{"kind":"status"}}));
    assert_eq!(reply["type"], "settings", "{reply}");
    reply["value"]["components"]
        .as_array()
        .unwrap()
        .iter()
        .find(|r| r["component"] == "codex")
        .unwrap()
        .clone()
}

fn prepare(lab: &Lab) -> (Host, Value, Value) {
    let mut host = if lab.controls.join("require-personal-source").exists() {
        let mut h = lab.adopt();
        h.main(json!({"op":"connect","provider":"codex","auth_source":"cli","inherit_personal_instructions":true}));
        h.select_model();
        fs::write(personal::path(lab, "cli"), "PERSONAL-FIXTURE").unwrap();
        h
    } else {
        lab.connected()
    };
    if lab.controls.join("selected-main").exists() {
        let path = project(lab);
        host.main(json!({"op":"add_project","path":path}));
        let id = host.read("snapshot")["projects"][0]["id"].clone();
        host.main(json!({"op":"select_project","project_id":id}));
        assert_eq!(agent(&host.read("snapshot"), "main")["project_id"], id);
    }
    let before = hold_input(lab, &mut host);
    stage_replacement(host, before)
}

fn hold_input(lab: &Lab, host: &mut Host) -> Value {
    host.queue("wait");
    host.busy();
    host.queue("hold for editing");
    let queued = host.read("snapshot");
    host.main(json!({"op":"hold","item_id":agent(&queued,"main")["queue"][0]["id"]}));
    lab.mark("finish-wait");
    host.until(|s| agent(s, "main")["state"] == "idle" && main_target(s)["turn_id"].is_null())
}

fn stage_replacement(mut host: Host, before: Value) -> (Host, Value, Value) {
    let source = std::env::var("MULTPLX_TEST_CODEX_NEXT").unwrap();
    host.main(json!({"op":"adopt_provider","provider":"codex","path":source}));
    let entry = status(&mut host);
    assert_eq!(entry["version"], "0.174.0", "{entry}");
    assert_eq!(entry["candidate"], "0.177.4", "{entry}");
    assert_eq!(entry["can_recover"], true, "{entry}");
    assert_eq!(entry["can_rollback"], true, "{entry}");
    let request = json!({"op":"update","id":"recover-pair","target":main_target(&before),"action":{"kind":"recover","component":"codex","expected":entry["expected"],"approve_codex_hooks":true}});
    (host, before, request)
}

fn count(lab: &Lab, method: &str) -> usize {
    lab.events().iter().filter(|e| e["event"] == method).count()
}

fn preserved(lab: &Lab, host: &mut Host, before: &Value) {
    let after = host.read("snapshot");
    assert_eq!(
        main_target(&after)["session_id"],
        main_target(before)["session_id"]
    );
    let a = agent(&after, "main");
    assert_eq!(a["messages"], agent(before, "main")["messages"]);
    assert_eq!(a["queue"], agent(before, "main")["queue"]);
    assert_eq!(a["paused"], true);
    assert_eq!(lab.inputs(), ["wait"]);
    assert_eq!(count(lab, "thread/start"), 1);
    assert_eq!(count(lab, "turn/start"), 1);
    assert_eq!(count(lab, "thread/resume"), 1);
    lab.no_children();
}

#[test]
#[ignore = "requires both build-time pins from host_e2e.sh"]
fn verify_saved_session_without_a_model_turn() {
    let lab = Lab::new();
    lab.mark("require-personal-source");
    lab.mark("selected-main");
    let (mut host, before, request) = prepare(&lab);
    host.accept(request.clone());
    host.accept(request);
    let entry = status(&mut host);
    assert_eq!(entry["state"], "current", "{entry}");
    assert_eq!(entry["version"], "0.177.4");
    preserved(&lab, &mut host, &before);
    // The recovery probe verified the native profile and the saved thread.
    // Reopening must not require another connection or release held text.
    host.quit();
    let mut host = lab.launch();
    let reopened = host.read("hello");
    assert_eq!(codex(&reopened)["state"], "connected");
    assert_eq!(codex(&reopened)["account"], codex(&before)["account"]);
    assert_eq!(codex(&reopened)["personal_instructions_approved"], true);
    assert_eq!(
        fs::read_to_string(personal::path(&lab, "cli")).unwrap(),
        "PERSONAL-FIXTURE"
    );
    preserved(&lab, &mut host, &before);
    let item = &agent(&before, "main")["queue"][0]["id"];
    host.main(json!({"op":"edit","item_id":item,"text":"explicit continuation"}));
    assert_eq!(lab.inputs(), ["wait"]);
    host.main(json!({"op":"resume"}));
    let after = host.idle();
    assert_eq!(
        main_target(&after)["session_id"],
        main_target(&before)["session_id"]
    );
    assert_eq!(lab.inputs(), ["wait", "explicit continuation"]);
    cli::no_auth_changes(&lab);
    assert_eq!(count(&lab, "thread/resume"), 2);
    assert_eq!(
        agent(&after, "main")["project_id"],
        agent(&before, "main")["project_id"]
    );
    host.quit();
    lab.no_children();
}

#[test]
#[ignore = "requires both build-time pins from host_e2e.sh"]
fn rollback_before_recovery_never_loads_a_thread() {
    let lab = Lab::new();
    let (mut host, before, mut request) = prepare(&lab);
    request["action"]
        .as_object_mut()
        .unwrap()
        .remove("approve_codex_hooks");
    let mut unapproved = request.clone();
    unapproved["id"] = json!("without-hook-consent");
    assert!(
        host.reject(unapproved)
            .to_string()
            .contains("Review managed Codex hooks")
    );
    assert_eq!(status(&mut host)["can_rollback"], true);
    assert_eq!(count(&lab, "thread/resume"), 0);
    request["action"]["kind"] = json!("rollback");
    host.accept(request);
    assert_eq!(status(&mut host)["version"], "0.174.0");
    let rolled_back = host.read("snapshot");
    assert_eq!(codex(&rolled_back)["account"], codex(&before)["account"]);
    assert_eq!(
        main_target(&rolled_back)["session_id"],
        main_target(&before)["session_id"]
    );
    assert_eq!(count(&lab, "thread/resume"), 0);
    assert_eq!(lab.inputs(), ["wait"]);
    assert_eq!(
        agent(&host.read("snapshot"), "main")["queue"],
        agent(&before, "main")["queue"]
    );
    host.quit();
    lab.no_children();
}

#[test]
#[ignore = "requires both build-time pins from host_e2e.sh"]
fn lost_or_mismatched_reply_fences_retries() {
    for fault in ["lose-upgrade-reply", "mismatch-upgrade-reply"] {
        let lab = Lab::new();
        let (mut host, before, request) = prepare(&lab);
        lab.mark(fault);
        host.reject(request.clone());
        host.reject(request);
        let entry = status(&mut host);
        assert_eq!(entry["state"], "blocked");
        assert_eq!(entry["can_recover"], false);
        assert_eq!(entry["can_rollback"], false);
        preserved(&lab, &mut host, &before);
        host.quit();
    }
}

#[test]
#[ignore = "requires both build-time pins from host_e2e.sh"]
fn crash_after_resume_before_activation_does_not_replay() {
    let lab = Lab::new();
    let (mut host, before, mut request) = prepare(&lab);
    lab.mark("hold-upgrade-reply");
    request["v"] = json!(VERSION);
    writeln!(host.child.stdin.as_mut().unwrap(), "{request}").unwrap();
    let start = Instant::now();
    while count(&lab, "thread/resume") == 0 {
        assert!(start.elapsed() < LIMIT);
        thread::sleep(STEP);
    }
    host.child.kill().unwrap();
    host.exit();
    let mut reopened = lab.launch();
    reopened.read("hello");
    let entry = status(&mut reopened);
    assert_eq!(entry["state"], "blocked");
    assert_eq!(entry["can_recover"], false);
    assert_eq!(entry["can_rollback"], false);
    reopened.reject(request);
    preserved(&lab, &mut reopened, &before);
    reopened.quit();
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn rejected_import_keeps_the_original_account_and_thread() {
    let lab = Lab::new();
    let mut host = lab.connected();
    host.queue("first");
    let before = host.idle();
    assert!(main_target(&before)["session_id"].is_string());
    let bad = lab.controls.join("wrong-build");
    host.reject(json!({
        "op":"adopt_provider","provider":"codex","path":bad,"target":main_target(&before)
    }));
    let stale = host.reject(json!({
        "op":"adopt_provider","provider":"codex","path":bad,"target":main_target(&before),
        "expected_version":"0.177.4"
    }));
    let message = stale["message"].as_str().unwrap();
    assert!(
        message.contains("Codex 0.177.4") && message.contains("changed"),
        "{message}"
    );
    assert!(!message.contains("wrong-build"));
    let after = host.read("snapshot");
    assert_eq!(codex(&after)["state"], "connected");
    assert_eq!(codex(&after)["account"], codex(&before)["account"]);
    assert_eq!(main_target(&after), main_target(&before));
    for field in ["preferences", "requested_model", "messages", "queue"] {
        assert_eq!(agent(&after, "main")[field], agent(&before, "main")[field]);
    }
    assert_eq!(lab.inputs(), ["first"]);
    host.queue("second");
    let resumed = host.idle();
    assert_eq!(
        main_target(&resumed)["session_id"],
        main_target(&before)["session_id"]
    );
    assert_eq!(lab.inputs(), ["first", "second"]);
    host.quit();
    lab.no_children();
}

#[test]
#[ignore = "requires both build-time pins from host_e2e.sh"]
fn an_earlier_verified_version_requires_an_unused_profile() {
    for pending in [false, true] {
        let lab = Lab::new();
        let mut host = lab.launch();
        host.read("hello");
        let next = std::env::var("MULTPLX_TEST_CODEX_NEXT").unwrap();
        host.main(json!({"op":"adopt_provider","provider":"codex","path":next}));
        fs::write(lab.controls.join("catalog"), "[]").unwrap();
        host.main(json!({"op":"connect","provider":"codex"}));
        host.until(|s| codex(s)["state"] == "failed");
        fs::remove_file(lab.controls.join("catalog")).unwrap();
        if pending {
            host.queue("saved offline");
        }
        let before = host.read("snapshot");
        let first = std::env::var("MULTPLX_TEST_CODEX_PEER").unwrap();
        let request = json!({"op":"adopt_provider","provider":"codex","path":first,
            "target":main_target(&before)});
        if pending {
            let error = host.reject(request);
            assert!(error["message"].as_str().unwrap().contains("downgrade"));
            let after = host.read("snapshot");
            assert_eq!(
                agent(&after, "main")["queue"],
                agent(&before, "main")["queue"]
            );
            assert_eq!(status(&mut host)["state"], "current");
        } else {
            host.accept(request);
            host.main(json!({"op":"connect","provider":"codex"}));
            host.until(|s| codex(s)["state"] == "connected");
            let row = status(&mut host);
            assert_eq!(row["version"], "0.174.0");
            assert_eq!(row["state"], "current");
        }
        assert!(lab.inputs().is_empty());
        host.quit();
    }
}

#[test]
#[ignore = "requires both build-time pins from host_e2e.sh"]
fn preflight_policy_retry_needs_a_new_request_and_fresh_consent() {
    for fixed in [true, false] {
        let lab = Lab::new();
        let (mut host, before, mut retry) = prepare(&lab);
        let accounts = count(&lab, "account/read");
        let reads = count(&lab, "thread/read");
        lab.mark("deny-local");
        let error = host.reject(retry.clone());
        assert!(
            error["message"].as_str().unwrap().contains("retrying"),
            "{error}"
        );
        host.reject(retry.clone());
        assert_eq!(count(&lab, "account/read"), accounts);
        assert_eq!(count(&lab, "thread/read"), reads);
        assert_eq!(count(&lab, "thread/resume"), 0);
        host.quit();
        lab.no_children();
        let mut host = lab.launch();
        let after = host.read("hello");
        assert_eq!(
            agent(&after, "main")["queue"],
            agent(&before, "main")["queue"]
        );
        let row = status(&mut host);
        assert_eq!(row["can_recover"], true, "{row}");
        assert_eq!(row["can_rollback"], false);
        retry["id"] = json!("retry");
        retry["target"] = main_target(&after).clone();
        retry["action"]["expected"] = row["expected"].clone();
        let mut denied = retry.clone();
        denied["id"] = json!("without-consent");
        denied["action"]
            .as_object_mut()
            .unwrap()
            .remove("approve_codex_hooks");
        host.reject(denied);
        assert_eq!(count(&lab, "account/read"), accounts);
        if fixed {
            fs::remove_file(lab.controls.join("deny-local")).unwrap();
            host.accept(retry);
            assert_eq!(status(&mut host)["state"], "current");
            preserved(&lab, &mut host, &before);
        } else {
            host.reject(retry);
            let row = status(&mut host);
            assert_eq!(row["can_recover"], false);
            assert_eq!(row["can_rollback"], false);
            assert_eq!(count(&lab, "thread/read"), reads);
            assert_eq!(count(&lab, "thread/resume"), 0);
        }
        host.quit();
        lab.no_children();
    }
}

#[test]
#[ignore = "requires both build-time pins from host_e2e.sh"]
fn profile_replacement_stops_upgrade_before_loading_the_saved_session() {
    let lab = Lab::new();
    let (mut host, before, request) = prepare(&lab);
    let profile = lab
        .path
        .join("Workspace/artifacts/providers/codex/cli-profile");
    fs::rename(&profile, profile.with_extension("original")).unwrap();
    fs::DirBuilder::new().mode(0o700).create(&profile).unwrap();
    let prior = lab.events().len();
    host.reject(request);
    let blocked = host.read("snapshot");
    assert_eq!(lab.events().len(), prior);
    assert_eq!(
        main_target(&blocked)["session_id"],
        main_target(&before)["session_id"]
    );
    assert_eq!(
        agent(&blocked, "main")["queue"],
        agent(&before, "main")["queue"]
    );
    assert_eq!(
        agent(&blocked, "main")["messages"],
        agent(&before, "main")["messages"]
    );
    assert_eq!(lab.inputs(), ["wait"]);
    assert_eq!(count(&lab, "thread/resume"), 0);
    host.quit();
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn missing_session_needs_explicit_replacement_and_resume_without_history_replay() {
    let lab = Lab::new();
    let mut host = lab.connected();
    host.queue("wait");
    let active = host.busy();
    host.reject(json!({"op":"replace_session","target":main_target(&active)}));
    lab.mark("finish-wait");
    let before = host.idle();
    let original = &main_target(&before)["session_id"];
    assert!(original.is_string());
    let window = json!({"used_tokens":8,"capacity_tokens":32});
    assert_eq!(agent(&before, "main")["context_window"], window);
    assert_eq!(agent(&before, "main")["usage"]["input_tokens"], 12);
    lab.mark("missing-session");
    host.queue("saved locally");
    let paused = host.until(|s| agent(s, "main")["paused"] == true);
    assert_eq!(main_target(&paused)["session_id"], *original);
    assert!(agent(&paused, "main")["context_window"].is_null());
    assert_eq!(agent(&paused, "main")["queue"][0]["text"], "saved locally");
    assert!(
        agent(&paused, "main")["reason"]
            .as_str()
            .is_some_and(|v| !v.is_empty())
    );
    assert_eq!(lab.inputs(), ["wait"]);
    host.quit();
    lab.no_children();

    let mut host = lab.launch();
    let reopened = host.read("hello");
    assert_eq!(
        agent(&reopened, "main")["queue"],
        agent(&paused, "main")["queue"]
    );
    let replace =
        json!({"op":"replace_session","target":main_target(&reopened),"id":"new-session"});
    assert_eq!(host.accept(replace.clone()), host.accept(replace));
    let replaced = host.read("snapshot");
    assert!(main_target(&replaced)["session_id"].is_null());
    assert!(agent(&replaced, "main")["context_window"].is_null());
    assert_eq!(codex(&replaced)["account"], codex(&before)["account"]);
    assert_eq!(agent(&replaced, "main")["paused"], true);
    assert_eq!(
        agent(&replaced, "main")["queue"],
        agent(&paused, "main")["queue"]
    );
    let history = agent(&replaced, "main")["messages"].as_array().unwrap();
    assert!(history.starts_with(agent(&before, "main")["messages"].as_array().unwrap()));
    host.reject(json!({"op":"resume","target":main_target(&reopened)}));
    assert_eq!(count(&lab, "thread/start"), 1);
    assert_eq!(lab.inputs(), ["wait"]);
    fs::remove_file(lab.controls.join("missing-session")).unwrap();
    host.main(json!({"op":"resume","account":codex(&replaced)["account"]}));
    let after = host.idle();
    assert!(main_target(&after)["session_id"].is_string());
    assert_ne!(main_target(&after)["session_id"], *original);
    assert_eq!(agent(&after, "main")["context_window"], window);
    assert_eq!(lab.inputs(), ["wait", "saved locally"]);
    assert_eq!(count(&lab, "thread/start"), 2);
    assert_eq!(count(&lab, "turn/start"), 2);
    assert_eq!(count(&lab, "thread/resume"), 0);
    host.quit();
    cli::no_auth_changes(&lab);
    lab.no_children();
}

#[test]
#[ignore = "requires both build-time pins from host_e2e.sh"]
fn provider_upgrade_preserves_dormant_wait_and_held_input() {
    let lab = Lab::new();
    lab.mark("event-only-wait");
    let mut host = lab.adopt();
    host.main(json!({"op":"connect","provider":"codex","auth_source":"cli"}));
    host.select_model();
    let before = hold_input(&lab, &mut host);
    assert_eq!(count(&lab, "wait-registered"), 1);
    host.quit();

    // Start a new owner, as after a package-manager upgrade while closed.
    let mut host = lab.launch();
    let reopened = host.read("hello");
    assert_eq!(
        main_target(&reopened)["session_id"],
        main_target(&before)["session_id"]
    );
    let (mut host, _, request) = stage_replacement(host, reopened);
    host.accept(request);
    let entry = status(&mut host);
    assert_eq!(entry["state"], "current", "{entry}");
    assert_eq!(entry["version"], "0.177.4");
    preserved(&lab, &mut host, &before);
    host.quit();

    let mut host = lab.launch();
    let reopened = host.read("hello");
    assert_eq!(codex(&reopened)["account"], codex(&before)["account"]);
    preserved(&lab, &mut host, &before);
    // The explicit catalog refresh is a second account check. Neither
    // verification may submit queued work or drop a retained event wait.
    let catalog = json!([{"model":"fixture","isDefault":true,"defaultReasoningEffort":"medium",
        "supportedReasoningEfforts":[{"reasoningEffort":"medium"},{"reasoningEffort":"persistent"}]}]);
    fs::write(lab.controls.join("catalog"), catalog.to_string()).unwrap();
    host.main(
        json!({"op":"verify_account","provider":"codex","account":codex(&before)["account"]}),
    );
    let refreshed = host.until(|s| codex(s)["state"] == "connected");
    assert_eq!(codex(&refreshed)["version"], "0.177.4");
    assert_eq!(codex(&refreshed)["account"], codex(&before)["account"]);
    assert_eq!(
        codex(&refreshed)["efforts"]["fixture"],
        json!(["medium", "persistent"])
    );
    preserved(&lab, &mut host, &before);
    // Drain the held input explicitly on the verified replacement. The
    // original wait must still prevent ending this assignment afterward.
    let item = &agent(&before, "main")["queue"][0]["id"];
    host.main(json!({"op":"edit","item_id":item,"text":"explicit continuation"}));
    host.main(json!({"op":"resume"}));
    let resumed = host.idle();
    assert_eq!(lab.inputs(), ["wait", "explicit continuation"]);
    let blocked = host.reject(json!({"op":"end_session","target":main_target(&resumed)}));
    assert!(
        blocked["message"]
            .as_str()
            .unwrap()
            .contains("scheduled action remains pending"),
        "{blocked}"
    );
    host.quit();
    lab.no_children();
}

#[test]
#[ignore = "requires both build-time pins from host_e2e.sh"]
fn automatic_checkpoint_then_catalog_refresh_does_not_release_held_text() {
    let lab = Lab::new();
    lab.mark("event-only-wait");
    let mut host = lab.adopt();
    host.main(json!({"op":"connect","provider":"codex","auth_source":"cli"}));
    host.select_model();
    let before = hold_input(&lab, &mut host);
    let (mut host, before, _) = stage_replacement(host, before);
    let sync = json!({"op":"sync_provider","provider":"codex","account":codex(&before)["account"]});
    host.main(sync.clone());
    assert_eq!(status(&mut host)["state"], "current");
    preserved(&lab, &mut host, &before);
    host.quit();

    let mut host = lab.launch();
    let reopened = host.read("hello");
    assert_eq!(codex(&reopened)["automatic_update"], "verify");
    let catalog = json!([{"model":"fixture","isDefault":true,"defaultReasoningEffort":"medium",
        "supportedReasoningEfforts":[{"reasoningEffort":"medium"},{"reasoningEffort":"persistent"}]}]);
    fs::write(lab.controls.join("catalog"), catalog.to_string()).unwrap();
    host.main(sync);
    let ready = host.until(|s| codex(s)["state"] == "connected");
    assert_eq!(codex(&ready)["account"], codex(&before)["account"]);
    assert_eq!(
        codex(&ready)["efforts"]["fixture"],
        json!(["medium", "persistent"])
    );
    assert!(codex(&ready)["automatic_update"].is_null());
    preserved(&lab, &mut host, &before);
    host.quit();
    lab.no_children();
}

#[test]
#[ignore = "requires both build-time pins from host_e2e.sh"]
fn automatic_recovery_cannot_grant_new_codex_hook_consent() {
    let lab = Lab::new();
    let mut host = lab.adopt();
    host.main(json!({"op":"connect","provider":"codex","auth_source":"cli"}));
    host.select_model();
    let before = hold_input(&lab, &mut host);
    let (mut host, before, _) = stage_replacement(host, before);
    lab.mark("new-managed-hook");
    let accounts = count(&lab, "account/read");
    let reads = count(&lab, "thread/read");
    let check = json!({"op":"sync_provider","provider":"codex","account":codex(&before)["account"],
        "target":main_target(&before)});
    host.reject(check.clone());
    assert_eq!(count(&lab, "hooks/list"), 1);
    assert_eq!(count(&lab, "account/read"), accounts);
    assert_eq!(count(&lab, "thread/read"), reads);
    assert_eq!(count(&lab, "thread/resume"), 0);
    assert_eq!(lab.inputs(), ["wait"]);
    assert_ne!(status(&mut host)["state"], "current");
    host.reject(check);
    assert_eq!(count(&lab, "hooks/list"), 1);
    assert_eq!(
        agent(&host.read("snapshot"), "main")["queue"],
        agent(&before, "main")["queue"]
    );
    host.quit();
    lab.no_children();
}

#[test]
#[ignore = "requires both build-time pins from host_e2e.sh"]
fn active_turn_fences_provider_changes_until_its_verified_exit() {
    let lab = Lab::new();
    let mut host = lab.adopt();
    host.main(json!({"op":"connect","provider":"codex","auth_source":"cli"}));
    host.select_model();
    host.queue("wait");
    let busy = host.busy();
    let source = std::env::var("MULTPLX_TEST_CODEX_NEXT").unwrap();
    let target = main_target(&busy);
    host.reject(json!({"op":"adopt_provider","target":target,"provider":"codex","path":source}));
    host.reject(json!({"op":"sync_provider","target":target,"provider":"codex","account":codex(&busy)["account"]}));
    assert_eq!(status(&mut host)["version"], "0.174.0");
    assert_eq!(count(&lab, "thread/resume"), 0);
    lab.mark("finish-wait");
    let before = host.idle();
    let (mut host, before, request) = stage_replacement(host, before);
    host.accept(request);
    let after = host.read("snapshot");
    assert_eq!(
        main_target(&after)["session_id"],
        main_target(&before)["session_id"]
    );
    assert_eq!(
        agent(&after, "main")["messages"],
        agent(&before, "main")["messages"]
    );
    assert_eq!(lab.inputs(), ["wait"]);
    assert_eq!(count(&lab, "turn/start"), 1);
    assert_eq!(count(&lab, "thread/resume"), 1);
    host.quit();
    lab.no_children();
}
