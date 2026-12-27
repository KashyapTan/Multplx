//! Exercise native maintenance without any startup input or user prompt.
use super::*;

fn requests(lab: &Lab) -> Vec<Value> {
    lab.events()
        .into_iter()
        .filter(|e| e["event"] == "thread/compact/start")
        .collect()
}

fn action(target: &Value) -> Value {
    json!({"op":"compact","target":target})
}

fn settled(host: &mut Host, task: &str, id: &Value) -> Value {
    host.until(|s| {
        let a = agent(s, task);
        a["compaction"]["id"] == *id
            && a["compaction"]["status"] != "running"
            && a["can_compact"] == true
    })
}

#[test]
#[ignore = "run host_e2e.sh with the pinned Codex peer"]
fn compact_requires_exact_idle_thread_and_one_native_completion_without_chat_input() {
    let lab = Lab::new();
    let mut h = lab.connected();
    let empty = h.read("snapshot");
    assert_ne!(agent(&empty, "main")["can_compact"], true);
    h.reject(action(main_target(&empty)));
    h.queue("wait");
    let active = h.busy();
    h.reject(action(main_target(&active)));
    assert_eq!(main_target(&h.busy()), main_target(&active));
    lab.mark("finish-wait");
    let prior = h.idle();
    h.queue("Measure context.");
    let idle = h.idle();
    let main = agent(&idle, "main");
    assert_eq!(main["can_compact"], true, "{main}");
    assert_eq!(main["context_window"]["used_tokens"], 150000);
    assert_eq!(
        h.reject(action(main_target(&prior)))["code"],
        "stale_target"
    );
    assert!(requests(&lab).is_empty());
    lab.mark("hold-compact");
    let mut request = action(&main["target"]);
    request["id"] = json!("compact-once");
    let receipt = h.accept(request.clone());
    let held = h.until(|_| lab.events().iter().any(|e| e["event"] == "compact-started"));
    let running = agent(&held, "main");
    assert_eq!(running["target"], main["target"]);
    assert_eq!(running["compaction"]["status"], "running");
    assert_ne!(running["can_compact"], true);
    assert_eq!(h.accept(request.clone()), receipt);
    h.reject(action(main_target(&held)));
    assert_eq!(requests(&lab).len(), 1);
    fs::remove_file(lab.controls.join("hold-compact")).unwrap();
    let done = settled(&mut h, "main", &receipt["id"]);
    let after = agent(&done, "main");
    assert_eq!(after["compaction"]["status"], "completed", "{after}");
    assert_eq!(
        after["context_window"],
        json!({"used_tokens":6420,"capacity_tokens":258400})
    );
    for field in [
        "target",
        "messages",
        "queue",
        "preferences",
        "role",
        "permission",
        "actual_model",
    ] {
        assert_eq!(after[field], main[field], "{field}");
    }
    assert_eq!(h.accept(request.clone()), receipt);
    h.quit();
    lab.no_children();
    let mut reopened = lab.launch();
    let saved = reopened.read("hello");
    assert_eq!(agent(&saved, "main")["compaction"], after["compaction"]);
    assert_eq!(reopened.accept(request), receipt);
    reopened.queue("continue");
    assert_eq!(
        main_target(&reopened.idle())["session_id"],
        main["target"]["session_id"]
    );
    reopened.quit();
    lab.no_children();
    let requests = requests(&lab);
    assert_eq!(requests.len(), 1);
    assert_eq!(requests[0]["session"], main["target"]["session_id"]);
    assert_eq!(lab.inputs(), ["wait", "Measure context.", "continue"]);
    assert!(
        !lab.events()
            .iter()
            .any(|e| e["event"] == "turn/interrupt" || e["event"] == "turn/steer")
    );
}

