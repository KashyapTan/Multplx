//! Exercise app requests, process custody and routed input at the actual CLI
//! boundaries. The peers have synthetic accounts and no access to user data.
use super::*;
use std::path::Path;

const BRIEF: &str = "Check the amber migration";
const NOTE: &str = "Preserve the index and check nulls first.";
const HELD_SEND: &str = "Keep this saved message off both providers";

fn connected(lab: &Lab) -> Host {
    let models = json!([
        {"model":"fixture","isDefault":true,"defaultReasoningEffort":"medium",
         "supportedReasoningEfforts":[{"reasoningEffort":"medium"}]},
        {"model":"atlas","isDefault":false,"defaultReasoningEffort":"medium",
         "supportedReasoningEfforts":[{"reasoningEffort":"medium"},{"reasoningEffort":"high"}]}
    ]);
    fs::write(lab.controls.join("catalog"), models.to_string()).unwrap();
    connect_both(lab)
}

fn connect_both(lab: &Lab) -> Host {
    let mut host = lab.adopt();
    host.main(json!({"op":"connect","provider":"codex","auth_source":"cli"}));
    host.until(|s| codex(s)["state"] == "connected");
    let peer = std::env::var("MULTPLX_TEST_CLAUDE_PEER").unwrap();
    host.main(json!({"op":"adopt_provider","provider":"claude","path":peer}));
    accounts::connect(&mut host, lab, "claude", "cli");
    host
}

fn handoff(s: &Value, task: &str) -> Value {
    let a = agent(s, task);
    let destination = codex(s);
    assert_eq!(destination["efforts"]["atlas"], json!(["medium", "high"]));
    json!({"op":"handoff","target":a["target"],"revision":a["preferences"]["revision"],
        "provider":"codex","account":destination["account"],"model":"atlas","effort":"high"})
}

fn input_for<'a>(events: &'a [Value], agent: &Value) -> Vec<&'a str> {
    let session = &agent["target"]["session_id"];
    assert!(session.is_string());
    events
        .iter()
        .filter(|e| e["event"] == "input" && &e["session"] == session)
        .map(|e| e["data"].as_str().unwrap())
        .collect()
}

fn notice(text: &str, model: &str) {
    let lower = text.to_ascii_lowercase();
    for required in ["handoff", "leaf", "claude", "codex", model] {
        assert!(lower.contains(required), "missing {required} in {text}");
    }
    for private in [BRIEF, NOTE, HELD_SEND] {
        assert!(!text.contains(private), "{text}");
    }
}

fn continuation<'a>(events: &'a [Value], agent: &Value, note: Option<&str>) -> &'a str {
    let inputs = input_for(events, agent);
    assert_eq!(inputs.len(), 1);
    let text = inputs[0];
    let (_, payload) = text.rsplit_once('\n').expect("missing handoff context");
    let context: Value = serde_json::from_str(payload).unwrap();
    assert_eq!(context["task"], agent["target"]["task_id"]);
    assert_eq!(context["revision"], agent["target"]["revision"]);
    assert_eq!(context["user_direction"], json!(note));
    assert!(!text.contains(HELD_SEND));
    text
}

