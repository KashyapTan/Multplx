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
