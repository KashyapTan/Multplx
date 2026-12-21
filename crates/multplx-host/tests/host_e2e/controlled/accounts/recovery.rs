use super::*;

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn cursor_requires_current_consent_and_never_replays_a_revoked_grant() {
    let lab = Lab::new();
    let mut h = adopt(&lab, "cursor");
    let s = connect(&mut h, &lab, "cursor", "cli");
    assert_ne!(provider(&s, "cursor")["plan_approved"], true);
    assert!(provider(&s, "cursor")["roles"].is_null());
    h.reject(batch_for(&s, "cursor", "unapproved"));
    h.reject(select(&s, "cursor"));
    for (field, value) in [
        ("account", "other"),
        ("auth_source", "private"),
        ("provider", "claude"),
    ] {
        let mut mismatch = consent(&s, true);
        mismatch[field] = json!(value);
        h.reject(mismatch);
    }
    let mut old = consent(&s, true);
    old["id"] = json!("plan-grant");
    let receipt = h.accept(old.clone());
    let allowed = h.read("snapshot");
    h.accept(select(&allowed, "cursor"));
    let current = h.read("snapshot");
    h.accept(consent(&current, false));
    assert_eq!(h.accept(old), receipt);
    let revoked = h.read("snapshot");
    assert_ne!(provider(&revoked, "cursor")["plan_approved"], true);
    h.reject(json!({"op":"send","mode":"queue","target":main_target(&revoked),"text":"revoked"}));
    h.reject(batch_for(&revoked, "cursor", "revoked"));
    assert!(lab.inputs().is_empty());
    h.quit();
    let mut h = lab.launch();
    let reopened = h.read("hello");
    h.reject(consent(&current, true));
    assert_ne!(provider(&reopened, "cursor")["plan_approved"], true);
    h.accept(consent(&reopened, true));
    h.main(json!({"op":"disconnect","provider":"cursor","account":provider(&reopened,"cursor")["account"]}));
    let reconnected = connect(&mut h, &lab, "cursor", "cli");
    assert_ne!(provider(&reconnected, "cursor")["plan_approved"], true);
    assert!(lab.inputs().is_empty());
    h.quit();
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn cursor_metadata_recovery_and_team_switch_require_the_original_account_and_new_consent() {
    let lab = Lab::new();
    let mut h = adopt(&lab, "cursor");
    lab.mark("missing-metadata");
    h.main(json!({"op":"connect","provider":"cursor","auth_source":"cli"}));
    let failed = h.until(|s| provider(s, "cursor")["state"] == "failed");
    let info = provider(&failed, "cursor");
    assert!(
        info["reason"].as_str().unwrap().contains("account details"),
        "{info}"
    );
    assert!(info["account"].is_null() && info["login_url"].is_null());
    assert_eq!(login_count(&lab), 0);
    fs::remove_file(lab.controls.join("missing-metadata")).unwrap();
    let ready = verified(&mut h, &lab, "cursor");
    h.accept(select(&ready, "cursor"));
    let stopped = interrupt_and_save(&lab, &mut h);
    let account = &provider(&stopped, "cursor")["account"];
    lab.mark("switch-team");
    let mut h = lab.launch();
    h.read("hello");
    h.main(json!({"op":"resume","account":account}));
    let held = h.until(|s| {
        provider(s, "cursor")["state"] == "verification_required"
            && agent(s, "main")["paused"] == true
    });
    assert_ne!(provider(&held, "cursor")["plan_approved"], true);
    assert_eq!(&provider(&held, "cursor")["account"], account);
    assert_eq!(agent(&held, "main")["queue"][0]["text"], "retained");
    h.reject(consent(&held, true));
    let verify = json!({"op":"verify_account","provider":"cursor","account":account,"target":main_target(&held)});
    h.reject(verify.clone());
    fs::remove_file(lab.controls.join("switch-team")).unwrap();
    h.accept(verify);
    let original = h.read("snapshot");
    assert_eq!(provider(&original, "cursor")["state"], "connected");
    assert_ne!(provider(&original, "cursor")["plan_approved"], true);
    let resume = json!({"op":"resume","account":account,"target":main_target(&original)});
    h.reject(resume.clone());
    assert_eq!(lab.inputs(), ["wait"]);
    h.accept(consent(&original, true));
    h.accept(resume);
    assert_eq!(
        main_target(&h.idle())["session_id"],
        main_target(&stopped)["session_id"]
    );
    assert_eq!(lab.inputs(), ["wait", "retained"]);
    assert_eq!(login_count(&lab), 0);
    h.quit();
    lab.no_children();
}

fn interrupt_and_save(lab: &Lab, h: &mut Host) -> Value {
    h.queue("wait");
    h.busy();
    h.queue("retained");
    let stopped = paused_with_queue(h);
    assert_eq!(agent(&stopped, "main")["queue"][0]["text"], "retained");
    assert_eq!(lab.inputs(), ["wait"]);
    h.quit();
    lab.no_children();
    stopped
}

fn relocate_cursor(lab: &Lab) {
    use multplx_host::providers::Registry;
    let home = lab.path.join("Workspace");
    let pool = home.join("artifacts/providers/cursor");
    let before = Registry::load(&home).installation("cursor").unwrap();
    // Restore the CLI profile with a fresh package directory while the
    // host is offline. Let the real registry verify and publish the new copy.
    let prior = lab.path.join("prior-cursor");
    fs::rename(&pool, &prior).unwrap();
    fs::DirBuilder::new().mode(0o700).create(&pool).unwrap();
    fs::rename(prior.join("cli-profile"), pool.join("cli-profile")).unwrap();
    let peer = PathBuf::from(std::env::var_os("MULTPLX_TEST_CURSOR_PEER").unwrap());
    let registry = Registry::load(&home);
    registry.adopt("cursor", &peer).unwrap();
    let restored = registry.installation("cursor").unwrap();
    assert_ne!(restored.resolved, before.resolved);
    assert_eq!(restored.sha256, before.sha256);
    assert_eq!(restored.version, before.version);
}

fn cursor_update(h: &mut Host) -> Value {
    let snapshot = h.read("snapshot");
    let reply =
        h.ask(json!({"op":"update","target":main_target(&snapshot),"action":{"kind":"status"}}));
    reply["value"]["components"]
        .as_array()
        .unwrap()
        .iter()
        .find(|row| row["component"] == "cursor")
        .unwrap()
        .clone()
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn cursor_checkpoint_requires_the_original_scratch_directory_and_never_sends_a_turn() {
    let lab = Lab::new();
    let mut h = conversation(&lab, "cursor");
    let stopped = interrupt_and_save(&lab, &mut h);
    let session = &main_target(&stopped)["session_id"];
    let mut dirs = fs::read_dir(lab.path.join("Workspace/artifacts/scratch")).unwrap();
    let scratch = dirs.next().unwrap().unwrap().path();
    assert!(dirs.next().is_none());
    relocate_cursor(&lab);
    lab.mark("verify-cursor-checkpoint");
    let mut h = lab.launch();
    let reopened = h.read("hello");
    let status = cursor_update(&mut h);
    assert_eq!(status["can_recover"], true, "{status}");
    assert_eq!(status["candidate"], status["version"]);
    let request = json!({"op":"update","id":"restore-cursor","target":main_target(&reopened),
        "action":{"kind":"recover","component":"cursor","expected":status["expected"]}});

    // An identical path with a different directory identity must fail
    // before the first provider process or durable recovery reservation.
    let original = lab.path.join("original-scratch");
    fs::rename(&scratch, &original).unwrap();
    fs::DirBuilder::new().mode(0o700).create(&scratch).unwrap();
    let before = lab.events();
    let refused = h.reject(request.clone());
    assert_eq!(refused["code"], "invalid_state", "{refused}");
    assert_eq!(lab.events(), before);
    assert_eq!(cursor_update(&mut h), status);
    fs::remove_dir(&scratch).unwrap();
    fs::rename(original, scratch).unwrap();

    // Restoring the original directory permits the same request. Replaying
    // the receipt must not open the saved checkpoint a second time.
    let receipt = h.accept(request.clone());
    assert_eq!(h.accept(request), receipt);
    assert_eq!(cursor_update(&mut h)["state"], "current");
    h.quit();
    lab.no_children();

    let mut h = lab.launch();
    let after = h.read("hello");
    assert_eq!(cursor_update(&mut h)["state"], "current");
    let row = agent(&after, "main");
    assert_eq!(&main_target(&after)["session_id"], session);
    assert_eq!(row["messages"], agent(&stopped, "main")["messages"]);
    assert_eq!(row["queue"], agent(&stopped, "main")["queue"]);
    assert_eq!(row["paused"], true);
    let account = provider(&after, "cursor");
    assert_eq!(account["state"], "connected");
    assert_eq!(account["account"], provider(&stopped, "cursor")["account"]);
    assert_eq!(account["plan_approved"], true);
    h.quit();
    lab.no_children();
    let events = lab.events();
    let observed = &events[before.len()..];
    let actions: Vec<_> = observed
        .iter()
        .map(|e| e["event"].as_str().unwrap())
        .collect();
    assert_eq!(
        actions,
        [
            "status",
            "initialize",
            "cursor/list_available_models",
            "session/list",
            // Confirm the native identity again before reopening saved work.
            "status",
            "session/load",
            "resume"
        ],
        "{observed:?}"
    );
    assert_eq!(&observed.last().unwrap()["session"], session);
    assert_eq!(lab.inputs(), ["wait"]);
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn cursor_replaced_profile_cannot_dispatch_saved_work() {
    let lab = Lab::new();
    let mut h = conversation(&lab, "cursor");
    let stopped = interrupt_and_save(&lab, &mut h);
    let dir = lab
        .path
        .join("Workspace/artifacts/providers/cursor/cli-profile/.cursor");
    fs::rename(&dir, lab.controls.join("former")).unwrap();
    fs::DirBuilder::new().mode(0o700).create(&dir).unwrap();
    let mut h = lab.launch();
    let reopened = h.read("hello");
    assert_ne!(provider(&reopened, "cursor")["state"], "connected");
    assert_ne!(provider(&reopened, "cursor")["plan_approved"], true);
    assert_eq!(
        agent(&reopened, "main")["queue"],
        agent(&stopped, "main")["queue"]
    );
    let mut grant = consent(&stopped, true);
    grant["target"] = main_target(&reopened).clone();
    h.reject(grant);
    let before = lab.events();
    h.reject(json!({"op":"resume","target":main_target(&reopened)}));
    h.reject(
        json!({"op":"send","target":main_target(&reopened),"mode":"queue","text":"wrong profile"}),
    );
    let after = h.read("snapshot");
    assert_eq!(
        agent(&after, "main")["queue"],
        agent(&stopped, "main")["queue"]
    );
    assert_eq!(agent(&after, "main")["paused"], true);
    assert_eq!(lab.events(), before);
    assert_eq!(lab.inputs(), ["wait"]);
    h.quit();
    lab.no_children();
}

fn changed_account(name: &str) {
    let lab = Lab::new();
    let mut h = conversation(&lab, name);
    let stopped = interrupt_and_save(&lab, &mut h);
    lab.mark("changed-account");
    let mut h = lab.launch();
    let reopened = h.read("hello");
    let account = &provider(&stopped, name)["account"];
    assert_eq!(account, &provider(&reopened, name)["account"]);
    h.main(json!({"op":"resume","account":account}));
    let rejected = h.until(|s| {
        agent(s, "main")["paused"] == true
            && lab
                .events()
                .iter()
                .any(|e| e["event"] == "status" && e["data"]["email"] == "changed@example.invalid")
    });
    // An attempted launch that fails before input requeues the original
    // message with its edit revision advanced exactly once.
    let mut retained = agent(&stopped, "main")["queue"].clone();
    let message = retained[0]["id"]
        .as_str()
        .unwrap()
        .strip_suffix("@1")
        .unwrap();
    retained[0]["id"] = json!(format!("{message}@2"));
    assert_eq!(agent(&rejected, "main")["queue"], retained);
    if name == "cursor" {
        assert_ne!(provider(&rejected, name)["plan_approved"], true);
    } else {
        assert_eq!(provider(&rejected, name)["state"], "verification_required");
        assert_eq!(&provider(&rejected, name)["account"], account);
        assert!(
            provider(&rejected, name)["models"]
                .as_array()
                .unwrap()
                .is_empty()
        );
        assert!(provider(&rejected, name)["roles"].is_null());
        let verify = json!({"op":"verify_account","provider":name,"account":account,"target":main_target(&rejected)});
        h.reject(verify.clone());
        fs::remove_file(lab.controls.join("changed-account")).unwrap();
        h.accept(verify);
        let restored = h.read("snapshot");
        assert_eq!(provider(&restored, name)["state"], "connected");
        assert_eq!(&provider(&restored, name)["account"], account);
        assert_eq!(agent(&restored, "main")["paused"], true);
        assert_eq!(agent(&restored, "main")["queue"], retained);
        lab.mark("changed-account");
    }
    assert_eq!(lab.inputs(), ["wait"]);
    h.main(json!({"op":"disconnect","provider":name,"account":account}));
    let changed = preview(&mut h, name);
    let other = &provider(&changed, name)["preview"]["account"];
    assert_ne!(other, account);
    h.reject(
        json!({"op":"connect","provider":name,"auth_source":"cli","target":main_target(&changed)}),
    );
    let switched = reviewed_connect(&mut h, name, other);
    for id in [other, account] {
        h.reject(json!({"op":"resume","target":main_target(&switched),"account":id}));
    }
    h.reject(json!({"op":"send","target":main_target(&switched),"mode":"queue","text":"wrong recipient"}));
    h.reject(batch_for(
        &switched,
        name,
        "must not delegate as the old account",
    ));
    assert_eq!(lab.inputs(), ["wait"]);
    assert_eq!(agent(&h.read("snapshot"), "main")["queue"], retained);
    h.main(json!({"op":"disconnect","provider":name,"account":other}));
    fs::remove_file(lab.controls.join("changed-account")).unwrap();
    let original = preview(&mut h, name);
    assert_eq!(&provider(&original, name)["preview"]["account"], account);
    let restored = reviewed_connect(&mut h, name, account);
    assert_eq!(agent(&restored, "main")["queue"], retained);
    assert_eq!(agent(&restored, "main")["paused"], true);
    assert_eq!(lab.inputs(), ["wait"]);
    h.main(json!({"op":"resume","account":account}));
    assert_eq!(
        main_target(&h.idle())["session_id"],
        main_target(&stopped)["session_id"]
    );
    assert_eq!(lab.inputs(), ["wait", "retained"]);
    h.quit();
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn claude_changed_identity_cannot_receive_retained_work() {
    changed_account("claude");
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn cursor_changed_identity_cannot_receive_retained_work() {
    changed_account("cursor");
}

fn preview(h: &mut Host, name: &str) -> Value {
    h.main(json!({"op":"connect","provider":name,"auth_source":"cli","preview":true}));
    let s = h.until(|s| {
        provider(s, name)["preview"]["account"].is_string()
            && provider(s, name)["connect_id"].is_null()
    });
    let row = provider(&s, name);
    assert!(row["account"].is_null());
    assert!(row["preview"]["verified_at_ms"].as_u64().unwrap() > 0);
    assert!(row["preview"]["matches_legacy"].is_null());
    s
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn claude_connect_requires_reviewed_identity_and_cannot_invent_a_private_migration() {
    let lab = Lab::new();
    let mut h = conversation(&lab, "claude");
    let stopped = interrupt_and_save(&lab, &mut h);
    let account = &provider(&stopped, "claude")["account"];
    let legacy = lab
        .path
        .join("Workspace/artifacts/providers/claude/profile");
    fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(&legacy)
        .unwrap();
    let marker = legacy.join("CLAUDE.md");
    fs::write(&marker, "legacy guidance").unwrap();
    let mut h = lab.launch();
    h.read("hello");
    h.main(json!({"op":"disconnect","provider":"claude","account":account}));
    let seen = preview(&mut h, "claude");
    assert_eq!(&provider(&seen, "claude")["preview"]["account"], account);
    let reviewed = json!({"op":"connect","provider":"claude","auth_source":"cli","target":main_target(&seen),"expected_account":account});
    let mut forged = reviewed.clone();
    forged["migrate_from"] = json!("detached-private");
    let mut stale = reviewed.clone();
    stale["expected_account"] = json!("cli:other");
    let before = lab.events();
    assert_eq!(h.reject(forged)["code"], "stale_target");
    assert_eq!(h.reject(stale)["code"], "stale_target");
    assert_eq!(lab.events(), before);
    lab.mark("changed-account");
    h.accept(reviewed);
    let refused = h.until(|s| provider(s, "claude")["state"] == "failed");
    assert!(provider(&refused, "claude")["account"].is_null());
    h.reject(json!({"op":"resume","target":main_target(&refused),"account":account}));
    assert_eq!(
        agent(&refused, "main")["queue"],
        agent(&stopped, "main")["queue"]
    );
    assert_eq!(
        agent(&refused, "main")["messages"],
        agent(&stopped, "main")["messages"]
    );
    assert_eq!(login_count(&lab), 0);
    assert_eq!(lab.inputs(), ["wait"]);
    fs::remove_file(lab.controls.join("changed-account")).unwrap();
    let original = preview(&mut h, "claude");
    h.accept(
        json!({"op":"connect","provider":"claude","auth_source":"cli",
        "target":main_target(&original),"expected_account":account}),
    );
    let restored = h.until(|s| provider(s, "claude")["state"] == "connected");
    assert_eq!(agent(&restored, "main")["paused"], true);
    assert_eq!(
        agent(&restored, "main")["queue"],
        agent(&stopped, "main")["queue"]
    );
    h.main(json!({"op":"resume","account":account}));
    assert_eq!(
        main_target(&h.idle())["session_id"],
        main_target(&stopped)["session_id"]
    );
    assert_eq!(lab.inputs(), ["wait", "retained"]);
    assert_eq!(fs::read_to_string(marker).unwrap(), "legacy guidance");
    h.quit();
    lab.no_children();
}

fn crash(name: &str) {
    let lab = Lab::new();
    let mut h = conversation(&lab, name);
    h.queue("wait");
    let running = h.busy();
    h.queue("pending");
    h.child.kill().unwrap();
    assert!(!h.exit().success());
    lab.no_children();
    let mut h = lab.launch();
    let reopened = h.read("hello");
    let row = agent(&reopened, "main");
    assert_eq!(row["state"], "uncertain");
    assert_eq!(row["queue"][0]["text"], "pending");
    stale_actions(&mut h, main_target(&running));
    h.reject(json!({"op":"resume","target":main_target(&reopened)}));
    assert_eq!(lab.inputs(), ["wait"]);
    h.quit();
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn claude_crash_does_not_replay() {
    crash("claude");
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn cursor_crash_does_not_replay() {
    crash("cursor");
}

fn reviewed_connect(h: &mut Host, name: &str, account: &Value) -> Value {
    h.main(json!({"op":"connect","provider":name,"auth_source":"cli","expected_account":account}));
    let s = h.until(|s| provider(s, name)["state"] == "connected");
    assert_eq!(&provider(&s, name)["account"], account);
    if name == "cursor" {
        assert_ne!(provider(&s, name)["plan_approved"], true);
        h.accept(consent(&s, true));
        return h.read("snapshot");
    }
    s
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn claude_reviewed_account_only_accepts_new_assignments() {
    let lab = Lab::new();
    // Keep main unbound so new assignments need no handoff from A's chat.
    let mut h = adopt(&lab, "claude");
    let a = verified(&mut h, &lab, "claude");
    h.accept(batch_for(&a, "claude", "first account"));
    let first = h.until(|s| agent(s, "child")["state"] == "idle");
    let original = agent(&first, "child");
    let a_id = &provider(&a, "claude")["account"];
    h.main(json!({"op":"disconnect","provider":"claude","account":a_id}));
    lab.mark("changed-account");
    let seen = preview(&mut h, "claude");
    let b_id = &provider(&seen, "claude")["preview"]["account"];
    assert_ne!(a_id, b_id);
    let b = reviewed_connect(&mut h, "claude", b_id);
    let send = |s: &Value, task: &str| json!({"op":"send","target":agent(s,task)["target"],"mode":"queue","text":"wrong account"});
    h.reject(send(&b, "child"));
    let mut assignment = batch_for(&b, "claude", "second account");
    assignment["items"][0]["id"] = json!("second");
    assignment["items"][0]["name"] = json!("Second");
    h.accept(assignment);
    let second = h.until(|s| agent(s, "second")["state"] == "idle");
    let fresh = agent(&second, "second");
    assert!(fresh["target"]["session_id"].is_string());
    assert_ne!(
        fresh["target"]["session_id"],
        original["target"]["session_id"]
    );
    for field in ["target", "queue", "messages"] {
        assert_eq!(agent(&second, "child")[field], original[field]);
    }
    h.main(json!({"op":"disconnect","provider":"claude","account":b_id}));
    fs::remove_file(lab.controls.join("changed-account")).unwrap();
    preview(&mut h, "claude");
    let restored = reviewed_connect(&mut h, "claude", a_id);
    h.reject(send(&restored, "second"));
    assert_eq!(lab.inputs(), ["first account", "second account"]);
    assert_eq!(login_count(&lab), 0);
    h.quit();
    lab.no_children();
}