fn nested(lab: &Lab, host: &mut Host) -> Value {
    let path = project(lab);
    host.main(json!({"op":"add_project","path":path}));
    let id = host.read("snapshot")["projects"][0]["id"].clone();
    host.main(json!({"op":"settings","action":{"kind":"save_permissions",
        "expected":"full_access","permission":"workspace_edit"}}));
    host.main(
        json!({"op":"settings","action":{"kind":"save_models","expected":{},
        "defaults":{"primary":{"harness":"codex","model":"fixture","effort":"medium"},
            "worker":{"harness":"claude","model":"claude-sonnet-4-6","effort":"low"}}}}),
    );

    // The owning main is a second session, distinct from the lease root.
    let first = host.read("snapshot");
    sessions::create(host, &first);
    host.queue("Track this project");
    host.idle();
    fs::write(
        lab.controls.join("delegations"),
        json!({
            "Coordinate work":[{"id":"leaf","name":"Writer","role":"implementer",
                "text":BRIEF,"project_id":id}]
        })
        .to_string(),
    )
    .unwrap();
    host.main(
        json!({"op":"batch","items":[{"id":"scope","name":"Lead","role":"coordinator",
        "text":"Coordinate work","project_id":id,"provider":"codex","model":"fixture"}]}),
    );
    let before = host.until(|s| {
        agent(s, "scope")["state"] == "idle"
            && find(s, "leaf").is_some_and(|a| {
                a["state"] == "idle"
                    && a["target"]["session_id"].is_string()
                    && a["queue"] == json!([])
            })
    });
    let leaf = agent(&before, "leaf");
    assert_eq!(leaf["provider"], "claude");
    assert_eq!(leaf["preferences"]["permission"], "workspace_edit");
    assert_eq!(leaf["project_id"], id);
    assert_eq!(
        leaf["parent_id"],
        agent(&before, "scope")["target"]["conversation_id"]
    );
    assert_eq!(
        agent(&before, "scope")["parent_id"],
        main_target(&before)["conversation_id"]
    );
    lab.mark("observe-checkout");
    host.accept(json!({"op":"send","target":leaf["target"],"mode":"queue","text":"wait"}));
    let busy = host.until(|s| {
        let a = agent(s, "leaf");
        a["state"] == "busy" && a["target"]["turn_id"].is_string()
    });
    let target = &agent(&busy, "leaf")["target"];
    host.accept(
        json!({"op":"send","target":target,"mode":"queue","text":HELD_SEND,"id":"held-input"}),
    );
    let pending = host.read("snapshot");
    host.accept(
        json!({"op":"hold","target":target,"item_id":agent(&pending,"leaf")["queue"][0]["id"]}),
    );
    host.read("snapshot")
}

fn checkpoint(lab: &Lab, source: &Value) -> PathBuf {
    let trace = lab.events();
    let checkout = trace
        .iter()
        .find(|e| e["event"] == "checkout" && e["turn"] == source["target"]["turn_id"])
        .unwrap();
    let cwd = PathBuf::from(checkout["data"].as_str().unwrap());
    assert!(cwd.starts_with(&lab.path) && cwd.join(".git").is_file());
    assert_eq!(fs::read_to_string(cwd.join("file")).unwrap(), "initial");
    fs::write(cwd.join("file"), "uncommitted work").unwrap();

    let lease = lab.controls.join("handoff-source");
    let live = lab.controls.join(format!("live-{}", checkout["pid"]));
    fs::hard_link(live, &lease).unwrap();
    assert!(matches!(
        File::open(lease).unwrap().try_lock_shared(),
        Err(fs::TryLockError::WouldBlock)
    ));
    cwd
}

fn reject_invalid(host: &mut Host, s: &Value) {
    assert_ne!(agent(s, "main")["can_handoff"], true);
    host.reject(handoff(s, "main"));
    let request = handoff(s, "leaf");
    for (key, value) in [
        ("account", json!("unrelated")),
        ("model", json!("unlisted")),
        ("effort", json!("not-offered")),
        ("options", json!({"unknown":"true"})),
        ("revision", json!(request["revision"].as_u64().unwrap() + 1)),
    ] {
        let mut invalid = request.clone();
        invalid[key] = value;
        host.reject(invalid);
    }
    let latest = host.read("snapshot");
    assert_eq!(agent(&latest, "leaf")["target"], request["target"]);
    assert_eq!(agent(&latest, "leaf")["state"], "busy");
}

