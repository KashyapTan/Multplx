//! A manual refresh must not sign in, start a conversation or submit a turn.
use super::*;

fn refresh(snapshot: &Value, id: &str) -> Value {
    json!({"op":"refresh_usage","id":id,"target":main_target(snapshot),"provider":"codex","account":codex(snapshot)["account"]})
}

fn assert_read_only(events: &[Value]) {
    assert!(
        events.iter().all(|e| !matches!(
            e["event"].as_str(),
            Some(
                "account/login/start"
                    | "thread/start"
                    | "thread/resume"
                    | "turn/start"
                    | "input"
                    | "account/logout"
            )
        )),
        "{events:?}"
    );
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn manual_refresh_is_account_bound_and_repeat_safe() {
    let lab = Lab::new();
    let mut host = lab.connected();
    let snapshot = host.read("snapshot");
    let request = refresh(&snapshot, "usage-1");
    let before = lab.events().len();
    let mut wrong = request.clone();
    wrong["account"] = json!("f".repeat(64));
    assert_eq!(host.reject(wrong)["code"], "stale_target");
    let mut stale = request.clone();
    stale["target"]["execution_id"] = json!("stale");
    assert_eq!(host.reject(stale)["code"], "stale_target");
    assert_eq!(lab.events().len(), before);
    lab.mark("quota-refresh");
    let receipt = host.accept(request.clone());
    let next = host.read("snapshot");
    let sample = &codex(&next)["usage"];
    assert_eq!(sample["allowed"], false);
    assert_eq!(sample["primary"], 100);
    assert_eq!(sample["primary_minutes"], 360);
    assert_eq!(sample["secondary"], 23);
    assert_eq!(sample["secondary_minutes"], 7200);
    assert!(
        sample["primary_reset_at"].as_u64().unwrap()
            > sample["observed_at_ms"].as_u64().unwrap() / 1000
    );
    assert_eq!(codex(&next)["account"], codex(&snapshot)["account"]);
    assert_eq!(main_target(&next), main_target(&snapshot));
    assert_eq!(host.accept(request.clone()), receipt);
    let events = lab.events();
    assert_eq!(
        events[before..]
            .iter()
            .filter(|e| e["event"] == "account/rateLimits/read")
            .count(),
        1
    );
    assert!(!events[before..].iter().any(|e| e["event"] == "model/list"));
    assert_read_only(&events);
    host.quit();
    let mut reopened = lab.launch();
    reopened.read("hello");
    assert_eq!(reopened.accept(request), receipt);
    assert_eq!(lab.events().len(), events.len());
    reopened.quit();
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn unavailable_usage_preserves_identity_but_changed_identity_requires_verification() {
    let lab = Lab::new();
    let mut host = lab.connected();
    lab.mark("quota-unknown");
    let snapshot = host.read("snapshot");
    host.accept(refresh(&snapshot, "unknown"));
    let now = host.read("snapshot");
    assert_eq!(codex(&now)["usage"]["primary"], 0);
    assert!(codex(&now)["usage"]["allowed"].is_null());
    fs::remove_file(lab.controls.join("quota-unknown")).unwrap();
    lab.mark("quota-expired");
    host.accept(refresh(&now, "expired"));
    let expired = host.read("snapshot");
    assert!(codex(&expired)["usage"].is_null());
    assert_eq!(codex(&expired)["state"], "connected");
    assert_eq!(codex(&expired)["account"], codex(&now)["account"]);
    fs::remove_file(lab.controls.join("quota-expired")).unwrap();
    for flag in ["quota-other", "signed-out"] {
        lab.mark(flag);
        let failed = refresh(&now, flag);
        let error = host.reject(failed.clone());
        let count = lab.events().len();
        assert_eq!(host.reject(failed), error);
        assert_eq!(lab.events().len(), count);
        let snapshot = host.read("snapshot");
        assert!(codex(&snapshot)["login_url"].is_null());
        assert!(codex(&snapshot)["usage"].is_null());
        assert_eq!(main_target(&snapshot), main_target(&now));
        assert_eq!(codex(&snapshot)["state"], "verification_required");
        assert_eq!(codex(&snapshot)["account"], codex(&now)["account"]);
        fs::remove_file(lab.controls.join(flag)).unwrap();
        host.main(
            json!({"op":"verify_account","provider":"codex","account":codex(&now)["account"]}),
        );
        let restored = host.read("snapshot");
        assert_eq!(codex(&restored)["state"], "connected");
        assert_eq!(codex(&restored)["account"], codex(&now)["account"]);
    }
    assert_read_only(&lab.events());
    host.quit();
    lab.no_children();
}

fn enterprise(lab: &Lab) -> Host {
    lab.mark("enterprise");
    let mut host = lab.adopt();
    host.main(json!({"op":"connect","provider":"codex","auth_source":"cli",
        "approve_codex_workspace":true, "approve_codex_hooks":true, "inherit_personal_instructions":true}));
    host.select_model();
    host
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn organization_credit_without_windows_allows_a_reply_but_not_an_account_switch() {
    let lab = Lab::new();
    let mut host = enterprise(&lab);
    let first = host.read("snapshot");
    let account = &codex(&first)["account"];
    host.accept(refresh(&first, "org-budget"));
    let ready = host.read("snapshot");
    let sample = &codex(&ready)["usage"];
    assert!(sample["allowed"].is_null());
    assert!(sample["primary"].is_null());
    assert!(sample["secondary"].is_null());
    let details = &sample["details"];
    assert_eq!(details["subscription"], "ent26");
    assert_eq!(details["scope"], "individual");
    assert_eq!(details["currency"], "USD");
    assert_eq!(details["remaining_percent"], 68);
    assert_eq!(details["has_credits"], true);
    assert_eq!(details["unlimited"], false);
    assert_eq!(details["spend_limit_reached"], false);
    assert_read_only(&lab.events());
    host.queue("enterprise");
    let before = host.idle();
    assert!(
        agent(&before, "main")["messages"]
            .as_array()
            .unwrap()
            .iter()
            .any(|m| m["text"] == "Received: enterprise")
    );
    let session = &main_target(&before)["session_id"];
    assert!(session.is_string());

    // Keep the same user, plan and display label. Only the organization changes.
    lab.mark("switch-org");
    host.queue("held for original org");
    let blocked = host.until(|s| {
        agent(s, "main")["paused"] == true && codex(s)["state"] == "verification_required"
    });
    assert_eq!(codex(&blocked)["account"], *account);
    assert!(codex(&blocked)["usage"].is_null());
    assert_eq!(main_target(&blocked)["session_id"], *session);
    assert_eq!(
        agent(&blocked, "main")["queue"][0]["text"],
        "held for original org"
    );
    let verify = json!({"op":"verify_account","provider":"codex","target":main_target(&blocked),"account":account});
    host.reject(verify.clone());
    assert!(!lab.events().iter().any(|e| e["event"] == "thread/resume"));
    fs::remove_file(lab.controls.join("switch-org")).unwrap();
    host.accept(verify);
    let restored = host.read("snapshot");
    assert_eq!(codex(&restored)["account"], *account);
    assert_eq!(
        agent(&restored, "main")["queue"],
        agent(&blocked, "main")["queue"]
    );
    assert_eq!(lab.inputs(), ["enterprise"]);
    host.main(json!({"op":"resume","account":account}));
    let after = host.idle();
    assert_eq!(main_target(&after)["session_id"], *session);
    assert_eq!(lab.inputs(), ["enterprise", "held for original org"]);
    host.quit();
    cli::no_auth_changes(&lab);
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn explicit_limits_override_an_available_enterprise_budget_without_signing_out() {
    for (flag, field, reason) in [
        ("spend-denied", "spend_limit_reached", "spending limit"),
        ("rate-denied", "rate_limit_reached", "rate limit"),
    ] {
        let lab = Lab::new();
        let mut host = enterprise(&lab);
        let before = host.read("snapshot");
        lab.mark(flag);
        host.accept(refresh(&before, flag));
        let denied = host.read("snapshot");
        let provider = codex(&denied);
        assert_eq!(provider["state"], "connected");
        assert_eq!(provider["account"], codex(&before)["account"]);
        assert_eq!(provider["usage"]["details"][field], true);
        assert_eq!(provider["usage"]["details"]["remaining_percent"], 68);
        assert!(
            provider["reason"].as_str().unwrap().contains(reason),
            "{provider}"
        );
        let error = host.reject(
            json!({"op":"send","mode":"queue","target":main_target(&denied),"text":"blocked"}),
        );
        assert_eq!(error["code"], "blocked");
        assert!(
            error["message"].as_str().unwrap().contains(reason),
            "{error}"
        );
        assert_read_only(&lab.events());
        if flag == "spend-denied" {
            // The provider explicitly clears the condition. The ordinary
            // allowance and both rolling windows still have no value.
            fs::remove_file(lab.controls.join(flag)).unwrap();
            host.accept(refresh(&denied, "spending-restored"));
            let restored = host.read("snapshot");
            let usage = &codex(&restored)["usage"];
            assert_eq!(usage["details"]["spend_limit_reached"], false);
            assert!(usage["allowed"].is_null());
            host.queue("after restoration");
            host.idle();
            assert_eq!(lab.inputs(), ["after restoration"]);
        }
        host.quit();
        cli::no_auth_changes(&lab);
        lab.no_children();
    }
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn enterprise_activity_survives_missing_quota_and_restart_without_reading_cli_logs() {
    let lab = Lab::new();
    let mut host = enterprise(&lab);
    let read = |host: &mut Host| {
        let report = extensions::read(host, json!({"kind":"usage","days":14}));
        let provider = &report["providers"][0];
        assert_eq!(provider["id"], "codex");
        assert!(provider["limits"].as_array().unwrap().is_empty());
        provider["daily"].clone()
    };
    assert_eq!(read(&mut host), json!([]));
    host.queue("private turn");
    let snapshot = host.idle();
    lab.mark("quota-other");
    host.reject(refresh(&snapshot, "mismatched-reading"));
    assert!(codex(&host.read("snapshot"))["usage"].is_null());
    let before = lab.events().len();
    let daily = read(&mut host);
    assert_eq!(daily.as_array().unwrap().len(), 1);
    assert_eq!(daily[0]["total_tokens"], 15);
    assert!(daily[0]["reported_usd"].is_null());
    assert!(!daily.to_string().contains("private turn"));
    assert_eq!(lab.events().len(), before);
    host.quit();
    let mut restarted = lab.launch();
    restarted.read("hello");
    assert_eq!(read(&mut restarted), daily);
    restarted.quit();
    lab.no_children();
}
