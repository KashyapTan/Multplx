//! All accounts and profile identities belong to a disposable controlled peer.
use super::*;

#[path = "cli/recheck.rs"]
mod recheck;

fn connect(host: &mut Host) {
    host.main(json!({"op":"connect","provider":"codex","auth_source":"cli"}));
}

pub(super) fn no_auth_changes(lab: &Lab) {
    assert!(lab.events().iter().all(|e| !matches!(
        e["event"].as_str(),
        Some("account/login/start" | "account/login/cancel" | "account/logout")
    )));
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn native_marketplace_and_server_settings_survive_start_and_resume() {
    let lab = Lab::new();
    let mut h = lab.adopt();
    let profile = lab
        .path
        .join("Workspace/artifacts/providers/codex/cli-profile");
    fs::DirBuilder::new().mode(0o700).create(&profile).unwrap();
    let path = profile.join("config.toml");
    let settings = r#"
        [marketplaces.internal]
        source = "git"
        url = "ssh://git@git.example.invalid/org/catalog.git"
        [plugins."manuals@internal"]
        enabled = true
        future_option = "handled-by-codex"
        [plugins."manuals@internal".mcp_servers.docs]
        url = "https://docs.example.invalid/custom/mcp"
        [mcp_servers."local.test"]
        command="/usr/bin/false"
        env={SYNTHETIC="profile-only-sentinel"}
        [mcp_servers.remote]
        url="https://example.invalid"
        enabled=false
        [skills]
        include_instructions=true
    "#;
    fs::write(&path, settings).unwrap();
    connect(&mut h);
    h.select_model();
    h.queue("first");
    let first = h.idle();
    // A new registration in the same profile is not an account change.
    let changed = format!("{settings}\n[mcp_servers.another]\ncommand='/usr/bin/false'\n");
    fs::write(&path, &changed).unwrap();
    h.queue("second");
    let second = h.idle();
    assert_eq!(
        main_target(&first)["session_id"],
        main_target(&second)["session_id"]
    );
    assert_eq!(codex(&first)["account"], codex(&second)["account"]);
    assert!(main_target(&first)["session_id"].is_string());
    for snapshot in [&first, &second] {
        let wire = snapshot.to_string();
        assert!(!wire.contains("profile-only-sentinel"));
        assert!(!wire.contains("git.example.invalid"));
    }
    h.quit();
    let events = lab.events();
    assert_eq!(
        events
            .iter()
            .filter(|e| e["event"] == "cli-servers-native")
            .count(),
        3
    );
    assert!(!events.iter().any(|e| e["event"] == "mcpServerStatus/list"));
    assert_eq!(lab.inputs(), ["first", "second"]);
    assert_eq!(fs::read_to_string(path).unwrap(), changed);
    no_auth_changes(&lab);
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn disconnect_is_local_after_restart_and_preserves_the_thread_binding() {
    let lab = Lab::new();
    let mut h = lab.adopt();
    assert_eq!(codex(&h.read("snapshot"))["supports_cli_login"], true);
    connect(&mut h);
    h.select_model();
    let first = h.read("snapshot");
    let account = &codex(&first)["account"];
    assert!(account.as_str().unwrap().starts_with("cli:"));
    assert_eq!(codex(&first)["auth_source"], "cli");
    assert!(lab.inputs().is_empty());
    let disconnect = |s: &Value| json!({"op":"disconnect","target":main_target(s),"provider":"codex","account":account});
    h.queue("wait");
    let busy = h.busy();
    h.reject(disconnect(&busy));
    lab.mark("finish-wait");
    h.idle();
    h.quit();
    let mut h = lab.launch();
    let reopened = h.read("hello");
    assert_eq!(codex(&reopened)["account"], *account);
    assert_eq!(codex(&reopened)["auth_source"], "cli");
    h.main(json!({"op":"refresh_usage","provider":"codex","account":account}));
    assert_eq!(
        lab.events()
            .iter()
            .filter(|e| e["event"] == "accountSession/list")
            .count(),
        4
    );
    let before = lab.events().len();
    h.reject(json!({"op":"sign_out","target":main_target(&reopened),"provider":"codex","account":account}));
    h.reject(json!({"op":"connect","target":main_target(&reopened),"provider":"codex"}));
    h.reject(json!({"op":"disconnect","target":main_target(&reopened),"provider":"codex","account":"stale"}));
    let mut request = disconnect(&reopened);
    request["id"] = json!("local-disconnect");
    assert_eq!(h.accept(request.clone()), h.accept(request));
    assert_eq!(lab.events().len(), before);
    let installed = h.read("snapshot");
    assert_eq!(codex(&installed)["state"], "installed");
    assert!(codex(&installed)["account"].is_null());
    assert_eq!(main_target(&installed), main_target(&reopened));
    lab.mark("preferences-account");
    connect(&mut h);
    h.until(|s| codex(s)["state"] == "failed");
    fs::remove_file(lab.controls.join("preferences-account")).unwrap();
    let detached = h.read("snapshot");
    assert!(codex(&detached)["account"].is_null());
    assert_eq!(main_target(&detached), main_target(&reopened));
    let refused = h.reject(json!({"op":"connect","provider":"codex","auth_source":"private","target":main_target(&detached)}));
    assert_eq!(refused["code"], "unsupported");
    h.reject(
        json!({"op":"send","mode":"queue","target":main_target(&detached),"text":"wrong source"}),
    );
    connect(&mut h);
    let restored = h.until(|s| codex(s)["state"] == "connected");
    assert_eq!(codex(&restored)["account"], *account);
    assert_eq!(codex(&restored)["auth_source"], "cli");
    h.queue("resumed");
    let after = h.idle();
    assert_eq!(
        main_target(&after)["session_id"],
        main_target(&reopened)["session_id"]
    );
    h.quit();
    assert_eq!(lab.inputs(), ["wait", "resumed"]);
    no_auth_changes(&lab);
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn native_store_selection_is_allowed_but_ambiguous_sessions_cannot_connect() {
    let lab = Lab::new();
    let mut h = lab.adopt();
    lab.mark("ambiguous-auth-store");
    lab.mark("ambiguous-session");
    connect(&mut h);
    let failed = h.until(|s| codex(s)["state"] == "failed");
    assert!(codex(&failed)["account"].is_null());
    assert!(codex(&failed)["login_url"].is_null());
    assert!(
        lab.events()
            .iter()
            .any(|e| e["event"] == "accountSession/list")
    );
    assert!(!lab.events().iter().any(|e| e["event"] == "model/list"));
    fs::remove_file(lab.controls.join("ambiguous-session")).unwrap();
    connect(&mut h);
    h.select_model();
    h.quit();
    no_auth_changes(&lab);
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn signed_out_preview_never_prompts() {
    let lab = Lab::new();
    let mut h = lab.adopt();
    lab.mark("signed-out");
    h.main(json!({"op":"connect","provider":"codex","auth_source":"cli","preview":true}));
    let preview = h.until(|s| codex(s)["state"] == "signed_out");
    assert!(codex(&preview)["account"].is_null());
    assert!(codex(&preview)["login_url"].is_null());
    assert!(codex(&preview)["preview"].is_null());
    h.quit();
    assert_eq!(
        lab.events()
            .iter()
            .filter(|e| e["event"] == "account/read")
            .count(),
        1
    );
    assert!(lab.inputs().is_empty());
    no_auth_changes(&lab);
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn changed_account_or_profile_cannot_refresh() {
    let lab = Lab::new();
    let mut h = lab.adopt();
    connect(&mut h);
    h.select_model();
    let before = h.read("snapshot");
    let refresh = json!({"op":"refresh_usage","target":main_target(&before),"provider":"codex","account":codex(&before)["account"]});
    lab.mark("preferences-account");
    h.reject(refresh.clone());
    let stale = h.read("snapshot");
    let account = &codex(&before)["account"];
    assert_eq!(codex(&stale)["state"], "verification_required");
    assert_eq!(codex(&stale)["account"], *account);
    assert_eq!(codex(&stale)["auth_source"], "cli");
    assert!(codex(&stale)["models"].as_array().unwrap().is_empty());
    assert!(codex(&stale)["roles"].is_null());
    assert!(codex(&stale)["usage"].is_null());
    h.reject(
        json!({"op":"send","target":main_target(&stale),"mode":"queue","text":"wrong account"}),
    );
    h.reject(json!({"op":"verify_account","target":main_target(&stale),"provider":"codex","account":"wrong"}));
    let verify = json!({"op":"verify_account","target":main_target(&stale),"provider":"codex","account":account});
    h.reject(verify.clone());
    fs::remove_file(lab.controls.join("preferences-account")).unwrap();
    h.accept(verify.clone());
    let restored = h.read("snapshot");
    assert_eq!(codex(&restored)["state"], "connected");
    assert_eq!(codex(&restored)["account"], *account);
    assert_eq!(codex(&restored)["roles"], codex(&before)["roles"]);
    assert_eq!(codex(&restored)["models"], codex(&before)["models"]);
    lab.mark("signed-out");
    h.reject(refresh.clone());
    assert_eq!(codex(&h.read("snapshot"))["state"], "verification_required");
    h.reject(verify.clone());
    fs::remove_file(lab.controls.join("signed-out")).unwrap();
    h.accept(verify);
    let count = lab.events().len();
    let path = lab
        .path
        .join("Workspace/artifacts/providers/codex/cli-profile");
    fs::rename(&path, path.with_extension("old")).unwrap();
    fs::DirBuilder::new().mode(0o700).create(&path).unwrap();
    h.reject(refresh);
    assert_eq!(codex(&h.read("snapshot"))["state"], "verification_required");
    h.quit();
    let mut h = lab.launch();
    let reopened = h.read("hello");
    assert_eq!(codex(&reopened)["state"], "verification_required");
    h.reject(json!({"op":"verify_account","target":main_target(&reopened),"provider":"codex","account":account}));
    h.main(json!({"op":"disconnect","provider":"codex","account":account}));
    assert_eq!(lab.events().len(), count);
    h.quit();
    no_auth_changes(&lab);
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn account_drift_holds_the_queued_turn_until_explicit_resume() {
    let lab = Lab::new();
    let mut h = lab.adopt();
    connect(&mut h);
    h.select_model();
    h.queue("first");
    let idle = h.idle();
    let account = &codex(&idle)["account"];
    lab.mark("preferences-account");
    h.queue("held");
    let blocked = h.until(|s| agent(s, "main")["paused"] == true);
    assert_eq!(agent(&blocked, "main")["queue"][0]["text"], "held");
    assert_eq!(codex(&blocked)["state"], "verification_required");
    assert!(codex(&blocked)["roles"].is_null());
    h.reject(json!({"op":"resume","target":main_target(&blocked),"account":account}));
    assert!(!lab.events().iter().any(|e| e["event"] == "thread/resume"));
    h.main(json!({"op":"disconnect","provider":"codex","account":account}));
    let detached = h.read("snapshot");
    let next = std::env::var("MULTPLX_TEST_CODEX_NEXT").unwrap();
    h.reject(json!({"op":"adopt_provider","provider":"codex","target":main_target(&detached),"path":next}));
    assert_eq!(main_target(&h.read("snapshot")), main_target(&detached));
    assert_eq!(lab.inputs(), ["first"]);
    fs::remove_file(lab.controls.join("preferences-account")).unwrap();
    connect(&mut h);
    let restored = h.until(|s| codex(s)["state"] == "connected");
    assert_eq!(codex(&restored)["account"], *account);
    assert_eq!(agent(&restored, "main")["paused"], true);
    assert_eq!(agent(&restored, "main")["queue"][0]["text"], "held");
    assert_eq!(lab.inputs(), ["first"]);
    h.main(json!({"op":"resume","account":account}));
    h.idle();
    h.quit();
    assert_eq!(lab.inputs(), ["first", "held"]);
    no_auth_changes(&lab);
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn backend_mode_is_verified_and_not_silently_switched() {
    let lab = Lab::new();
    let mut h = lab.adopt();
    let profile = lab
        .path
        .join("Workspace/artifacts/providers/codex/cli-profile");
    fs::DirBuilder::new().mode(0o700).create(&profile).unwrap();
    let path = profile.join("config.toml");
    fs::write(
        &path,
        "cli_auth_credentials_store='keyring'\nmodel='fixture'",
    )
    .unwrap();
    lab.mark("reported-keyring");
    connect(&mut h);
    h.select_model();
    let before = h.read("snapshot");
    let events = lab.events().len();
    fs::write(&path, "cli_auth_credentials_store='auto'").unwrap();
    h.reject(json!({"op":"refresh_usage","target":main_target(&before),"provider":"codex","account":codex(&before)["account"]}));
    assert_eq!(lab.events().len(), events);
    h.quit();
    no_auth_changes(&lab);
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
// Controlled binaries are staged by digest for the test harness. Replacing
// the input path must never swap the approved peer under an existing session.
fn replacing_a_fixture_source_cannot_swap_the_approved_peer() {
    let lab = Lab::new();
    let source = lab.controls.join("external-codex");
    fs::copy(std::env::var("MULTPLX_TEST_CODEX_PEER").unwrap(), &source).unwrap();
    let mut host = lab.launch();
    host.read("hello");
    host.main(json!({"op":"adopt_provider","provider":"codex","path":source}));
    connect(&mut host);
    host.select_model();
    host.queue("first");
    let before = host.idle();
    host.quit();
    fs::copy(std::env::var("MULTPLX_TEST_CODEX_NEXT").unwrap(), &source).unwrap();
    let mut host = lab.launch();
    let after = host.read("hello");
    assert_eq!(codex(&after)["state"], "connected");
    assert_eq!(codex(&after)["version"], "0.174.0");
    assert_eq!(codex(&after)["account"], codex(&before)["account"]);
    host.queue("second");
    let resumed = host.idle();
    assert_eq!(
        main_target(&resumed)["session_id"],
        main_target(&before)["session_id"]
    );
    assert_eq!(lab.inputs(), ["first", "second"]);
    host.quit();
    no_auth_changes(&lab);
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn four_workers_share_cli_profile() {
    use std::collections::BTreeSet;

    let lab = Lab::new();
    let mut host = lab.adopt();
    let profile = lab
        .path
        .join("Workspace/artifacts/providers/codex/cli-profile");
    fs::DirBuilder::new().mode(0o700).create(&profile).unwrap();
    let path = profile.join("config.toml");
    let settings = r#"
        notify=["/usr/bin/false"]
        [agents]
        max_threads=3
        max_depth=2
        [shell_environment_policy]
        inherit="core"
        exclude=["*_TOKEN"]
        include_only=["PATH","LANG"]
        ignore_default_excludes=false
        [features]
        multi_agent=true
        plugins=true
        [plugins."sample@local"]
        enabled=true
        [skills]
        include_instructions=true
        [mcp_servers."sample.local"]
        command="/usr/bin/false"
        env={SAMPLE="no-profile-values-on-wire"}
    "#;
    fs::write(&path, settings).unwrap();
    connect(&mut host);
    host.select_model();
    let connected = host.read("snapshot");
    let account = &codex(&connected)["account"];
    assert_eq!(codex(&connected)["auth_source"], "cli");
    assert!(account.as_str().unwrap().starts_with("cli:"));
    assert!(lab.inputs().is_empty());

    // Chat owns one slot. A fourth worker must wait at four total slots
    // and run at five without editing the provider's own agent settings.
    let resize = |expected: u16, limit: u16| {
        json!({"op":"settings",
        "action":{"kind":"save_concurrency","expected":expected,"limit":limit}})
    };
    host.main(resize(multplx_host::protocol::DEFAULT_ACTIVE_TURNS, 4));
    let items = (0..4)
        .map(|i| {
            let id = format!("worker{i}");
            json!({"id":id,"name":id,"role":"researcher","provider":"codex","model":"fixture",
            "text":format!("capacity-stall-{i}")})
        })
        .collect::<Vec<_>>();
    host.main(json!({"op":"batch","items":items}));
    let held = host.until(|s| {
        let rows = s["agents"].as_array().unwrap();
        rows.iter().filter(|a| a["state"] == "busy").count() == 3
            && rows.iter().any(|a| a["state"] == "blocked")
    });
    let waiting = held["agents"]
        .as_array()
        .unwrap()
        .iter()
        .find(|a| a["state"] == "blocked")
        .unwrap();
    assert!(
        waiting["reason"]
            .as_str()
            .unwrap()
            .contains("reserved for main Chat")
    );
    assert_eq!(lab.inputs().len(), 3);
    host.main(resize(4, 5));
    let peak = host.until(|s| {
        s["agents"]
            .as_array()
            .unwrap()
            .iter()
            .filter(|a| a["state"] == "busy" && a["target"]["turn_id"].is_string())
            .count()
            == 4
    });
    let slots = host.ask(json!({"op":"settings","target":main_target(&peak),
        "action":{"kind":"concurrency"}}));
    assert_eq!(slots["value"]["active"], 4);
    assert_eq!(slots["value"]["limit"], 5);
    let events = lab.events();
    assert!(!events.iter().any(|e| e["event"] == "terminal"));
    let mut sessions = BTreeSet::new();
    for item in &items {
        let worker = agent(&peak, item["id"].as_str().unwrap());
        assert_eq!(worker["parent_id"], main_target(&peak)["conversation_id"]);
        let target = &worker["target"];
        assert!(sessions.insert(target["session_id"].as_str().unwrap()));
        assert!(events.iter().any(|e| e["event"] == "input"
            && e["session"] == target["session_id"]
            && e["turn"] == target["turn_id"]
            && e["data"] == item["text"]));
    }
    lab.mark("finish-wait");
    host.until(|s| {
        s["agents"]
            .as_array()
            .unwrap()
            .iter()
            .all(|a| a["state"] == "idle")
    });
    host.quit();
    lab.no_children();

    let mut host = lab.launch();
    let reopened = host.read("hello");
    assert_eq!(codex(&reopened)["account"], *account);
    assert_eq!(codex(&reopened)["auth_source"], "cli");
    assert!(!reopened.to_string().contains("no-profile-values-on-wire"));
    host.quit();
    assert_eq!(fs::read_to_string(path).unwrap(), settings);
    assert_eq!(lab.inputs().len(), 4);
    assert_eq!(
        events
            .iter()
            .filter(|e| e["event"] == "cli-servers-native")
            .count(),
        5
    );
    assert!(!events.iter().any(|e| e["event"] == "mcpServerStatus/list"));
    no_auth_changes(&lab);
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn native_shell_preferences_do_not_override_local_execution_policy() {
    let lab = Lab::new();
    let mut host = lab.adopt();
    let profile = lab
        .path
        .join("Workspace/artifacts/providers/codex/cli-profile");
    fs::DirBuilder::new().mode(0o700).create(&profile).unwrap();
    let settings = "[shell_environment_policy]\ninherit='none'\nexclude=['SYNTHETIC_PRIVATE']\n";
    let config = profile.join("config.toml");
    fs::write(&config, settings).unwrap();
    lab.mark("relaxed-shell");
    lab.mark("deny-local");
    connect(&mut host);
    let failed = host.until(|s| codex(s)["state"] == "failed");
    let info = codex(&failed);
    assert!(info["account"].is_null());
    assert!(info["reason"].as_str().is_some_and(|s| !s.is_empty()));
    assert!(!failed.to_string().contains("SYNTHETIC_PRIVATE"));
    let events = lab.events();
    assert!(
        events
            .iter()
            .any(|e| e["event"] == "configRequirements/read")
    );
    assert!(!events.iter().any(|e| e["event"] == "account/read"));
    assert!(lab.inputs().is_empty());
    fs::remove_file(lab.controls.join("deny-local")).unwrap();
    connect(&mut host);
    host.select_model();
    host.queue("native policy");
    let after = host.idle();
    assert!(!after.to_string().contains("SYNTHETIC_PRIVATE"));
    assert_eq!(lab.inputs(), ["native policy"]);
    assert_eq!(fs::read_to_string(config).unwrap(), settings);
    host.quit();
    lab.no_children();
    no_auth_changes(&lab);
}
