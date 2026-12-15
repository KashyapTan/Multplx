use super::*;

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn cursor_requires_current_consent_and_never_replays_a_revoked_grant() {
    let lab = Lab::new();
    let mut h = adopt(&lab, "cursor");
    let s = connect(&mut h, &lab, "cursor", "private");
    assert_ne!(provider(&s, "cursor")["plan_approved"], true);
    assert!(provider(&s, "cursor")["roles"].is_null());
    h.reject(batch_for(&s, "cursor", "unapproved"));
    h.reject(select(&s, "cursor"));
    for (field, value) in [
        ("account", "other"),
        ("auth_source", "cli"),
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
    let reconnected = connect(&mut h, &lab, "cursor", "private");
    assert_ne!(provider(&reconnected, "cursor")["plan_approved"], true);
    assert!(lab.inputs().is_empty());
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
    // Restore the private profile with a fresh package directory while the
    // host is offline. Let the real registry verify and publish the new copy.
    let prior = lab.path.join("prior-cursor");
    fs::rename(&pool, &prior).unwrap();
    fs::DirBuilder::new().mode(0o700).create(&pool).unwrap();
    fs::rename(prior.join("profile"), pool.join("profile")).unwrap();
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
        .join("Workspace/artifacts/providers/cursor/profile");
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
    let changed = verified(&mut h, &lab, name);
    assert_ne!(provider(&changed, name)["account"], *account);
    h.reject(json!({"op":"resume","target":main_target(&changed),"account":provider(&changed,name)["account"]}));
    h.reject(
        json!({"op":"send","target":main_target(&changed),"mode":"queue","text":"wrong recipient"}),
    );
    assert_eq!(lab.inputs(), ["wait"]);
    assert_eq!(agent(&h.read("snapshot"), "main")["queue"], retained);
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

#[cfg(target_os = "macos")]
#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn claude_private_work_cannot_move_to_the_same_cli_identity() {
    let lab = Lab::new();
    let mut h = conversation(&lab, "claude");
    let stopped = interrupt_and_save(&lab, &mut h);
    let mut h = lab.launch();
    h.read("hello");
    h.main(json!({"op":"disconnect","provider":"claude","account":provider(&stopped,"claude")["account"]}));
    let dir = lab
        .path
        .join("Workspace/artifacts/providers/claude/cli-profile");
    for path in [&dir, &dir.join(".claude")] {
        fs::DirBuilder::new().mode(0o700).create(path).unwrap();
    }
    let cli = connect(&mut h, &lab, "claude", "cli");
    assert_ne!(
        provider(&cli, "claude")["account"],
        provider(&stopped, "claude")["account"]
    );
    h.reject(json!({"op":"resume","target":main_target(&cli),"account":provider(&cli,"claude")["account"]}));
    assert_eq!(
        agent(&h.read("snapshot"), "main")["queue"],
        agent(&stopped, "main")["queue"]
    );
    assert_eq!(lab.inputs(), ["wait"]);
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
