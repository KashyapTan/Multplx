//! Real host and scoped provider processes, with only synthetic provider I/O.
use super::*;

#[path = "accounts/recovery.rs"]
mod recovery;

fn provider<'a>(snapshot: &'a Value, name: &str) -> &'a Value {
    snapshot["providers"]
        .as_array()
        .unwrap()
        .iter()
        .find(|p| p["id"] == name)
        .unwrap()
}

pub(super) fn adopt(lab: &Lab, name: &str) -> Host {
    let var = match name {
        "claude" => "MULTPLX_TEST_CLAUDE_PEER",
        "cursor" => "MULTPLX_TEST_CURSOR_PEER",
        _ => unreachable!(),
    };
    let path = std::env::var(var).expect("run host_e2e.sh");
    let mut h = lab.launch();
    h.read("hello");
    h.main(json!({"op":"adopt_provider","provider":name,"path":path}));
    let s = h.read("snapshot");
    let installed = provider(&s, name);
    assert_eq!(installed["state"], "installed", "{installed}");
    assert_ne!(installed["supports_private_login"], true);
    assert_eq!(installed["supports_cli_login"], true);
    assert!(installed["account"].is_null());
    assert!(lab.events().is_empty());
    h
}

pub(super) fn connect(h: &mut Host, lab: &Lab, name: &str, source: &str) -> Value {
    h.main(json!({"op":"connect","provider":name,"auth_source":source}));
    let s = h.until(|s| {
        let info = provider(s, name);
        assert_ne!(info["state"], "failed", "{info} {:?}", lab.events());
        info["state"] == "connected"
    });
    let info = provider(&s, name);
    assert_eq!(info["auth_source"], source);
    assert!(info["account"].is_string());
    assert_eq!(info["models"].as_array().unwrap().len(), 1);
    s
}

