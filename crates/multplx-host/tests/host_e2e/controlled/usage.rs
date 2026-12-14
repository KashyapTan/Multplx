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
fn unknown_is_not_permission_and_failed_probes_never_attempt_login() {
    let lab = Lab::new();
    let mut host = lab.connected();
    lab.mark("quota-unknown");
    let snapshot = host.read("snapshot");
    host.accept(refresh(&snapshot, "unknown"));
    let now = host.read("snapshot");
    assert_eq!(codex(&now)["usage"]["primary"], 0);
    assert!(codex(&now)["usage"]["allowed"].is_null());
    for flag in ["quota-expired", "quota-other", "signed-out"] {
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
        fs::remove_file(lab.controls.join(flag)).unwrap();
    }
    assert_read_only(&lab.events());
    host.quit();
    lab.no_children();
}
