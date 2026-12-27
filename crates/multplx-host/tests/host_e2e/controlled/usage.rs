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

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn account_usage_buckets_available_without_a_thread_and_never_replayed() {
    let lab = Lab::new();
    let mut host = enterprise(&lab);
    lab.mark("daily-usage");
    let before = host.read("snapshot");
    let req = refresh(&before, "daily-totals");
    let receipt = host.accept(req.clone());
    let after = host.read("snapshot");
    let details = &codex(&after)["usage"]["details"];
    assert_eq!(details["remaining_percent"], 68);
    let rows = details["daily_tokens"].as_array().unwrap();
    assert_eq!(rows.len(), 3);
    let today = rows[2][0].as_i64().unwrap();
    assert_eq!(
        details["daily_tokens"],
        json!([[today - 17, 5000], [today - 4, 10000], [today, 12400]])
    );
    assert!(details["daily_tokens_observed_at_ms"].is_u64());
    assert_eq!(codex(&after)["account"], codex(&before)["account"]);
    assert_eq!(main_target(&after), main_target(&before));
    assert!(main_target(&after)["session_id"].is_null());
    assert_eq!(host.accept(req), receipt);
    host.quit();
    lab.no_children();
    assert_read_only(&lab.events());
    assert_eq!(
        lab.events()
            .iter()
            .filter(|e| e["event"] == "account/usage/read")
            .count(),
        1
    );
    assert!(lab.inputs().is_empty());
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn global_usage_survives_session_switch_replay_and_restart() {
    let lab = Lab::new();
    let mut host = lab.connected();
    let total = |h: &mut Host, kind: &str| {
        let report = extensions::read(h, json!({"kind":kind,"days":30}));
        let p = &report["providers"][0];
        assert_eq!(p["id"], "codex");
        assert_eq!(p["limits"], json!([]));
        assert!(!report.to_string().contains("private task"));
        p["daily"]
            .as_array()
            .unwrap()
            .iter()
            .map(|d| d["total_tokens"].as_u64().unwrap())
            .sum::<u64>()
    };
    assert_eq!(total(&mut host, "usage_summary"), 0);
    host.queue("private task");
    let first = host.idle();
    assert_eq!(total(&mut host, "usage_summary"), 15);
    // The controlled peer repeats the same cumulative counter on resume.
    host.queue("second");
    let replay = host.idle();
    assert_eq!(replay["usage_revision"], first["usage_revision"]);
    host.main(
        json!({"op":"batch","items":[{"id":"metered","name":"Check","text":"inspect",
        "role":"researcher","provider":"codex","model":"fixture"}]}),
    );
    let before = host.until(|s| {
        agent(s, "metered")["state"] == "idle" && agent(s, "metered")["usage"]["input_tokens"] == 12
    });
    assert_ne!(before["usage_revision"], first["usage_revision"]);
    let fresh = super::sessions::create(&mut host, &before);
    assert!(agent(&fresh, "main")["usage"].is_null());
    assert_eq!(fresh["usage_revision"], before["usage_revision"]);
    let inputs = lab.inputs();
    assert_eq!(total(&mut host, "usage_summary"), 30);
    assert_eq!(total(&mut host, "device_usage"), 30);
    assert_eq!(inputs, lab.inputs());
    host.quit();
    let mut restarted = lab.launch();
    restarted.read("hello");
    assert_eq!(total(&mut restarted, "usage_summary"), 30);
    restarted.quit();
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn device_history_uses_only_the_connected_profile_and_never_duplicates_a_workspace_thread() {
    use time::{OffsetDateTime, format_description::well_known::Rfc3339};
    let lab = Lab::new();
    let mut host = lab.adopt();
    let path = lab
        .path
        .join("Workspace/artifacts/providers/codex/cli-profile");
    let logs = path.join("sessions");
    fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(&logs)
        .unwrap();
    let sample = |id: &str, input: u64, at: &str| {
        let session = json!({"type":"session_meta","payload":{"id":id, "instructions":"private instructions"}});
        let record = json!({"type":"token_usage_record","timestamp":at,"payload":{
            "response_id":"synthetic-response","model":"gpt-6.3-astra","usage":{
                "input_tokens":input,"output_tokens":3,"cached_input_tokens":2
            }
        }});
        format!("{session}\n{record}\n")
    };
    let at = OffsetDateTime::now_utc().format(&Rfc3339).unwrap();
    let external = sample("external-session", 120, &at);
    fs::write(logs.join("synthetic-log.jsonl"), &external).unwrap();
    let read = |host: &mut Host| {
        let report = extensions::read(host, json!({"kind":"device_usage","days":30}));
        let wire = report.to_string();
        for hidden in [
            "synthetic-",
            "external-session",
            "private instructions",
            "private prompt",
            path.to_str().unwrap(),
            "device_usage_stamp",
        ] {
            assert!(!wire.contains(hidden));
        }
        let provider = &report["providers"][0];
        assert_eq!(provider["id"], "codex");
        assert_eq!(provider["limits"], json!([]));
        provider.clone()
    };
    assert_eq!(read(&mut host)["daily"], json!([]));
    host.main(json!({"op":"connect","provider":"codex","auth_source":"cli"}));
    host.select_model();
    let before = lab.events().len();
    let first = read(&mut host);
    assert_eq!(first["scope"], "device");
    assert_eq!(first["daily"][0]["total_tokens"], 123);
    assert_eq!(first["daily"][0]["cache_read_tokens"], 2);
    assert_eq!(lab.events().len(), before);

    host.queue("private prompt");
    let snapshot = host.idle();
    let thread = main_target(&snapshot)["session_id"].as_str().unwrap();
    let summary = extensions::read(&mut host, json!({"kind":"usage_summary","days":30}));
    let day = &summary["providers"][0]["daily"][0];
    assert_eq!(day["total_tokens"], 15);
    let stamp = format!("{}T00:00:00Z", day["date"].as_str().unwrap());
    fs::write(logs.join("workspace.jsonl"), sample(thread, 12, &stamp)).unwrap();
    let archive = path.join("archived_sessions");
    fs::create_dir(&archive).unwrap();
    fs::write(archive.join("copy.jsonl"), &external).unwrap();
    let total = |p: &Value| {
        p["daily"]
            .as_array()
            .unwrap()
            .iter()
            .map(|row| row["total_tokens"].as_u64().unwrap())
            .sum::<u64>()
    };
    let before = lab.events().len();
    assert_eq!(total(&read(&mut host)), 138);
    fs::rename(&path, path.with_extension("prior")).unwrap();
    fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(&logs)
        .unwrap();
    fs::write(logs.join("replacement.jsonl"), external).unwrap();
    let replaced = read(&mut host);
    assert_eq!(replaced["read_incomplete"], true);
    assert_eq!(total(&replaced), 15);
    assert_eq!(lab.events().len(), before);
    host.quit();
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn device_history_claude_cache_activity_is_only_visible_while_connected() {
    use time::{OffsetDateTime, format_description::well_known::Rfc3339};
    let lab = Lab::new();
    let mut host = accounts::adopt(&lab, "claude");
    let snapshot = accounts::connect(&mut host, &lab, "claude", "cli");
    let account = snapshot["providers"]
        .as_array()
        .unwrap()
        .iter()
        .find(|p| p["id"] == "claude")
        .unwrap()["account"]
        .clone();
    let logs = lab.path.join(
        "Workspace/artifacts/providers/claude/cli-profile/.claude/projects/synthetic-project",
    );
    fs::create_dir_all(&logs).unwrap();
    let at = OffsetDateTime::now_utc().format(&Rfc3339).unwrap();
    let row = json!({"type":"assistant","timestamp":at,"sessionId":"synthetic-session",
        "requestId":"synthetic-request","message":{"id":"synthetic-message","model":"claude-sonnet-4-5-20250929",
            "usage":{"input_tokens":100,"output_tokens":10,"cache_read_input_tokens":70,"cache_creation_input_tokens":20}}
    });
    fs::write(logs.join("session.jsonl"), format!("{row}\n{row}\n")).unwrap();
    let read = |host: &mut Host| {
        let report = extensions::read(host, json!({"kind":"device_usage","days":30}));
        assert!(!report.to_string().contains("synthetic-"));
        let claude = &report["providers"][1];
        assert_eq!(claude["id"], "claude");
        claude["daily"].clone()
    };
    let before = lab.events().len();
    let rows = read(&mut host);
    assert_eq!(rows[0]["total_tokens"], 200);
    assert_eq!(rows[0]["cache_read_tokens"], 70);
    assert_eq!(rows[0]["cache_write_tokens"], 20);
    assert!(rows[0]["estimated_usd"].as_f64().unwrap() > 0.);
    assert_eq!(lab.events().len(), before);
    host.main(json!({"op":"disconnect","provider":"claude","account":account}));
    assert_eq!(read(&mut host), json!([]));
    assert!(logs.join("session.jsonl").is_file());
    host.quit();
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic Claude peer"]
fn device_history_claude_complete_turn_prices_uncached_and_cached_usage() {
    let lab = Lab::new();
    let mut host = accounts::adopt(&lab, "claude");
    let ready = accounts::verified(&mut host, &lab, "claude");
    host.accept(accounts::select(&ready, "claude"));
    host.queue("Measure Claude usage.");
    let settled = host.idle();
    assert_eq!(agent(&settled, "main")["actual_model"], "claude-sonnet-4-6");
    for kind in ["usage_summary", "device_usage"] {
        let report = extensions::read(&mut host, json!({"kind":kind,"days":30}));
        let provider = report["providers"]
            .as_array()
            .unwrap()
            .iter()
            .find(|p| p["id"] == "claude")
            .unwrap();
        let row = &provider["daily"][0];
        assert_eq!(row["input_tokens"], 1000);
        assert_eq!(row["cache_read_tokens"], 6000);
        assert_eq!(row["cache_write_tokens"], 3000);
        assert_eq!(row["output_tokens"], 500);
        assert_eq!(row["total_tokens"], 10500);
        assert_eq!(row["unpriced_tokens"], 0);
        assert!(row["reported_usd"].is_null());
        // Includes 2,000 five-minute and 1,000 one-hour cache writes.
        assert!((row["estimated_usd"].as_f64().unwrap() - 0.0258).abs() < 1e-9);
    }
    host.quit();
    lab.no_children();
}