fn verify_trace(lab: &Lab, before: &Value, after: &Value, cwd: &Path) {
    let events = lab.events();
    let old = agent(before, "leaf");
    let new = agent(after, "leaf");
    let old_turn = &old["target"]["turn_id"];
    let session = &new["target"]["session_id"];
    let sequence: Vec<_> = events
        .iter()
        .filter_map(|e| {
            if &e["turn"] == old_turn && e["event"] == "interrupt" {
                Some("interrupt")
            } else if &e["turn"] == old_turn && e["event"] == "terminal" {
                assert_eq!(e["data"], true);
                Some("interrupted")
            } else if &e["session"] == session && e["event"] == "handoff-checkout" {
                assert_eq!(e["data"], json!({"released":true,"cwd":cwd}));
                Some("start")
            } else if &e["session"] == session && e["event"] == "selection" {
                assert_eq!(e["data"], json!(["atlas", "high", true]));
                Some("selected")
            } else {
                None
            }
        })
        .collect();
    assert_eq!(sequence, ["interrupt", "interrupted", "start", "selected"]);
    assert_eq!(input_for(&events, old), [BRIEF, "wait"]);
    let text = continuation(&events, new, Some(NOTE));
    assert!(text.contains(&format!("Received: {BRIEF}")), "{text}");
    for (task, initial) in [("main", "Track this project"), ("scope", "Coordinate work")] {
        let recipient = agent(before, task);
        let inputs = input_for(&events, recipient);
        assert_eq!(inputs.len(), 2, "{task}: {inputs:?}");
        assert_eq!(inputs[0], initial);
        notice(inputs[1], "atlas");
    }
    assert_eq!(lab.inputs().len(), 7);
    assert!(!lab.inputs().iter().any(|text| text.contains(HELD_SEND)));
    assert_eq!(
        fs::read_to_string(cwd.join("file")).unwrap(),
        "uncommitted work"
    );
    assert_eq!(
        fs::read_to_string(lab.path.join("Sample/file")).unwrap(),
        "borrowed uncommitted changes"
    );
}