fn login(name: &str) {
    let lab = Lab::new();
    lab.mark("signed-out");
    let mut host = adopt(&lab, name);
    let s = connect(&mut host, &lab, name, "cli");
    let trace = lab.events();
    let statuses: Vec<_> = trace
        .iter()
        .filter_map(|e| e["event"].as_str())
        .filter(|event| matches!(*event, "status" | "login"))
        .collect();
    assert_eq!(statuses, ["status", "login", "status"]);
    assert!(lab.inputs().is_empty());
    host.quit();
    lab.no_children();
    let mut host = lab.launch();
    let latest = host.read("hello");
    assert_eq!(
        provider(&latest, name)["account"],
        provider(&s, name)["account"]
    );
    assert!(lab.inputs().is_empty());
    host.quit();
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn claude_cli_login() {
    login("claude");
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn cursor_cli_login() {
    login("cursor");
}

// Only explicit Connect may start a login. If authentication lapses
// again before dispatch, keep the input and require a human decision.
fn expired_cli(name: &str) {
    let lab = Lab::new();
    lab.mark("expired");
    let mut host = adopt(&lab, name);
    let ready = verified(&mut host, &lab, name);
    let account = &provider(&ready, name)["account"];
    host.accept(select(&ready, name));
    assert!(lab.inputs().is_empty());
    lab.mark("expired");
    host.queue("hold until verified");
    let held = host.until(|s| agent(s, "main")["paused"] == true);
    assert_eq!(
        agent(&held, "main")["queue"][0]["text"],
        "hold until verified"
    );
    let info = provider(&held, name);
    assert_eq!(info["account"], *account);
    assert_eq!(info["state"], "verification_required");
    if name == "cursor" {
        assert_ne!(info["plan_approved"], true);
    }
    let verify = json!({"op":"verify_account","provider":name,"account":account,"target":main_target(&held)});
    host.reject(verify.clone());
    fs::remove_file(lab.controls.join("expired")).unwrap();
    host.accept(verify);
    let restored = host.read("snapshot");
    let current = provider(&restored, name);
    assert_eq!(current["state"], "connected");
    assert_eq!(current["account"], *account);
    assert_eq!(agent(&restored, "main")["paused"], true);
    assert_eq!(
        agent(&restored, "main")["queue"],
        agent(&held, "main")["queue"]
    );
    if name == "cursor" {
        assert_ne!(current["plan_approved"], true);
        host.reject(batch_for(&restored, name, "unapproved"));
        host.accept(consent(&restored, true));
    }
    host.quit();
    lab.no_children();
    let events = lab.events();
    let sequence = events
        .iter()
        .filter_map(|e| e["event"].as_str())
        .filter(|event| matches!(*event, "status" | "login"))
        .collect::<Vec<_>>();
    assert!(
        sequence.starts_with(&["status", "login", "status", "status"]),
        "{sequence:?}"
    );
    assert_eq!(
        sequence.iter().filter(|&&event| event == "login").count(),
        1
    );
    assert!(lab.inputs().is_empty());
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn expired_cli_claude() {
    expired_cli("claude");
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn expired_cli_cursor() {
    expired_cli("cursor");
}

fn batch_for(s: &Value, name: &str, text: &str) -> Value {
    json!({"op":"batch","target":main_target(s),"items":[{
        "id":"child","name":"Child","role":"researcher","provider":name,
        "model":provider(s,name)["models"][0],"text":text}]})
}

pub(super) fn decide(h: &mut Host, task: &str, expected: &str, allow: bool) {
    let pending = h.until(|s| {
        if let Some(a) = find(s, task) {
            assert!(a["paused"] != true, "{a}");
        }
        s["questions"].as_array().unwrap().iter().any(|q| {
            q["kind"] == "permission" && q["target"]["task_id"] == task && q["status"] == "pending"
        })
    });
    let question = pending["questions"]
        .as_array()
        .unwrap()
        .iter()
        .find(|q| {
            q["kind"] == "permission" && q["target"]["task_id"] == task && q["status"] == "pending"
        })
        .unwrap();
    assert!(
        question["text"].as_str().unwrap().contains(expected),
        "{question}"
    );
    let t = &question["target"];
    assert_eq!(t, &agent(&pending, task)["target"]);
    let mut wrong = t.clone();
    wrong["turn_id"] = json!("wrong");
    let decide = |target: &Value, allow: bool| json!({"op":"decide","target":target,"question_id":question["id"],"allow":allow});
    h.reject(decide(&wrong, !allow));
    if task != "main" {
        h.reject(decide(main_target(&pending), !allow));
    }
    h.accept(decide(t, allow));
    h.reject(decide(t, !allow));
}

fn scoped_permission(name: &str) {
    let lab = Lab::new();
    let mut h = adopt(&lab, name);
    let s = verified(&mut h, &lab, name);
    h.accept(batch_for(&s, name, "permission"));
    decide(&mut h, "child", "Read", false);
    let done = h.until(|s| agent(s, "child")["state"] == "idle");
    let row = agent(&done, "child");
    assert_eq!(row["actual_model"], provider(&s, name)["models"][0]);
    assert_eq!(row["parent_id"], main_target(&s)["conversation_id"]);
    h.accept(json!({"op":"send","mode":"queue","target":row["target"],"text":"permission"}));
    decide(&mut h, "child", "Read", true);
    h.until(|s| agent(s, "child")["state"] == "idle");
    let records: Vec<_> = lab
        .events()
        .into_iter()
        .filter(|e| e["event"] == "permission")
        .collect();
    assert_eq!(records.len(), 2);
    assert_eq!(records[0]["data"], "deny");
    assert_eq!(records[1]["data"], "allow");
    assert_ne!(records[0]["turn"], records[1]["turn"]);
    assert_eq!(records[0]["session"], records[1]["session"]);
    assert_eq!(lab.inputs(), ["permission", "permission"]);
    // New workers request the configured default on both fresh and resumed
    // turns. Real permission prompts from either provider still need a user.
    let requests: Vec<_> = lab
        .events()
        .into_iter()
        .filter(|e| e["event"] == "full_access")
        .map(|e| e["data"].clone())
        .collect();
    assert_eq!(requests, [true, true]);
    if name == "cursor" {
        let grants: Vec<_> = lab
            .events()
            .into_iter()
            .filter(|event| event["event"] == "trusted")
            .collect();
        assert_eq!(
            grants.len(),
            1,
            "resuming must reuse the initial folder grant"
        );
        let path = std::path::Path::new(grants[0]["data"].as_str().unwrap());
        assert_eq!(
            path.parent().unwrap(),
            lab.path.join("Workspace/artifacts/scratch")
        );
    }
    h.quit();
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn claude_scoped_decision() {
    scoped_permission("claude");
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn cursor_scoped_decision() {
    scoped_permission("cursor");
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn borrowed_profiles_never_fall_back_to_private_login() {
    for name in ["cursor", "claude"] {
        let lab = Lab::new();
        let mut h = adopt(&lab, name);
        let initial = h.read("snapshot");
        let private = json!({"op":"connect","target":main_target(&initial),"provider":name,"auth_source":"private"});
        assert_eq!(h.reject(private)["code"], "unsupported");
        assert!(lab.events().is_empty());
        let dir = lab.path.join(format!(
            "Workspace/artifacts/providers/{name}/cli-profile/.{name}"
        ));
        fs::DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(&dir)
            .unwrap();
        let policy = dir.join("remote-settings.json");
        let settings =
            r#"{"disableAllHooks":true,"spinnerTipsEnabled":true,"showTurnDuration":true}"#;
        fs::write(&policy, settings).unwrap();
        for flag in ["signed-out", "expired"] {
            lab.mark(flag);
            h.main(json!({"op":"connect","provider":name,"auth_source":"cli","preview":true}));
            let failed = h.until(|s| provider(s, name)["state"] == "signed_out");
            let info = provider(&failed, name);
            assert!(info["account"].is_null() && info["preview"].is_null());
            assert!(info["login_url"].is_null());
            assert!(info["reason"].is_string());
            fs::remove_file(lab.controls.join(flag)).unwrap();
        }
        let s = connect(&mut h, &lab, name, "cli");
        let account = &provider(&s, name)["account"];
        assert!(account.as_str().unwrap().starts_with("cli:"));
        let before = lab.events();
        assert!(!before.iter().any(|e| e["event"] == "login"));
        assert_eq!(before.iter().filter(|e| e["event"] == "status").count(), 3);
        assert!(
            before
                .iter()
                .filter(|e| e["event"] == "status")
                .all(|e| e["data"]["borrowed"] == true)
        );
        h.reject(
            json!({"op":"sign_out","target":main_target(&s),"provider":name,"account":account}),
        );
        h.main(json!({"op":"disconnect","provider":name,"account":account}));
        assert_eq!(lab.events(), before);
        assert_eq!(fs::read_to_string(&policy).unwrap(), settings);
        let reopened = connect(&mut h, &lab, name, "cli");
        assert_eq!(&provider(&reopened, name)["account"], account);
        assert!(!lab.events().iter().any(|e| e["event"] == "login"));
        assert!(lab.inputs().is_empty());
        h.quit();
        lab.no_children();
    }
}

pub(super) fn consent(s: &Value, approved: bool) -> Value {
    let account = provider(s, "cursor");
    json!({"op":"approve_plan","target":main_target(s),"provider":"cursor","account":account["account"],
        "auth_source":"cli","approved":approved})
}

pub(super) fn select(s: &Value, name: &str) -> Value {
    let account = provider(s, name);
    json!({"op":"set_preferences","target":main_target(s),"provider":name,"account":account["account"],
        "revision":agent(s,"main")["preferences"]["revision"],"permission":"read_only","model":account["models"][0]})
}

pub(super) fn verified(h: &mut Host, lab: &Lab, name: &str) -> Value {
    let mut s = connect(h, lab, name, "cli");
    if name == "cursor" {
        assert_eq!(provider(&s, name)["requires_plan_consent"], true);
        assert_ne!(provider(&s, name)["plan_approved"], true);
        h.accept(consent(&s, true));
        s = h.read("snapshot");
        assert_eq!(provider(&s, name)["plan_approved"], true);
    }
    let roles = provider(&s, name)["roles"].as_array().unwrap();
    for role in [
        "orchestrator",
        "coordinator",
        "sub-orchestrator",
        "researcher",
        "reviewer",
        "implementer",
    ] {
        assert!(roles.iter().any(|r| r == role), "{name} lacks {role}");
    }
    s
}

fn conversation(lab: &Lab, name: &str) -> Host {
    let mut h = adopt(lab, name);
    let s = verified(&mut h, lab, name);
    let choice = select(&s, name);
    let mut wrong = choice.clone();
    wrong["account"] = json!("other");
    h.reject(wrong);
    h.accept(choice);
    assert_eq!(agent(&h.read("snapshot"), "main")["provider"], name);
    assert!(lab.inputs().is_empty());
    h
}

fn paused_with_queue(h: &mut Host) -> Value {
    h.main(json!({"op":"stop"}));
    h.until(|s| {
        let a = agent(s, "main");
        a["paused"] == true && a["state"] != "stopping" && main_target(s)["turn_id"].is_null()
    })
}

fn lifecycle(name: &str) {
    let lab = Lab::new();
    let mut h = conversation(&lab, name);
    h.queue("wait");
    let first = h.busy();
    let active = main_target(&first);
    h.queue("saved");
    let stopped = paused_with_queue(&mut h);
    let pending = &agent(&stopped, "main")["queue"][0];
    assert_eq!(pending["text"], "saved");
    assert_eq!(lab.inputs(), ["wait"]);
    h.quit();
    lab.no_children();
    let mut h = lab.launch();
    let hello = h.read("hello");
    assert_eq!(&agent(&hello, "main")["queue"][0], pending);
    assert_eq!(main_target(&hello)["session_id"], active["session_id"]);
    stale_actions(&mut h, active);
    h.main(json!({"op":"resume"}));
    let done = h.idle();
    assert!(
        agent(&done, "main")["messages"]
            .as_array()
            .unwrap()
            .iter()
            .any(|m| m["role"] == "assistant" && m["text"] == "Received: saved")
    );
    if name == "cursor" {
        // Bypass the picker with a current account, target and revision.
        // A saved restricted session still cannot switch to Full access.
        let prefs = &agent(&done, "main")["preferences"];
        assert_eq!(prefs["editable"], true);
        assert_eq!(prefs["permission"], "read_only");
        let mut request = select(&done, name);
        request["permission"] = json!("full_access");
        assert_eq!(h.reject(request)["code"], "blocked");
        let after = h.read("snapshot");
        assert_eq!(&agent(&after, "main")["preferences"], prefs);
        assert_eq!(main_target(&after), main_target(&done));
    }
    h.queue("wait");
    let again = h.busy();
    let request = json!({"op":"send","mode":"steer","target":main_target(&again),"text":"new request","id":"once"});
    if name == "claude" {
        assert_eq!(agent(&again, "main")["can_steer"], true);
        assert_ne!(agent(&again, "main")["can_interrupt_and_follow_up"], true);
        h.reject(json!({"op":"send","mode":"interrupt_and_follow_up","target":main_target(&again),"text":"invalid fallback"}));
        let receipt = h.accept(request.clone());
        assert_eq!(h.accept(request), receipt);
        let confirmed = h.until(|s| steer_status(s, &receipt, "steer_accepted"));
        assert_eq!(main_target(&confirmed)["session_id"], active["session_id"]);
    } else {
        assert_ne!(agent(&again, "main")["can_steer"], true);
        assert_eq!(h.reject(request)["code"], "blocked");
        let unchanged = h.read("snapshot");
        assert_eq!(main_target(&unchanged), main_target(&again));
        assert_eq!(agent(&unchanged, "main")["queue"], json!([]));
        assert_eq!(agent(&again, "main")["can_interrupt_and_follow_up"], true);
        let fallback = json!({"op":"send","id":"fallback-once","mode":"interrupt_and_follow_up",
            "target":main_target(&again),"text":"new request"});
        let receipt = h.accept(fallback.clone());
        assert_eq!(h.accept(fallback), receipt);
    }
    let settled = h.idle();
    assert_eq!(main_target(&settled)["session_id"], active["session_id"]);
    if name == "claude" {
        assert_eq!(lab.inputs(), ["wait", "saved", "wait"]);
    } else {
        assert_eq!(lab.inputs(), ["wait", "saved", "wait", "new request"]);
    }
    let events = lab.events();
    let inputs: Vec<_> = events.iter().filter(|e| e["event"] == "input").collect();
    assert!(inputs.iter().all(|e| e["session"] == active["session_id"]));
    assert_eq!(inputs[2]["turn"], main_target(&again)["turn_id"]);
    let turns: std::collections::BTreeSet<_> =
        inputs.iter().map(|e| e["turn"].as_str().unwrap()).collect();
    assert_eq!(turns.len(), if name == "claude" { 3 } else { 4 });
    let interrupted: Vec<_> = events
        .iter()
        .filter(|e| e["event"] == "interrupt")
        .map(|e| &e["turn"])
        .collect();
    let steered: Vec<_> = events
        .iter()
        .filter(|e| e["event"] == "turn/steer")
        .collect();
    if name == "claude" {
        assert_eq!(interrupted, [&inputs[0]["turn"]]);
        assert_eq!(steered.len(), 1);
        assert_eq!(steered[0]["data"], "new request");
        assert_eq!(steered[0]["turn"], inputs[2]["turn"]);
        assert_eq!(steered[0]["session"], active["session_id"]);
    } else {
        assert!(steered.is_empty());
        assert_eq!(interrupted, [&inputs[0]["turn"], &inputs[2]["turn"]]);
    }
    h.quit();
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn claude_stop_resume_and_steer() {
    lifecycle("claude");
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn cursor_stop_resume_and_steer() {
    lifecycle("cursor");
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn cursor_compact_is_blocked_without_launching_a_peer_or_resetting_the_session() {
    let lab = Lab::new();
    let mut h = conversation(&lab, "cursor");
    h.queue("original");
    let before = h.idle();
    let target = main_target(&before);
    assert!(target["session_id"].is_string());
    assert_ne!(agent(&before, "main")["can_compact"], true);
    let events = lab.events();
    let error = h.reject(json!({"op":"compact","target":target}));
    assert_eq!(error["code"], "blocked");
    let after = h.read("snapshot");
    assert_eq!(main_target(&after), target);
    for field in ["messages", "queue", "context_window"] {
        assert_eq!(agent(&after, "main")[field], agent(&before, "main")[field]);
    }
    assert_eq!(lab.events(), events);
    h.queue("continue");
    assert_eq!(main_target(&h.idle())["session_id"], target["session_id"]);
    assert_eq!(lab.inputs(), ["original", "continue"]);
    h.quit();
    lab.no_children();
}

fn nested(name: &str) {
    let lab = Lab::new();
    let mut h = conversation(&lab, name);
    h.queue("delegate");
    if name == "claude" {
        decide(&mut h, "main", "mx_delegate", true);
        decide(&mut h, "scope", "mx_delegate", true);
        decide(&mut h, "leaf", "mx_ask", true);
    }
    let pending = h.until(|s| {
        for id in ["main", "scope", "leaf"] {
            if let Some(agent) = find(s, id) {
                assert_ne!(agent["paused"], true, "{agent}");
            }
        }
        s["questions"][0]["status"] == "pending"
            && s["questions"][0]["kind"] == "question"
            && ["main", "scope", "leaf"]
                .iter()
                .all(|id| find(s, id).is_some_and(|a| a["target"]["turn_id"].is_null()))
    });
    let q = &pending["questions"][0];
    assert_eq!(q["target"]["task_id"], "leaf");
    assert_eq!(
        agent(&pending, "scope")["parent_id"],
        main_target(&pending)["conversation_id"]
    );
    assert_eq!(
        agent(&pending, "leaf")["parent_id"],
        agent(&pending, "scope")["target"]["conversation_id"]
    );
    for (task, role) in [
        ("main", "orchestrator"),
        ("scope", "coordinator"),
        ("leaf", "researcher"),
    ] {
        assert_eq!(agent(&pending, task)["role"], role);
        assert_eq!(agent(&pending, task)["provider"], name);
        assert_eq!(
            agent(&pending, task)["actual_model"],
            provider(&pending, name)["models"][0]
        );
    }
    assert_eq!(lab.inputs(), ["delegate", "coordinate", "question"]);
    h.queue("parent check");
    let parent = h.idle();
    assert_eq!(parent["questions"][0]["id"], q["id"]);
    assert_eq!(lab.inputs().len(), 4);
    h.quit();
    lab.no_children();
    let mut h = lab.launch();
    let hello = h.read("hello");
    let latest = &hello["questions"][0];
    assert_eq!(latest["id"], q["id"]);
    assert_eq!(latest["status"], "pending");
    for target in [
        &q["target"],
        main_target(&hello),
        &agent(&hello, "scope")["target"],
    ] {
        h.reject(json!({"op":"answer","target":target,"question_id":q["id"],"text":"Tuesday"}));
    }
    let answer = json!({"op":"answer","id":"once","target":latest["target"],"question_id":q["id"],"text":"Monday"});
    let accepted = h.accept(answer.clone());
    if name == "claude" {
        decide(&mut h, "leaf", "mx_reply", true);
    }
    let answered = h.until(|s| {
        s["questions"][0]["status"] == "answered" && agent(s, "leaf")["target"]["turn_id"].is_null()
    });
    assert_eq!(h.accept(answer), accepted);
    assert_eq!(
        agent(&answered, "leaf")["target"]["session_id"],
        agent(&pending, "leaf")["target"]["session_id"]
    );
    let events = lab.events();
    let calls: Vec<_> = events
        .iter()
        .filter(|e| e["event"] == "call")
        .map(|e| e["data"].as_str().unwrap())
        .collect();
    // The child can start before the parent logs the tool receipt.
    let mut calls = calls;
    calls.sort_unstable();
    assert_eq!(calls, ["mx_ask", "mx_delegate", "mx_delegate", "mx_reply"]);
    let input: Vec<_> = events.iter().filter(|e| e["event"] == "input").collect();
    assert_eq!(input.len(), 5);
    assert_eq!(input[2]["session"], input[4]["session"]);
    assert_ne!(input[2]["turn"], input[4]["turn"]);
    assert!(input[4]["data"].as_str().unwrap().ends_with("Monday"));
    h.quit();
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn claude_nested_question_and_answer() {
    nested("claude");
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn cursor_nested_question_and_answer() {
    nested("cursor");
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn native_reimport_leaves_the_connected_session_and_consent_unchanged() {
    for (name, variable) in [
        ("claude", "MULTPLX_TEST_CLAUDE_PEER"),
        ("cursor", "MULTPLX_TEST_CURSOR_PEER"),
    ] {
        let lab = Lab::new();
        let mut host = conversation(&lab, name);
        host.queue("wait");
        host.busy();
        host.queue("saved");
        let before = paused_with_queue(&mut host);
        let path = std::env::var(variable).unwrap();
        host.main(json!({"op":"adopt_provider","provider":name,"path":path}));
        let after = host.read("snapshot");
        let connected = provider(&after, name);
        assert_eq!(connected["state"], "connected");
        for field in ["account", "plan_approved", "models"] {
            assert_eq!(connected[field], provider(&before, name)[field]);
        }
        assert_eq!(main_target(&after), main_target(&before));
        for field in ["preferences", "messages", "queue", "paused"] {
            assert_eq!(agent(&after, "main")[field], agent(&before, "main")[field]);
        }
        assert_eq!(lab.inputs(), ["wait"]);
        host.main(json!({"op":"resume"}));
        assert_eq!(
            main_target(&host.idle())["session_id"],
            main_target(&before)["session_id"]
        );
        assert_eq!(lab.inputs(), ["wait", "saved"]);
        host.quit();
        lab.no_children();
    }
}

fn private_retry(s: &Value) -> Value {
    json!({"op":"connect","target":main_target(s),"provider":"claude","auth_source":"private","retry_private_login":true})
}

fn login_count(lab: &Lab) -> usize {
    lab.events()
        .iter()
        .filter(|e| e["event"] == "login")
        .count()
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn claude_team_and_enterprise_logins_cannot_be_replaced_by_a_private_retry() {
    for plan in ["team", "enterprise"] {
        let lab = Lab::new();
        lab.mark(plan);
        let mut h = adopt(&lab, "claude");
        let initial = h.read("snapshot");
        assert_eq!(h.reject(private_retry(&initial))["code"], "unsupported");
        let connected = connect(&mut h, &lab, "claude", "cli");
        let info = provider(&connected, "claude");
        assert_ne!(info["can_retry_private_login"], true);
        assert!(
            info["account_display"]
                .as_str()
                .unwrap()
                .to_ascii_lowercase()
                .contains(plan),
            "{info}"
        );
        let account = &info["account"];
        h.reject(private_retry(&connected));
        h.accept(batch_for(&connected, "claude", "fixture"));
        let done = h.until(|s| agent(s, "child")["state"] == "idle");
        let session = &agent(&done, "child")["target"]["session_id"];
        assert!(session.is_string());
        h.main(json!({"op":"disconnect","provider":"claude","account":account}));
        let retained = h.read("snapshot");
        h.reject(private_retry(&retained));
        let reconnected = connect(&mut h, &lab, "claude", "cli");
        assert_eq!(&provider(&reconnected, "claude")["account"], account);
        assert_eq!(
            &agent(&reconnected, "child")["target"]["session_id"],
            session
        );
        assert_eq!(lab.inputs(), ["fixture"]);
        assert_eq!(login_count(&lab), 0);
        h.quit();
        lab.no_children();
    }
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn claude_login_cancellation_requires_a_new_explicit_attempt() {
    let lab = Lab::new();
    let mut h = adopt(&lab, "claude");
    lab.mark("signed-out");
    lab.mark("pause-login");
    let login = json!({"op":"connect","provider":"claude","auth_source":"cli"});
    h.main(login.clone());
    let active =
        h.until(|s| provider(s, "claude")["connect_id"].is_string() && login_count(&lab) == 1);
    h.reject(private_retry(&active));
    h.reject(json!({"op":"connect","provider":"claude","auth_source":"cli","target":main_target(&active)}));
    // Stopping the local CLI cannot confirm a remote browser cancellation.
    let cancellation=h.reject(json!({"op":"cancel_login","target":main_target(&active),"provider":"claude","connect_id":provider(&active,"claude")["connect_id"]}));
    assert_eq!(cancellation["code"], "invalid_state");
    assert!(
        cancellation["message"]
            .as_str()
            .unwrap()
            .contains("cancellation could not be verified")
    );
    let cancelled = h.until(|s| provider(s, "claude")["connect_id"].is_null());
    assert!(provider(&cancelled, "claude")["account"].is_null());
    h.reject(private_retry(&cancelled));
    fs::remove_file(lab.controls.join("pause-login")).unwrap();
    assert_eq!(login_count(&lab), 1);
    lab.mark("keep-signed-out");
    h.main(login);
    let failed = h.until(|s| provider(s, "claude")["connect_id"].is_null());
    assert!(provider(&failed, "claude")["account"].is_null());
    assert_eq!(login_count(&lab), 2);
    fs::remove_file(lab.controls.join("keep-signed-out")).unwrap();
    connect(&mut h, &lab, "claude", "cli");
    assert_eq!(login_count(&lab), 3);
    assert!(lab.inputs().is_empty());
    h.quit();
    lab.no_children();
}