#[test]
#[ignore = "run host_e2e.sh with the pinned Codex peer"]
fn compact_keeps_worker_reply_eligible_for_completion_while_its_parent_is_busy() {
    for flag in ["", "fail-compact", "lose-compact"] {
        let lab = Lab::new();
        let mut h = lab.connected();
        h.main(batch("worker result"));
        let idle = h.until(|s| find(s, "leaf").is_some_and(|a| a["can_compact"] == true));
        let worker = agent(&idle, "leaf");
        assert!(worker["completion_blocker"].is_null(), "{worker}");
        h.queue("wait");
        let parent = h.busy();
        if !flag.is_empty() {
            lab.mark(flag);
        }
        let receipt = h.accept(action(&worker["target"]));
        let done = settled(&mut h, "leaf", &receipt["id"]);
        let after = agent(&done, "leaf");
        let expected = match flag {
            "" => "completed",
            "fail-compact" => "failed",
            _ => "unconfirmed",
        };
        assert_eq!(after["compaction"]["status"], expected, "{after}");
        assert!(!after["compaction"].to_string().contains("private trace"));
        assert_eq!(after["messages"], worker["messages"]);
        assert_eq!(after["target"], worker["target"]);
        assert!(after["completion_blocker"].is_null(), "{after}");
        assert_eq!(main_target(&done), main_target(&parent));
        assert_eq!(agent(&done, "main")["state"], "busy");
        assert!(agent(&done, "main")["compaction"].is_null());
        let requests = requests(&lab);
        assert_eq!(requests.len(), 1);
        assert_eq!(requests[0]["session"], worker["target"]["session_id"]);
        lab.mark("finish-wait");
        h.idle();
        h.accept(json!({"op":"complete","target":worker["target"]}));
        assert_eq!(lab.inputs(), ["worker result", "wait"]);
        h.quit();
        lab.no_children();
    }
}

#[test]
#[ignore = "run host_e2e.sh with the pinned Codex peer"]
fn compact_orphan_is_never_replayed_after_restart() {
    let lab = Lab::new();
    let mut h = lab.connected();
    h.queue("original");
    let before = h.idle();
    lab.mark("hold-compact");
    let mut request = action(main_target(&before));
    request["id"] = json!("compact-crash");
    let receipt = h.accept(request.clone());
    h.until(|_| lab.events().iter().any(|e| e["event"] == "compact-started"));
    h.child.kill().unwrap();
    assert!(!h.exit().success());
    lab.no_children();
    let mut next = lab.launch();
    let snapshot = next.read("hello");
    assert_eq!(
        agent(&snapshot, "main")["compaction"]["status"],
        "unconfirmed"
    );
    assert_eq!(next.accept(request), receipt);
    let recovered = settled(&mut next, "main", &receipt["id"]);
    assert_eq!(
        main_target(&recovered)["session_id"],
        main_target(&before)["session_id"]
    );
    assert_eq!(
        agent(&recovered, "main")["messages"],
        agent(&before, "main")["messages"]
    );
    next.quit();
    lab.no_children();
    assert_eq!(requests(&lab).len(), 1);
    assert_eq!(lab.inputs(), ["original"]);
}

#[test]
#[ignore = "run host_e2e.sh with the pinned Codex peer"]
fn compact_idle_coordinator_preserves_both_active_parent_and_active_child() {
    let lab = Lab::new();
    let mut h = lab.connected();
    h.queue("delegate");
    let active = h.until(|s| {
        ["main", "scope", "leaf"]
            .iter()
            .all(|id| find(s, id).is_some_and(|a| a["state"] == "busy"))
    });
    h.reject(action(&agent(&active, "scope")["target"]));
    lab.mark("finish-scope");
    let ready = h.until(|s| agent(s, "scope")["can_compact"] == true);
    let scope = agent(&ready, "scope");
    let receipt = h.accept(action(&scope["target"]));
    let done = settled(&mut h, "scope", &receipt["id"]);
    let result = agent(&done, "scope");
    assert_eq!(result["compaction"]["status"], "completed");
    assert_eq!(result["messages"], scope["messages"]);
    assert_eq!(result["target"], scope["target"]);
    for id in ["main", "leaf"] {
        assert_eq!(agent(&done, id)["state"], "busy");
        assert_eq!(agent(&done, id)["target"], agent(&active, id)["target"]);
        assert!(agent(&done, id)["compaction"].is_null());
    }
    let compact = requests(&lab);
    assert_eq!(compact.len(), 1);
    assert_eq!(compact[0]["session"], scope["target"]["session_id"]);
    assert_eq!(lab.inputs(), ["delegate", "coordinate", "investigate"]);
    assert!(!lab.events().iter().any(|e| e["event"] == "turn/interrupt"));
    h.quit();
    lab.no_children();
}