fn reopen_reply(host: &mut Host, s: &Value, original: &Value) {
    let fresh = sessions::create(host, s);
    let query = |s: &Value, text: &str| {
        json!({"op":"search_workspace","target":main_target(s),
        "query":text,"limit":24})
    };
    // Hold keeps the accepted Send searchable under its original ID.
    // The Mac editor's private working copy stays local until an Edit.
    let leaf = agent(s, "leaf");
    let held = &leaf["queue"][0];
    assert_eq!(held["held"], true);
    assert_eq!(held["routed"], false);
    assert_eq!(held["text"], HELD_SEND);
    assert_eq!(held["client_message_id"], "held-input");
    let saved = host.ask(query(&fresh, HELD_SEND));
    let [queued] = saved["value"]["rows"].as_array().unwrap().as_slice() else {
        panic!("expected exactly one saved Send: {saved}");
    };
    assert!(saved["value"]["next_before"].is_null());
    assert_eq!(queued["kind"], "message");
    assert_eq!(queued["speaker"], "You");
    assert_eq!(queued["session_id"], s["workspace_session_id"]);
    assert_eq!(queued["conversation_id"], leaf["target"]["conversation_id"]);
    assert_eq!(queued["source_id"], held["client_message_id"]);
    assert_eq!(queued["matched"], held["text"]);
    let phrase = "amber migration";
    let results = host.ask(query(&fresh, phrase));
    assert_eq!(results["type"], "settings", "{results}");
    let hit = results["value"]["rows"]
        .as_array()
        .unwrap()
        .iter()
        .find(|r| r["kind"] == "message" && r["source_id"] == original["id"])
        .unwrap();
    assert_eq!(hit["session_id"], s["workspace_session_id"]);
    assert_eq!(
        hit["conversation_id"],
        agent(s, "leaf")["target"]["conversation_id"]
    );
    assert_eq!(main_target(&host.read("snapshot")), main_target(&fresh));
    host.accept(
        json!({"op":"select_workspace_session","target":main_target(&fresh),
        "expected_workspace_session_id":fresh["workspace_session_id"],
        "workspace_session_id":hit["session_id"]}),
    );
    let selected = host.read("snapshot");
    let mut open = query(&selected, phrase);
    open["selected"] = json!({"id":hit["id"],"conversation_id":hit["conversation_id"],
        "source_id":hit["source_id"]});
    let result = host.ask(open);
    let row = &result["value"]["selected"];
    assert_eq!(row["hit"]["id"], hit["id"], "{result}");
    assert_eq!(row["text"], original["text"]);
    assert_eq!(
        agent(&host.read("snapshot"), "leaf")["queue"],
        agent(s, "leaf")["queue"]
    );
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn active_worker_keeps_its_checkout_and_searchable_history_and_notifies_both_owners_once() {
    let lab = Lab::new();
    let mut host = connected(&lab);
    let busy = nested(&lab, &mut host);
    let source = agent(&busy, "leaf");
    let original = source["messages"]
        .as_array()
        .unwrap()
        .iter()
        .find(|m| m["role"] == "assistant" && m["text"] == format!("Received: {BRIEF}"))
        .unwrap();
    assert_eq!(original["actual_model"], "claude-sonnet-4-6");
    assert_eq!(source["queue"][0]["held"], true);
    assert_eq!(source["can_handoff"], true, "{source}");
    let cwd = checkpoint(&lab, source);
    reject_invalid(&mut host, &busy);
    let mut request = handoff(&busy, "leaf");
    request["id"] = json!("switch-once");
    request["note"] = json!(NOTE);
    let receipt = host.accept(request.clone());
    assert_eq!(host.accept(request.clone()), receipt);
    let mut conflicting = request.clone();
    conflicting["note"] = json!("A different instruction");
    assert_eq!(host.reject(conflicting)["code"], "conflict");
    let done = host.until(|s| {
        let a = agent(s, "leaf");
        // Ready binds the model before the turn ID. Wait for a completed
        // destination reply, not that temporary absence of a turn ID.
        a["actual_model"] == "atlas"
            && a["target"]["turn_id"].is_null()
            && a["messages"].as_array().unwrap().iter().any(|m| {
                m["role"] == "assistant"
                    && m["actual_model"] == "atlas"
                    && m["status"] == "completed"
            })
            && ["main", "scope"].iter().all(|task| {
                let receiver = agent(s, task);
                receiver["state"] == "idle" && receiver["queue"] == json!([])
            })
            && lab.inputs().len() >= 7
    });
    let current = agent(&done, "leaf");
    for key in [
        "home_id",
        "owner_id",
        "epoch",
        "conversation_id",
        "task_id",
        "attempt_id",
        "generation",
        "revision",
    ] {
        assert_eq!(current["target"][key], source["target"][key], "{key}");
    }
    for key in ["role", "parent_id", "project_id", "queue"] {
        assert_eq!(current[key], source[key], "{key}");
    }
    for key in ["execution_id", "session_id"] {
        assert!(current["target"][key].is_string());
        assert_ne!(current["target"][key], source["target"][key]);
    }
    assert_eq!(current["handoff_id"], request["id"]);
    assert_eq!(current["provider"], "codex");
    assert_eq!(current["paused"], true);
    assert_eq!(current["preferences"]["effort"], "high");
    assert_eq!(current["preferences"]["permission"], "workspace_edit");
    assert!(current["messages"].as_array().unwrap().contains(original));
    verify_trace(&lab, &busy, &done, &cwd);
    assert_eq!(host.reject(handoff(&busy, "leaf"))["code"], "stale_target");
    host.quit();
    lab.no_children();

    let mut host = lab.launch();
    let restored = host.read("hello");
    assert_eq!(host.accept(request), receipt);
    assert_eq!(agent(&restored, "leaf")["queue"], source["queue"]);
    reopen_reply(&mut host, &restored, original);
    host.quit();
    lab.no_children();
    assert_eq!(lab.inputs().len(), 7, "retry or search replayed a turn");
}

fn direct(lab: &Lab, role: &str, text: &str) -> Host {
    let mut host = connected(lab);
    let s = host.read("snapshot");
    host.accept(accounts::select(&s, "claude"));
    host.queue("Track the assignment");
    host.idle();
    host.main(
        json!({"op":"batch","items":[{"id":"leaf","name":"Teammate","role":role,
        "provider":"claude","model":"claude-sonnet-4-6","text":text}]}),
    );
    host
}

fn settled(host: &mut Host, lab: &Lab) -> Value {
    let done = host.until(|s| {
        let a = agent(s, "leaf");
        a["state"] == "idle"
            && a["actual_model"] == "atlas"
            && a["queue"] == json!([])
            && agent(s, "main")["state"] == "idle"
            && lab.inputs().len() >= 4
    });
    let trace = lab.events();
    let inputs = input_for(&trace, agent(&done, "main"));
    assert_eq!(inputs.len(), 2);
    notice(inputs[1], "atlas");
    assert_eq!(lab.inputs().len(), 4);
    done
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn stop_holds_incoming_peer_and_handoff_cancels_it_before_switching_models() {
    let lab = Lab::new();
    let mut host = connected(&lab);
    host.main(batch("wait"));
    let busy = host.until(|s| agent(s, "leaf")["can_steer"] == true);
    let original = agent(&busy, "leaf");
    host.queue("peer fixture notify leaf");
    let queued = host.idle();
    assert_eq!(agent(&queued, "leaf")["queue"][0]["routed"], true);
    host.accept(json!({"op":"stop","target":original["target"]}));
    let stopped = host.until(|s| {
        let a = agent(s, "leaf");
        a["paused"] == true && a["target"]["turn_id"].is_null() && a["can_handoff"] == true
    });
    assert_eq!(
        agent(&stopped, "leaf")["queue"],
        agent(&queued, "leaf")["queue"]
    );
    host.accept(handoff(&stopped, "leaf"));
    let done = host.until(|s| {
        peers::idle(s, "leaf")
            && agent(s, "leaf")["actual_model"] == "atlas"
            && peers::idle(s, "main")
    });
    let current = agent(&done, "leaf");
    let events = lab.events();
    assert_eq!(input_for(&events, original), ["wait"]);
    assert!(!continuation(&events, current, None).contains("New finding"));
    for (actor, prefix) in [(current, "peer-in-"), (agent(&done, "main"), "peer-out-")] {
        assert!(actor["messages"].as_array().unwrap().iter().any(|m| {
            m["id"].as_str().unwrap().starts_with(prefix) && m["status"] == "cancelled"
        }));
    }
    host.quit();
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn submitted_quota_exit_continues_once_without_replaying_the_source() {
    let lab = Lab::new();
    let text = "quota after submission";
    let mut host = direct(&lab, "researcher", text);
    let stopped = host.until(|s| {
        let a = agent(s, "leaf");
        a["reason"].is_string()
            && a["can_handoff"] == true
            && lab.events().iter().any(|e| e["event"] == "quota")
    });
    let events = lab.events();
    let source = agent(&stopped, "leaf");
    assert!(
        events
            .iter()
            .any(|e| e["event"] == "quota" && e["session"] == source["target"]["session_id"])
    );
    lab.no_children();
    host.accept(handoff(&stopped, "leaf"));
    let done = settled(&mut host, &lab);
    let current = agent(&done, "leaf");
    assert_eq!(
        current["target"]["conversation_id"],
        source["target"]["conversation_id"]
    );
    let resumed = lab.events();
    assert_eq!(input_for(&resumed, source), [text]);
    let first = continuation(&resumed, current, None);
    assert!(!resumed.iter().any(|e| e["event"] == "interrupt"));
    let follow_up = "Check the last result";
    host.accept(json!({"op":"send","target":current["target"],"mode":"queue","text":follow_up}));
    let continued = host.until(|s| {
        let a = agent(s, "leaf");
        a["state"] == "idle"
            && a["queue"] == json!([])
            && a["target"]["execution_id"] != current["target"]["execution_id"]
    });
    assert_eq!(
        agent(&continued, "leaf")["target"]["session_id"],
        current["target"]["session_id"]
    );
    assert_eq!(input_for(&lab.events(), current), [first, follow_up]);
    assert_eq!(input_for(&lab.events(), source), [text]);
    host.quit();
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn coordinator_model_mismatch_pauses_before_submission_until_explicit_resume() {
    let lab = Lab::new();
    let mut host = direct(&lab, "coordinator", "wait");
    let before = host.until(|s| agent(s, "leaf")["target"]["turn_id"].is_string());
    let mut request = handoff(&before, "leaf");
    request["note"] = json!(NOTE);
    request["id"] = json!("move-coordinator");
    lab.mark("substitute-model");
    let receipt = host.accept(request.clone());
    let blocked = host.until(|s| {
        let a = agent(s, "leaf");
        a["provider"] == "codex" && a["state"] == "failed" && agent(s, "main")["state"] == "idle"
    });
    let a = agent(&blocked, "leaf");
    assert_eq!(a["paused"], true);
    assert_eq!(a["queue"].as_array().unwrap().len(), 1);
    let saved = a["queue"][0]["text"].as_str().unwrap();
    assert!(saved.contains(NOTE));
    assert_eq!(host.accept(request), receipt);
    assert!(!lab.events().iter().any(|e| e["event"] == "turn/start"));
    fs::remove_file(lab.controls.join("substitute-model")).unwrap();
    host.accept(json!({"op":"resume","target":a["target"]}));
    let done = settled(&mut host, &lab);
    assert_eq!(agent(&done, "leaf")["role"], "coordinator");
    // The queue displays a short direction. Explicit retry must still carry
    // the full original continuation, including the confirmed direction.
    continuation(&lab.events(), agent(&done, "leaf"), Some(NOTE));
    host.quit();
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn open_approval_blocks_handoff_and_changed_destination_cannot_receive_context() {
    let lab = Lab::new();
    let mut host = direct(&lab, "researcher", "permission");
    let pending = host.until(|s| s["questions"][0]["kind"] == "permission");
    assert_ne!(agent(&pending, "leaf")["can_handoff"], true);
    assert_eq!(host.reject(handoff(&pending, "leaf"))["code"], "blocked");
    assert_eq!(host.read("snapshot")["questions"], pending["questions"]);
    accounts::decide(&mut host, "leaf", "Read", false);
    let idle = host.until(|s| agent(s, "leaf")["state"] == "idle");

    // Change identity only after Codex opens the thread, between preflight
    // and the final account check. The note must never reach that thread.
    lab.mark("recheck-account");
    let mut request = handoff(&idle, "leaf");
    request["id"] = json!("changed-account");
    request["note"] = json!(NOTE);
    let receipt = host.accept(request.clone());
    let blocked = host.until(|s| {
        codex(s)["state"] == "verification_required"
            && agent(s, "leaf")["paused"] == true
            && agent(s, "main")["state"] == "idle"
            && lab.inputs().len() == 3
    });
    let leaf = agent(&blocked, "leaf");
    assert!(leaf["target"]["session_id"].is_null());
    assert_eq!(leaf["queue"].as_array().unwrap().len(), 1);
    assert!(leaf["queue"][0]["text"].as_str().unwrap().contains(NOTE));
    let account = &codex(&idle)["account"];
    host.reject(json!({"op":"resume","target":leaf["target"],"account":account}));
    host.quit();
    lab.no_children();

    let mut host = lab.launch();
    let restored = host.read("hello");
    assert_eq!(host.accept(request), receipt);
    assert_eq!(agent(&restored, "leaf")["queue"], leaf["queue"]);
    assert_eq!(codex(&restored)["account"], *account);
    let events = lab.events();
    assert!(events.iter().any(|e| e["event"] == "thread/start"));
    assert!(
        !events
            .iter()
            .any(|e| e["event"] == "turn/start" || e["event"] == "interrupt")
    );
    assert!(!lab.inputs().iter().any(|text| text.contains(NOTE)));
    fs::remove_file(lab.controls.join("recheck-account")).unwrap();
    host.main(json!({"op":"verify_account","provider":"codex","account":account}));
    host.accept(
        json!({"op":"resume","target":agent(&restored,"leaf")["target"],"account":account}),
    );
    let done = settled(&mut host, &lab);
    continuation(&lab.events(), agent(&done, "leaf"), Some(NOTE));
    host.quit();
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn automatic_main_resumes_without_model_overrides_for_one_handoff_notice() {
    let lab = Lab::new();
    lab.mark("preferences");
    lab.mark("trace-native-effort");
    let mut host = connect_both(&lab);
    // Only the child has a saved role choice. Main uses the provider default.
    host.main(json!({"op":"settings","action":{"kind":"save_models","expected":{},
        "defaults":{"researcher":{"harness":"claude","model":"claude-sonnet-4-6","effort":"default"}}}}));
    let text = "Ask Writer to wait for instructions.";
    fs::write(
        lab.controls.join("delegations"),
        json!({
            (text):[{"id":"leaf","name":"Writer","role":"researcher","text":"wait"}]
        })
        .to_string(),
    )
    .unwrap();
    host.queue(text);
    let busy = host.until(|s| {
        agent(s, "main")["state"] == "idle"
            && find(s, "leaf")
                .is_some_and(|a| a["state"] == "busy" && a["target"]["turn_id"].is_string())
    });
    let main = agent(&busy, "main");
    let leaf = agent(&busy, "leaf");
    assert_eq!(main["actual_model"], "fixture");
    assert!(main["preferences"]["effort"].is_null());
    assert_eq!(leaf["provider"], "claude");
    let request = json!({"op":"handoff","id":"one-notice","target":leaf["target"],
        "revision":leaf["preferences"]["revision"],"provider":"codex","account":codex(&busy)["account"],
        "model":"compact","effort":"low","note":NOTE});
    assert_eq!(host.accept(request.clone()), host.accept(request));
    let done = host.until(|s| {
        let receiver = agent(s, "main");
        let child = agent(s, "leaf");
        assert_ne!(
            receiver["paused"],
            true,
            "{receiver} {:?}",
            lab.events()
                .iter()
                .filter(|e| e["event"] == "thread-effort" || e["event"] == "resume-fields")
                .collect::<Vec<_>>()
        );
        receiver["state"] == "idle"
            && receiver["queue"] == json!([])
            && child["state"] == "idle"
            && child["actual_model"] == "compact"
            && lab.inputs().len() >= 4
    });
    assert_eq!(
        main_target(&done)["session_id"],
        main["target"]["session_id"]
    );
    let events = lab.events();
    let inputs = input_for(&events, main);
    assert_eq!(inputs.len(), 2);
    assert_eq!(inputs[0], text);
    notice(inputs[1], "compact");
    let trace = |kind: &str| {
        events
            .iter()
            .filter(|e| e["event"] == kind && e["session"] == main["target"]["session_id"])
            .map(|e| &e["data"])
            .collect::<Vec<_>>()
    };
    assert_eq!(
        trace("thread-effort"),
        [
            &json!(["thread/start", null, null, null]),
            &json!(["thread/resume", null, null, null]),
        ]
    );
    assert_eq!(
        trace("resume-fields"),
        [&json!([
            "approvalPolicy",
            "approvalsReviewer",
            "excludeTurns",
            "sandbox",
            "threadId"
        ])]
    );
    assert_eq!(trace("selection"), [&json!(["fixture", null, false]); 2]);
    continuation(&events, agent(&done, "leaf"), Some(NOTE));
    host.quit();
    lab.no_children();
    assert_eq!(lab.inputs().len(), 4);
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn individual_handoff_notifies_the_initiating_thread_without_a_main_turn() {
    individual_handoff(true);
    individual_handoff(false);
}

fn individual_handoff(active: bool) {
    let lab = Lab::new();
    lab.mark("preferences");
    let mut host = connect_both(&lab);
    host.main(json!({"op":"settings","action":{"kind":"save_models","expected":{},
        "defaults":{"researcher":{"harness":"claude","model":"claude-sonnet-4-6","effort":"default"}}}}));
    let owner = individual::independent(&mut host, "owner");
    let text = if active {
        "Ask Writer to wait for instructions."
    } else {
        "Ask Writer to write a memo."
    };
    let brief = if active { "wait" } else { "private note" };
    fs::write(
        lab.controls.join("delegations"),
        json!({
            (text):[{"id":"leaf","name":"Writer","role":"researcher","text":brief}]
        })
        .to_string(),
    )
    .unwrap();
    individual::send(&mut host, &owner, text);
    let before = host.until(|s| {
        peers::idle(s, &owner)
            && if active {
                find(s, "leaf").is_some_and(|a| a["target"]["turn_id"].is_string())
            } else {
                peers::idle(s, "leaf")
            }
    });
    let leaf = agent(&before, "leaf");
    assert_eq!(leaf["provider"], "claude");
    let request = json!({"op":"handoff","id":"one-notice","target":leaf["target"],
        "revision":leaf["preferences"]["revision"],"provider":"codex","account":codex(&before)["account"],
        "model":"compact","effort":"low","note":NOTE});
    let receipt = host.accept(request.clone());
    assert_eq!(receipt, host.accept(request));
    if !active {
        assert_eq!(
            receipt["message"],
            "Handoff saved. Continuation and notifications queued."
        );
    }
    let done = host.until(|s| {
        peers::idle(s, &owner)
            && peers::idle(s, "leaf")
            && agent(s, "leaf")["actual_model"] == "compact"
            && lab.inputs().len() >= 4
    });
    individual::check_owner(&done, &owner, "leaf");
    let events = lab.events();
    let inputs = input_for(&events, agent(&before, &owner));
    assert_eq!(inputs.len(), 2);
    assert_eq!(inputs[0], text);
    notice(inputs[1], "compact");
    continuation(&events, agent(&done, "leaf"), Some(NOTE));
    host.quit();
    lab.no_children();
    assert_eq!(lab.inputs().len(), 4);
}
